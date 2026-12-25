import Foundation
import Observation
import OSLog

import GentleLoopCore
import GentleLoopDesign

public enum GentleLoopConfigurationApplicationError:
    Error,
    Equatable,
    Sendable
{
    case runtimeReconciliationFailed
    case conflict
    /// A Reset committed after the onboarding draft was submitted. The
    /// draft belongs to the replaced setup, so nothing was saved.
    case supersededByReset
    /// Setup was already finished, so an unfinished setup step would have
    /// reopened it. Only a Reset reopens setup; nothing was saved.
    case setupAlreadyCompleted
}

private actor GentleLoopConfigurationPersistence {
    private let store: any GentleLoopConfigurationStoring
    private var accepting = true

    init(store: any GentleLoopConfigurationStoring) {
        self.store = store
    }

    func save(
        _ configuration: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration {
        guard accepting else { throw StorageRootAdmissionError.closed }
        return try store.saveCommitted(configuration)
    }

    func load() throws -> GentleLoopConfiguration? {
        guard accepting else { throw StorageRootAdmissionError.closed }
        return try store.load()
    }

    func replaceForReset(
        _ configuration: GentleLoopConfiguration
    ) throws {
        guard accepting else { throw StorageRootAdmissionError.closed }
        try store.replaceForReset(configuration)
    }

    /// Runs off the main actor: the store reads persisted evidence under
    /// its own lock, as a save does.
    func projectedCommit(
        _ configuration: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration {
        guard accepting else { throw StorageRootAdmissionError.closed }
        return try store.projectedCommit(configuration)
    }
    func suspendForHistory() { accepting = false }
    func resumeUnchangedAfterHistory() { accepting = true }
}

private actor OnboardingProgressPersistence {
    private let store: any OnboardingProgressStoring
    private var accepting = true

    init(store: any OnboardingProgressStoring) {
        self.store = store
    }

    func save(_ progress: OnboardingProgress) throws {
        guard accepting else { throw StorageRootAdmissionError.closed }
        try store.save(progress)
    }

    func replaceForReset(_ progress: OnboardingProgress) throws {
        guard accepting else { throw StorageRootAdmissionError.closed }
        try store.replaceForReset(progress)
    }
    func suspendForHistory() { accepting = false }
    func resumeUnchangedAfterHistory() { accepting = true }
}

/// The 60-second break preview, which records nothing.
private struct DetachedBreakPresentation {
    let id: UUID
    let endsAt: Date
    let guidance: BreakGuidance
    let experience: BreakExperienceConfiguration
}

private struct EffectivePresence {
    let deadline: IntentDeadlinePresence
    let observation: ObservationPresence
    let idleBackfillStart: Date?
}

@MainActor
@Observable
public final class GentleLoopAppStore {
    private static let logger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "timeline"
    )
    private static let persistenceLogger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "persistence"
    )

    public private(set) var sessionState: SessionState
    public private(set) var configuration: GentleLoopConfiguration {
        didSet { if oldValue != configuration { scheduledExecution?.calendarMayHaveChanged() } }
    }
    public private(set) var onboardingProgress: OnboardingProgress {
        didSet { if oldValue != onboardingProgress { scheduledExecution?.calendarMayHaveChanged() } }
    }
    public private(set) var launchAtLoginEnabled: Bool
    public private(set) var breakPresentationIntentID: UUID?
    public let timeZone: TimeZone
    public let isPreview: Bool
    public let dataStoreURL: URL?
    public private(set) var diagnostics: LocalDiagnostics
    private static let breakPreviewDuration: TimeInterval = 60
    /// Device-local app-icon shape. Held here only so production views can
    /// reach it; it is persisted separately from configuration and history.
    public let iconPreference: GentleLoopIconPreference
    /// Device-local "Pause reminders for today". Persisted separately from
    /// configuration, plans and history; its day follows `selectedPlanTimeZone`.
    public let remindersPause: RemindersPausedTodayStore
    /// Set once at a live launch, before any window opens; nil elsewhere.
    @ObservationIgnored public var promptNotifications: ScheduledPromptNotifications?
    /// The sole persisted-plan module for Schedule and reminder callers. Its
    /// authority is resolved from the stored plans; a successful Reset
    /// replaces them, so the store resolves it again then.
    public private(set) var planCommandService: PlanCommandService?
    /// The zones `planCommandService` was built from. Schedule presents in
    /// its display zone, so the grid, the writer and reminders share one.
    public private(set) var planTimeZoneResolution: PlanTimeZoneResolution?
    /// The plans the menu-bar panel last read; observed, so an open panel
    /// redraws when a background read finishes.
    private var panelPlans: PanelPlans?
    @ObservationIgnored
    private var panelPlanReadScheduled = false
    @ObservationIgnored
    private var panelPlanReadFailedAt: Date?
    /// Receives each plan authority and display zone the store installs after
    /// launch, so a consumer built from the launch resolution follows it.
    @ObservationIgnored
    public var onPlanAuthorityRebuilt: (@MainActor (PlanCommandService, TimeZone) -> Void)?

    private let readClock: () -> ClockReading
    private let deadlinePresence: () -> IntentDeadlinePresence
    private let observationPresence: () -> ObservationPresence
    private let readSystemIdleDuration: () -> TimeInterval?
    private let readProtectionInputs:
        () -> InterruptionProtectionInputs
    private let readProtectionApplications:
        () -> [ProtectionApplicationDescriptor]
    private let protectionConfidenceOverride:
        (() -> RoutineProtectionConfidence)?
    private let makeID: () -> UUID
    private var sessionPersistence: SessionPersistenceCoordinator?
    private let timelineSeed: TodayTimeline
    private let timelineSeedTimeZoneIdentifier: String
    private let runtimeScheduler: (any RuntimeWakeScheduling)?
    private let wallClockDivergenceTolerance: TimeInterval
    private var configurationPersistence:
        GentleLoopConfigurationPersistence?
    private var onboardingPersistence:
        OnboardingProgressPersistence?
    private var m3Repository: CoreDataM3DataRepository?
    /// Caches unchanged run reads between projections; not observed state.
    @ObservationIgnored private var scheduledHistory: M3ScheduledHistoryReader?
    private var makePlanCommandService:
        (@MainActor (PlanTimeZoneResolution) -> PlanCommandService)?
    private var historyRecoveryPending = false
    /// History was cleared, but the scheduled-breaks days before its cutoff
    /// are not removed yet. The cutoff itself is persisted, so a retry, the
    /// next launch and the next scheduled-breaks start all finish it.
    private(set) var scheduledBreaksRetirementPending = false
    private var scheduledBreaksRetirementChecked = false
    private var historyAdmissionID = UUID()
    private var historyService: M3HistoryRetention?
    private var historyRequest: M3HistoryClearPreview?
    private weak var historyReminder: SelectedDayPlanReminderCoordinator?
    private var historyReminderWasRunning = false
    var permitsLegacyHistoryManagement: Bool {
        m3Repository?.permitsLegacyHistoryManagement ?? true
    }
    #if DEBUG
    /// Replaces the scheduled-breaks history reader with one over a test calendar folder.
    @ObservationIgnored var scheduledHistoryReaderForTesting: M3ScheduledHistoryReader?
    var historyFaultForTesting = M3HistoryRetention.Fault.none
    var historyRepositoryForTesting: CoreDataM3DataRepository? { m3Repository }
    var historyPersistenceForTesting: SessionPersistenceCoordinator? { sessionPersistence }
    var historySuspensionForTesting: (@MainActor @Sendable () async -> Void)?
    var operationQueuedForTesting: (@MainActor () -> Void)?
    #endif

    /// The planner app's own executor of the scheduled plan. While it is
    /// set, this store delivers no routine or recurring-schedule reminders,
    /// break windows or schedule notifications of its own; manual Focus and
    /// Rest, Schedule editing, Settings and History stay here.
    @ObservationIgnored private(set) weak var scheduledExecution: ScheduledPlanExecutor?
    public private(set) var scheduledExecutionOwnsReminders = false
    /// The Focus or Rest the scheduled executor has in progress, for the
    /// menu bar, its panel and Today. The legacy session state stays empty
    /// while the executor owns reminders, so without this a started
    /// scheduled block showed as Ready. Display only; no control acts on it.
    var scheduledBlockInProgress: ScheduledBlockInProgress?
    /// What the scheduled executor's open run is in and asks, for Today; nil
    /// while no run is carried on.
    var scheduledRunNow: ScheduledRunNow?

    /// The calendar the scheduled executor borrows. Re-read on every use:
    /// Clear History can replace it.
    var scheduledExecutionRepository: CoreDataM3DataRepository? { m3Repository }

    func delegateReminders(to executor: ScheduledPlanExecutor) {
        scheduledExecution = executor
        scheduledExecutionOwnsReminders = true
        let now = readClock().wallTime
        Task { [weak self] in await self?.refreshScheduleNotifications(at: now, force: true) }
    }

    /// The old indefinite Pause and Stop for Today become today's reminders
    /// pause, and the legacy automation itself is resumed without lifting
    /// that pause (a plain Resume would clear it again). The pause that
    /// unfinished setup holds until Finish Setup (as after Reset) is not the
    /// user's: Finish Setup resumes it, so today's reminders stay on.
    func retireLegacyAutomationPause(into pause: RemindersPausedTodayStore) {
        if
            !onboardingProgress.isCompleted,
            onboardingProgress.shouldResumeAutomationOnCompletion,
            case .paused(until: .indefinitely) = sessionState.automation
        {
            return
        }
        switch sessionState.automation {
        case .paused, .stoppedForLogicalWorkday:
            pause.pauseToday()
            Task { [weak self] in
                _ = await self?.send(.resume, readIn: nil, keepingTodayPause: true)
            }
        case .running, .suspendedForAccess:
            break
        }
    }

    /// The actual reminder coordinator participates in the same reversible
    /// application boundary; no timer or queued response can write old state.
    public func registerHistoryReminder(_ reminder: SelectedDayPlanReminderCoordinator?) {
        historyReminder = reminder
        reminder?.follow(planAuthorityOf: self)
    }
    private let launchAtLoginManager: any LaunchAtLoginManaging
    private let scheduleNotificationScheduler:
        (any ScheduleNotificationScheduling)?

    private var lastTrustedClockReading: ClockReading
    private var runtimeWake: (any RuntimeWakeCancellation)?
    private var runtimeWakeGeneration: UInt = 0
    private var runtimeStarted = false
    private var operationIsActive = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminationRequested = false
    private var submissionDrainRequested = false
    private var orderlyShutdownPrepared = false
    private var configurationReconciliationPending = false
    private var breakPresentationIsVisible = false
    private var detachedBreakPresentation:
        DetachedBreakPresentation?
    public private(set) var resetRecoveryPending: Bool
    public private(set) var resetRecoveryRequiresRelaunch = false
    /// Counts Resets committed by this process. An onboarding draft, or the
    /// setup window editing one, belongs to the generation it was read in; a
    /// later Reset replaced that draft with a fresh one.
    private(set) var resetGeneration: UInt = 0

    public init(
        sessionState: SessionState,
        sessionPersistence: SessionPersistenceCoordinator? = nil,
        timeline: TodayTimeline,
        timeZone: TimeZone = .current,
        isPreview: Bool = false,
        dataStoreURL: URL? = nil,
        clock: @escaping () -> ClockReading,
        deadlinePresence: @escaping () -> IntentDeadlinePresence = {
            .active
        },
        observationPresence: @escaping () -> ObservationPresence = {
            .active
        },
        systemIdleDuration: @escaping () -> TimeInterval? = {
            0
        },
        protectionInputs:
            @escaping () -> InterruptionProtectionInputs = {
                InterruptionProtectionInputs(
                    frontmostBundleIdentifier: nil,
                    conditionalContext: nil
                )
            },
        protectionApplications:
            @escaping () -> [ProtectionApplicationDescriptor] = {
                []
            },
        routineProtection:
            (() -> RoutineProtectionConfidence)? = nil,
        configuration: GentleLoopConfiguration? = nil,
        configurationStore:
            (any GentleLoopConfigurationStoring)? = nil,
        planCommandService: PlanCommandService? = nil,
        planTimeZoneResolution: PlanTimeZoneResolution? = nil,
        planCommandServiceFactory:
            (@MainActor (PlanTimeZoneResolution) -> PlanCommandService)? = nil,
        onboardingProgress: OnboardingProgress? = nil,
        onboardingProgressStore:
            (any OnboardingProgressStoring)? = nil,
        launchAtLoginManager:
            any LaunchAtLoginManaging =
                VolatileLaunchAtLoginManager(),
        workdayRules: [WorkdayRule] = [],
        routineCadence: RoutineCadence = .recommended,
        scheduleRules: [ScheduleRule] = [],
        scheduleNotificationScheduler:
            (any ScheduleNotificationScheduling)? = nil,
        runtimeScheduler: (any RuntimeWakeScheduling)? = nil,
        wallClockDivergenceTolerance: TimeInterval = 1,
        breakPresentationIntentID: UUID? = nil,
        resetRecoveryPending: Bool = false,
        diagnostics: LocalDiagnostics? = nil,
        m3Repository: CoreDataM3DataRepository? = nil,
        iconPreference: GentleLoopIconPreference? = nil,
        remindersPause: RemindersPausedTodayStore? = nil,
        makeID: @escaping () -> UUID
    ) {
        self.iconPreference = iconPreference ?? .volatile()
        self.remindersPause = remindersPause ?? .volatile(now: { clock().wallTime })
        let initialReading = clock()
        var initialSessionState =
            sessionPersistence?.launchState ?? sessionState
        if sessionPersistence == nil && m3Repository == nil {
            HistoryRetentionPruner.prune(
                &initialSessionState,
                policy: initialSessionState.historyRetentionPolicy,
                through: initialReading.wallTime
            )
        }
        self.sessionState = initialSessionState
        self.sessionPersistence = sessionPersistence
        timelineSeed = timeline
        timelineSeedTimeZoneIdentifier = timeZone.identifier
        self.timeZone = timeZone
        self.isPreview = isPreview
        self.dataStoreURL = dataStoreURL
        makePlanCommandService = planCommandServiceFactory
        self.planCommandService = planCommandService
        self.planTimeZoneResolution = planTimeZoneResolution
        readClock = clock
        self.deadlinePresence = deadlinePresence
        self.observationPresence = observationPresence
        readSystemIdleDuration = systemIdleDuration
        readProtectionInputs = protectionInputs
        readProtectionApplications = protectionApplications
        protectionConfidenceOverride = routineProtection
        let resolvedConfiguration: GentleLoopConfiguration
        if let configuration {
            if (try? configuration.validate()) != nil {
                resolvedConfiguration = configuration
            } else {
                resolvedConfiguration = GentleLoopConfiguration(
                    workdayRules: [],
                    routineCadence: .recommended,
                    scheduleRules: []
                )
            }
        } else {
            let validWorkdayRules: [WorkdayRule]
            let validCadence: RoutineCadence
            if
                routineCadence.isValid,
                (
                    try? WorkdayScheduleValidator.validate(
                        workdayRules
                    )
                ) != nil
            {
                validWorkdayRules = workdayRules
                validCadence = routineCadence
            } else {
                validWorkdayRules = []
                validCadence = .recommended
            }
            resolvedConfiguration = GentleLoopConfiguration(
                workdayRules: validWorkdayRules,
                routineCadence: validCadence,
                scheduleRules: Self.validScheduleRules(
                    from: scheduleRules,
                    within: validWorkdayRules
                )
            )
        }
        self.configuration = resolvedConfiguration
        configurationPersistence = configurationStore.map(
            GentleLoopConfigurationPersistence.init
        )
        self.launchAtLoginManager = launchAtLoginManager
        launchAtLoginEnabled = launchAtLoginManager.isEnabled
        self.onboardingProgress = onboardingProgress
            ?? OnboardingProgress.completed(
                configuration: resolvedConfiguration,
                launchAtLoginEnabled: launchAtLoginManager.isEnabled
            )
        onboardingPersistence = onboardingProgressStore.map(
            OnboardingProgressPersistence.init
        )
        self.m3Repository = m3Repository
        self.scheduleNotificationScheduler =
            scheduleNotificationScheduler
        self.breakPresentationIntentID = breakPresentationIntentID
        self.resetRecoveryPending = resetRecoveryPending
        self.diagnostics = diagnostics ?? .volatile(now: Date.init)
        self.runtimeScheduler = runtimeScheduler
        self.wallClockDivergenceTolerance = max(
            0,
            wallClockDivergenceTolerance
        )
        self.makeID = makeID
        lastTrustedClockReading = initialReading
        let fallbackDayZone = timeZone
        self.remindersPause.dayTimeZone = { [weak self] in
            self?.selectedPlanTimeZone ?? fallbackDayZone
        }
    }

    public func send(_ action: AppAction) async -> [PlatformEffect] {
        await send(action, readIn: nil)
    }

    /// `send(_:)` from a setup page. `draftGeneration` is the Reset
    /// generation its draft was read in: once a Reset has committed since,
    /// even one that ran while this waited, the page belongs to the replaced
    /// setup and only Quit is honoured.
    func send(
        _ action: AppAction,
        readIn draftGeneration: UInt?,
        keepingTodayPause: Bool = false
    ) async -> [PlatformEffect] {
        let historyEntry = historySubmission
        await acquireOperation()
        defer {
            releaseOperation()
        }
        guard isCurrentHistorySubmission(historyEntry) else {
            if action == .quit { requestOrderlyTermination(); return [.terminate] }
            return []
        }
        if terminationRequested || submissionDrainRequested || historyRecoveryPending, action != .quit {
            return []
        }
        if !permitsLegacyHistoryManagement {
            switch action {
            case .deleteHistory, .setHistoryRetention: return []
            default: break
            }
        }
        if resetRecoveryPending {
            guard action == .quit else {
                return []
            }
            requestOrderlyTermination()
            return [.terminate]
        }
        if
            let draftGeneration,
            draftGeneration != resetGeneration,
            action != .quit
        {
            return []
        }
        let reading = readClock()
        let runtimeAdvanced = await advanceRuntimeState(to: reading)
        defer {
            synchronizeBreakPresentationRequest()
            scheduleNextRuntimeWake()
        }
        if !onboardingProgress.isCompleted {
            // The break preview may end during setup.
            if case .endCurrentPhase = action, breakPreviewDeadline != nil {
                dismissBreakPresentation()
                return []
            }
            guard Self.isAvailableBeforeOnboardingCompletes(action) else {
                return []
            }
        }

        switch action {
        case .openToday:
            return onboardingProgress.isCompleted
                ? [.openToday]
                : [.openOnboarding]
        case .openOnboarding:
            // Continue Setup can wait behind Finish Setup on the operation
            // queue. If setup finished meanwhile, open the main window.
            return onboardingProgress.isCompleted
                ? [.openToday]
                : [.openOnboarding]
        case .openSettings:
            return [.openSettings]
        case .quit:
            requestOrderlyTermination()
            if runtimeAdvanced {
                orderlyShutdownPrepared =
                    await markOrderlyShutdown(at: reading)
            }
            return [.terminate]
        case .pauseReminders:
            if scheduledExecutionOwnsReminders {
                remindersPause.pauseToday()
                return []
            }
            guard runtimeAdvanced else {
                return []
            }
            await apply(
                .pauseReminders(until: .indefinitely),
                at: reading
            )
        case .resume:
            if scheduledExecutionOwnsReminders, !keepingTodayPause { remindersPause.resumeToday() }
            guard runtimeAdvanced else {
                return []
            }
            if await apply(.resumeAutomation, at: reading) {
                _ = await reconcileScheduleIfEnabled(at: reading)
                _ = await reconcileRoutineIfEnabled(at: reading)
            }
        case .startFocus:
            guard runtimeAdvanced else {
                return []
            }
            _ = await apply(
                .startManualIntent(
                    id: makeID(),
                    kind: .focus,
                    duration: 50 * 60
                ),
                at: reading
            )
        case .startRest:
            guard runtimeAdvanced else {
                return []
            }
            if await apply(
                .startManualIntent(
                    id: makeID(),
                    kind: .timedRest,
                    duration: 10 * 60
                ),
                at: reading
            ) {
                requestBreakPresentationForActiveRest()
            }
        case .startBreakPreview:
            let id = makeID()
            detachedBreakPresentation = DetachedBreakPresentation(
                id: id,
                endsAt: reading.wallTime.addingTimeInterval(
                    Self.breakPreviewDuration
                ),
                guidance: .lookFartherAway,
                experience: onboardingProgress.isCompleted
                    ? configuration.breakExperience
                    : onboardingProgress.breakExperience
            )
            breakPresentationIntentID = id
        case .showBreakPresentation:
            guard runtimeAdvanced else {
                return []
            }
            requestBreakPresentationForActiveRest()
        case .beginRoutineRest:
            guard runtimeAdvanced else {
                return []
            }
            let evaluation = protectionEvaluation(
                at: reading.wallTime
            )
            if await apply(
                .beginPendingRoutineRest(
                    routineContext(at: reading)
                ),
                at: reading
            ) {
                if evaluation.confidence == .blocked {
                    await diagnostics.record(
                        LocalDiagnosticEvent(
                            category: .session,
                            reason: .protectionOverridden,
                            protectionConfidence: .blocked
                        )
                    )
                }
                requestBreakPresentationForActiveRest()
            }
        case .skipRoutineRest:
            guard runtimeAdvanced else {
                return []
            }
            await apply(
                .skipPendingRoutineRest(
                    routineContext(at: reading)
                ),
                at: reading
            )
        case .snoozeRoutineRest:
            guard runtimeAdvanced else {
                return []
            }
            await apply(
                .snoozePendingRoutineRest(by: 5 * 60),
                at: reading
            )
        case .beginScheduledOccurrence:
            guard runtimeAdvanced else {
                return []
            }
            let effective = effectivePresence(
                at: reading,
                deadlineOverride: nil,
                observationOverride: nil
            )
            let evaluation = protectionEvaluation(
                at: reading.wallTime
            )
            if await apply(
                .beginPendingScheduleOccurrence(
                    presence: effective.deadline,
                    nextIntentID: makeID()
                ),
                at: reading
            ) {
                if evaluation.confidence == .blocked {
                    await diagnostics.record(
                        LocalDiagnosticEvent(
                            category: .schedule,
                            reason: .protectionOverridden,
                            protectionConfidence: .blocked
                        )
                    )
                }
                requestBreakPresentationForActiveRest()
            }
        case .skipScheduledOccurrence:
            guard runtimeAdvanced else {
                return []
            }
            await apply(
                .skipPendingScheduleOccurrence,
                at: reading
            )
            _ = await reconcileRoutineIfEnabled(at: reading)
        case .snoozeScheduledOccurrence:
            guard runtimeAdvanced else {
                return []
            }
            await apply(
                .snoozePendingScheduleOccurrence(by: 5 * 60),
                at: reading
            )
        case let .extendRest(duration):
            guard
                runtimeAdvanced,
                detachedBreakPresentation == nil
            else {
                return []
            }
            await apply(
                .extendCurrentRest(
                    by: duration,
                    hardEnd: restExtensionHardEnd()
                ),
                at: reading
            )
        case .stopForToday:
            if scheduledExecutionOwnsReminders {
                remindersPause.pauseToday()
                return []
            }
            guard runtimeAdvanced else {
                return []
            }
            await apply(.stopForToday, at: reading)
        case .dismissProtectionSuppression:
            guard runtimeAdvanced else {
                return []
            }
            await apply(.dismissProtectionSuppression, at: reading)
        case let .setHistoryRetention(policy):
            guard permitsLegacyHistoryManagement, runtimeAdvanced else {
                return []
            }
            await apply(
                .setHistoryRetention(policy),
                at: reading
            )
        case .endCurrentPhase:
            guard runtimeAdvanced else {
                return []
            }
            if detachedBreakPresentation != nil {
                detachedBreakPresentation = nil
                breakPresentationIntentID = nil
                breakPresentationIsVisible = false
                return []
            }
            if
                sessionState.activeIntent?.source == .routine,
                sessionState.activeIntent?.kind == .timedRest
            {
                await apply(
                    .endCurrentRoutineRest(
                        routineContext(at: reading)
                    ),
                    at: reading
                )
            } else {
                await apply(.endCurrentIntent, at: reading)
            }
        case .deleteHistory:
            guard permitsLegacyHistoryManagement, runtimeAdvanced else {
                return []
            }
            let context = HistoryDeletionContext(
                currentWorkWindow: effectiveWorkWindow(
                    at: reading.wallTime
                ),
                newWorkdayInstanceID: makeID(),
                newLogicalWorkdayID: makeID()
            )
            if await apply(.deleteHistory(context), at: reading) {
                breakPresentationIntentID = nil
                breakPresentationIsVisible = false
                _ = await recordCurrentPresence(at: reading)
            }
        case .resetGentleLoop:
            guard runtimeAdvanced else { return [] }
            scheduledExecution?.suspendForStoreMaintenance()
            let reset = await resetGentleLoop(at: reading)
            scheduledExecution?.resumeAfterStoreMaintenance()
            guard reset else { return [] }
            return [.openOnboarding]
        }
        if runtimeAdvanced {
            await refreshScheduleNotifications(at: reading.wallTime)
        }
        return []
    }

    private func resetGentleLoop(
        at reading: ClockReading
    ) async -> Bool {
        let priorSessionState = sessionState
        let priorConfiguration = configuration
        let priorOnboardingProgress = onboardingProgress
        let priorM3Snapshot: M3DataSnapshot?
        do {
            priorM3Snapshot = try m3Repository?.loadSnapshot()
        } catch {
            Self.persistenceLogger.error(
                "Gentle Loop reset could not snapshot the local authority"
            )
            return false
        }
        let priorLaunchAtLoginEnabled = launchAtLoginEnabled
        let priorDiagnostics: [LocalDiagnosticEntry]
        do {
            priorDiagnostics = try await diagnostics
                .snapshotForReset()
        } catch {
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Gentle Loop reset could not snapshot diagnostics: \(description, privacy: .public)"
            )
            return false
        }
        let freshConfiguration = GentleLoopConfiguration.fresh(
            makeID: makeID
        )
        let freshOnboardingProgress = OnboardingProgress.afterReset(
            configuration: freshConfiguration
        )
        let freshSessionState =
            ResetRecoveryCoordinator.freshSessionState()
        var resetMarkerCreated = false
        var selectedDayPlansStageCreated = false
        var selectedDayPlansResetCommitted = false

        do {
            resetMarkerCreated = try ResetRecoveryCoordinator.begin(
                in: dataStoreURL,
                configuration: freshConfiguration,
                onboardingProgress: freshOnboardingProgress,
                admission: m3Repository?.rootAdmission
            )
            try await cancelScheduleNotificationsForReset(
                at: reading.wallTime
            )
            try launchAtLoginManager.setEnabled(false)
            if let m3Repository {
                let freshSession = SessionSnapshot(
                    state: freshSessionState,
                    lastDurableObservation: reading,
                    greatestTrustedWallTime: reading.wallTime,
                    processLifecycle: .running,
                    timeZoneIdentifier: timeZone.identifier
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let sessionRevision = try m3Repository.resetAuthority(
                    configuration: try encoder.encode(freshConfiguration),
                    onboarding: try encoder.encode(freshOnboardingProgress),
                    session: try encoder.encode(freshSession)
                )
                try await sessionPersistence?.adoptExternalReset(
                    to: freshSessionState,
                    at: reading,
                    timeZoneIdentifier: timeZone.identifier,
                    sessionRevision: sessionRevision
                )
            } else {
                try await configurationPersistence?.replaceForReset(
                    freshConfiguration
                )
                try await onboardingPersistence?.replaceForReset(
                    freshOnboardingProgress
                )
                try await sessionPersistence?.reset(
                    to: freshSessionState,
                    at: reading,
                    timeZoneIdentifier: timeZone.identifier
                )
            }
            try await diagnostics.removeAll()
            // The access file an earlier build may have left is emptied after
            // every other rollback-capable storage change.
            if let dataStoreURL {
                try FileEntitlementLedgerStore(
                    url: dataStoreURL.appending(
                        path: "entitlement-v1.json",
                        directoryHint: .notDirectory
                    ), admission: m3Repository?.rootAdmission
                ).clearForReset()
            }
            _ = try ResetRecoveryCoordinator.stageSelectedDayPlans(
                in: dataStoreURL, admission: m3Repository?.rootAdmission
            )
            selectedDayPlansStageCreated = true
            // The device icon choice is an app setting. It is removed only
            // here, past every rollback, while the marker still exists, so
            // an interruption repeats it in the resumed completion.
            iconPreference.resetToDefault()
            remindersPause.resetToDefault()
            // Once the marker and staged data begin their serialized commit,
            // a partial directory disposal cannot safely be rolled back.
            selectedDayPlansResetCommitted = true
            try ResetRecoveryCoordinator.commitSelectedDayPlanReset(
                in: dataStoreURL, admission: m3Repository?.rootAdmission
            )
        } catch {
            var rollbackSucceeded = true
            if selectedDayPlansResetCommitted {
                rollbackSucceeded = false
            } else if let m3Repository, let priorM3Snapshot {
                do {
                    guard let sessionRevision = priorM3Snapshot.runtime?
                        .sessionRevision else {
                        throw M3DataRepositoryError.storeUnavailable
                    }
                    try m3Repository.install(priorM3Snapshot)
                    try await sessionPersistence?.adoptExternalReset(
                        to: priorSessionState,
                        at: reading,
                        timeZoneIdentifier: timeZone.identifier,
                        sessionRevision: sessionRevision
                    )
                } catch {
                    rollbackSucceeded = false
                }
            } else if let sessionPersistence {
                do {
                    try await sessionPersistence.reset(
                        to: priorSessionState,
                        at: reading,
                        timeZoneIdentifier: timeZone.identifier
                    )
                } catch {
                    rollbackSucceeded = false
                }
            }
            if !selectedDayPlansResetCommitted {
                if m3Repository == nil {
                    do {
                        try await configurationPersistence?.replaceForReset(
                            priorConfiguration
                        )
                    } catch {
                        rollbackSucceeded = false
                    }
                    do {
                        try await onboardingPersistence?.replaceForReset(
                            priorOnboardingProgress
                        )
                    } catch {
                        rollbackSucceeded = false
                    }
                }
                do {
                    try launchAtLoginManager.setEnabled(
                        priorLaunchAtLoginEnabled
                    )
                } catch {
                    rollbackSucceeded = false
                }
                do {
                    try await diagnostics
                        .restoreAfterFailedReset(priorDiagnostics)
                } catch {
                    rollbackSucceeded = false
                }
                if selectedDayPlansStageCreated {
                    do {
                        try ResetRecoveryCoordinator
                            .restoreSelectedDayPlansAfterFailedReset(
                                in: dataStoreURL, admission: m3Repository?.rootAdmission
                            )
                    } catch {
                        rollbackSucceeded = false
                    }
                }
            }
            if resetMarkerCreated, rollbackSucceeded {
                do {
                    try ResetRecoveryCoordinator.complete(
                        in: dataStoreURL, admission: m3Repository?.rootAdmission
                    )
                } catch {
                    rollbackSucceeded = false
                }
            }
            resetRecoveryPending =
                ResetRecoveryCoordinator.isPending(in: dataStoreURL)
            if !rollbackSucceeded {
                enterResetRecoveryQuarantine()
                Self.persistenceLogger.error(
                    "Reset rollback incomplete; durable recovery remains pending"
                )
            }
            if rollbackSucceeded {
                await refreshScheduleNotifications(
                    at: reading.wallTime,
                    force: true
                )
            } else {
                try? await cancelScheduleNotificationsForReset(
                    at: reading.wallTime
                )
            }
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Gentle Loop reset failed: \(description, privacy: .public)"
            )
            return false
        }
        sessionState = freshSessionState
        configuration = freshConfiguration
        onboardingProgress = freshOnboardingProgress
        launchAtLoginEnabled = false
        breakPresentationIntentID = nil
        breakPresentationIsVisible = false
        detachedBreakPresentation = nil
        resetRecoveryPending = false
        resetGeneration &+= 1
        rebuildPlanAuthority()
        retireScheduledBreaksHistoryForReset()
        return true
    }

    /// Reset permanently removes history, so the days scheduled breaks ran
    /// from this calendar are removed too. The executor is suspended for the
    /// Reset and normally holds no run. A failure is logged; Reset itself has finished.
    private func retireScheduledBreaksHistoryForReset() {
        // A run whose store has not detached (it waits for Try Again) is
        // still open on disk: its day is left in place.
        guard scheduledExecution?.holdsCalendarRun != true else {
            Self.persistenceLogger.error("Reset left scheduled-breaks days: a run's store is still open")
            return
        }
        guard let admission = m3Repository?.rootAdmission,
              let scope = try? M3ExecutorLaunchScope.executing(dataRoot: admission.rootURL),
              FileManager.default.fileExists(atPath: scope.calendarDirectory.path) else { return }
        do {
            _ = try scope.withPlanningGate {
                try M3IsolatedLegacyHandover.retireAllHistory(in: scope.calendarDirectory)
            }
        } catch {
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Reset could not remove scheduled-breaks days: \(description, privacy: .public)"
            )
        }
        scheduledHistory = nil
    }

    /// A successful Reset removed every plan and re-anchored the session, so
    /// the launch resolution (read-only for mixed history, or another zone's
    /// anchor) no longer describes the store. The Reset's committed state
    /// (no plans, no Workday calendar, a session in this store's zone)
    /// resolves to that one writable zone, so authority is rebuilt from it
    /// without a read that could fail and strand the old binding. A failed or
    /// rolled-back Reset rebuilds nothing and keeps the current protection.
    private func rebuildPlanAuthority() {
        let zone = TimeZone(identifier: timeZone.identifier) ?? timeZone
        installPlanAuthority(.init(displayTimeZone: zone, writeTimeZone: zone))
    }

    /// Resolves plan authority again from the committed store, as every new
    /// writer does. Removing the last occurrence anchored in another zone,
    /// here or by another instance, moves authority to the session's zone;
    /// the transaction then refuses the old writer, so Schedule and reminders
    /// adopt the new one at their next refresh. A failed read keeps the
    /// current authority. Returns whether a different one was installed.
    @discardableResult
    public func refreshPlanAuthority() -> Bool {
        resolvePlanAuthority() ?? false
    }

    /// `refreshPlanAuthority`, or nil when the committed store could not be read.
    func resolvePlanAuthority() -> Bool? {
        guard makePlanCommandService != nil, let futureWorkdayService else { return false }
        guard let zones = try? futureWorkdayService.planTimeZones() else { return nil }
        if let current = planTimeZoneResolution, current.resolvesLike(zones) { return false }
        installPlanAuthority(zones)
        return true
    }

    private func installPlanAuthority(_ zones: PlanTimeZoneResolution) {
        guard let makePlanCommandService else { return }
        let service = makePlanCommandService(zones)
        planCommandService = service
        planTimeZoneResolution = zones
        onPlanAuthorityRebuilt?(service, zones.displayTimeZone)
    }

    var breakPreviewDeadline: Date? {
        guard let detachedBreakPresentation,
              detachedBreakPresentation.id == breakPresentationIntentID else { return nil }
        return detachedBreakPresentation.endsAt
    }

    public func dismissBreakPresentation() {
        breakPresentationIntentID = nil
        detachedBreakPresentation = nil
        breakPresentationIsVisible = false
    }

    public func updateBreakPresentationVisibility(
        _ isVisible: Bool
    ) async {
        let historyEntry = historySubmission
        await acquireOperation()
        defer {
            releaseOperation()
            if isCurrentHistorySubmission(historyEntry) { scheduleNextRuntimeWake() }
        }
        guard isCurrentHistorySubmission(historyEntry), !resetRecoveryPending else {
            return
        }
        guard breakPresentationIsVisible != isVisible else {
            return
        }
        breakPresentationIsVisible = isVisible
        let reading = readClock()
        _ = await advanceRuntimeState(to: reading)
    }

    public func breakPresentation() -> BreakPresentationViewState? {
        let reading = projectionReading(for: readClock())
        if
            let detachedBreakPresentation,
            detachedBreakPresentation.id == breakPresentationIntentID
        {
            let remaining = detachedBreakPresentation.endsAt
                .timeIntervalSince(reading.wallTime)
            guard remaining > 0 else {
                return nil
            }
            return BreakPresentationViewState(
                phaseID: detachedBreakPresentation.id,
                remainingSeconds: Int(ceil(remaining)),
                guidance: detachedBreakPresentation.guidance,
                extensionOptionsMinutes: [],
                isExtended: false,
                ambientSnapshot: ambient(at: reading.wallTime),
                isBreakPreview: true
            )
        }
        guard
            let intent = sessionState.activeIntent,
            intent.id == breakPresentationIntentID,
            intent.kind == .timedRest
        else {
            return nil
        }
        let remaining = intent.authoritativeRemainingDuration(
            at: reading
        ) ?? intent.wallProjectedRemainingDuration(
            at: reading.wallTime
        )
        let routineOccurrence = sessionState.activeRoutineRest.flatMap {
            intent.routineOccurrenceID == $0.id ? $0 : nil
        }
        let extensionProjection = restExtensionProjection(
            for: intent,
            routineOccurrence: routineOccurrence,
            at: reading
        )
        let isLong = routineOccurrence?.kind == .long
            || intent.clockAnchor.plannedDuration > 10 * 60
        return BreakPresentationViewState(
            phaseID: intent.id,
            remainingSeconds: Int(ceil(max(0, remaining))),
            guidance: isLong ? .standAndReset : .lookFartherAway,
            extensionOptionsMinutes:
                extensionProjection.optionsMinutes,
            isExtended: extensionProjection.total > 0,
            ambientSnapshot: ambient(at: reading.wallTime)
        )
    }

    public var breakPresentationExperience:
        BreakExperienceConfiguration
    {
        guard
            let detachedBreakPresentation,
            detachedBreakPresentation.id == breakPresentationIntentID
        else {
            return configuration.breakExperience
        }
        return detachedBreakPresentation.experience
    }

    public func updateConfiguration(
        _ nextConfiguration: GentleLoopConfiguration
    ) async throws {
        let historyEntry = historySubmission
        try await updateConfiguration(nextConfiguration, historyEntry: historyEntry)
    }

    private func updateConfiguration(_ nextConfiguration: GentleLoopConfiguration, historyEntry: UUID?) async throws {
        await acquireOperation()
        var shouldRescheduleRuntime = false
        defer {
            releaseOperation()
            if shouldRescheduleRuntime { scheduleNextRuntimeWake() }
        }
        guard isCurrentHistorySubmission(historyEntry), !terminationRequested, !historyRecoveryPending else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        guard !resetRecoveryPending else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        try await applyConfiguration(
            nextConfiguration,
            shouldRescheduleRuntime: &shouldRescheduleRuntime
        )
    }

    /// The body of `updateConfiguration`, for a caller that already holds
    /// the operation and has checked its refusals.
    private func applyConfiguration(
        _ nextConfiguration: GentleLoopConfiguration,
        shouldRescheduleRuntime: inout Bool
    ) async throws {
        shouldRescheduleRuntime = true
        try nextConfiguration.validate()
        guard
            nextConfiguration.isValidSuccessor(of: configuration)
        else {
            throw GentleLoopConfigurationApplicationError.conflict
        }
        guard nextConfiguration != configuration else {
            return
        }

        // Protected App selections and appearance are configuration-only.
        // Saving these must not reconcile a Rest or refresh notifications.
        let changesRuntimeSettings = nextConfiguration.workdayRules != configuration.workdayRules
            || nextConfiguration.routineCadence != configuration.routineCadence
            || nextConfiguration.scheduleRules != configuration.scheduleRules
            || nextConfiguration.interruptionProtection != configuration.interruptionProtection
            || nextConfiguration.breakExperience != configuration.breakExperience
        shouldRescheduleRuntime = changesRuntimeSettings
        // Adopt the transaction's own result. A separate read-back could fail
        // after commit and strand this instance on the superseded revision.
        configuration = try await configurationPersistence?.save(nextConfiguration)
            ?? nextConfiguration
        guard changesRuntimeSettings else {
            return
        }
        guard !terminationRequested, !historyRecoveryPending else {
            return
        }

        let reading = readClock()
        if await advanceRuntimeState(to: reading) {
            configurationReconciliationPending = false
            await checkpoint(at: reading)
        } else {
            configurationReconciliationPending = true
            Self.persistenceLogger.error(
                "Configuration saved; runtime reconciliation deferred"
            )
        }
        await refreshScheduleNotifications(
            at: reading.wallTime,
            force: true
        )
    }

    public func saveOnboardingProgress(
        _ progress: OnboardingProgress
    ) async throws {
        try await saveOnboardingProgress(progress, readIn: resetGeneration)
    }

    /// Saves a setup step edited from the draft read in `draftGeneration`.
    /// A Reset committed since then, even before this was called, replaced
    /// that draft, so the step throws `supersededByReset`. An unfinished
    /// draft never replaces a finished setup: the step throws
    /// `setupAlreadyCompleted`.
    func saveOnboardingProgress(
        _ progress: OnboardingProgress,
        readIn draftGeneration: UInt
    ) async throws {
        let historyEntry = historySubmission
        await acquireOperation(); defer { releaseOperation() }
        guard isCurrentHistorySubmission(historyEntry), !resetRecoveryPending, !historyRecoveryPending, !terminationRequested else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        guard draftGeneration == resetGeneration else {
            throw GentleLoopConfigurationApplicationError.supersededByReset
        }
        // Only a Reset reopens a finished setup. A step queued behind
        // Finish Setup, such as the Ready page's Preview, runs after the
        // whole completion and must not write its unfinished draft over it.
        guard progress.isCompleted || !onboardingProgress.isCompleted else {
            throw GentleLoopConfigurationApplicationError
                .setupAlreadyCompleted
        }
        var merged = progress
        merged.preserveAutomationResumeRequest(
            from: onboardingProgress
        )
        try merged.validate()
        try await onboardingPersistence?.save(merged)
        onboardingProgress = merged
    }

    public func completeOnboarding(
        _ progress: OnboardingProgress
    ) async throws {
        try await completeOnboarding(progress, readIn: resetGeneration)
    }

    /// Finish Setup runs as one operation, so a Reset runs wholly before
    /// it or wholly after it. One committed since the draft was read in
    /// `draftGeneration`, including while this waited for the operation,
    /// supersedes it: nothing is saved and it throws `supersededByReset`.
    func completeOnboarding(
        _ progress: OnboardingProgress,
        readIn draftGeneration: UInt
    ) async throws {
        let historyEntry = historySubmission
        // The configuration this was submitted against. A Settings save
        // that lands first makes it a conflict instead of being overwritten.
        let submittedConfiguration = configuration
        // Refused before waiting, as before: a submission during Clear
        // History maintenance or Reset recovery never queues.
        guard isCurrentHistorySubmission(historyEntry), !resetRecoveryPending else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        await acquireOperation()
        var shouldRescheduleRuntime = false
        defer {
            releaseOperation()
            if shouldRescheduleRuntime { scheduleNextRuntimeWake() }
        }
        guard isCurrentHistorySubmission(historyEntry), !resetRecoveryPending, !historyRecoveryPending, !terminationRequested else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        guard draftGeneration == resetGeneration else {
            throw GentleLoopConfigurationApplicationError.supersededByReset
        }
        var effectiveProgress = progress
        effectiveProgress.preserveAutomationResumeRequest(
            from: onboardingProgress
        )
        try effectiveProgress.validate()
        guard effectiveProgress.currentStep == .ready else {
            throw OnboardingProgressValidationError.invalidWorkdays
        }

        let nextConfiguration = try configuration(
            applying: effectiveProgress,
            to: submittedConfiguration
        )
        try await applyConfiguration(
            nextConfiguration,
            shouldRescheduleRuntime: &shouldRescheduleRuntime
        )
        // A quit can begin during the save; it never completes setup.
        guard !terminationRequested else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        // The save's runtime reconcile quarantines automation that was
        // still running, for example when setup finishes before the runtime
        // has started, and records a
        // resume request then. Setup honours it like one recorded earlier.
        effectiveProgress.preserveAutomationResumeRequest(
            from: onboardingProgress
        )
        try await finishOnboarding(effectiveProgress)
        // The save's reconcile may have quarantined automation again. Setup
        // honours its resume request before each runtime reconcile, where a
        // Schedule due now keeps its turn instead of being recorded as
        // suppressed, and once more after the last wait: the final check has
        // no wait after it. Setup is already saved as finished, so a failed
        // write is logged; automation stays paused.
        //
        // The runtime does not advance its trusted clock while setup is
        // unfinished. After a clock change since then, such as a correction
        // when the Mac wakes, the first reconcile only re-establishes the
        // clock, so setup runs one more, where the Schedule and routine take
        // their turn as Ready promised.
        var resumeFailed = false
        var checksClock = true
        var reconciled: Bool
        var reconcilesAgain: Bool
        repeat {
            if
                !terminationRequested,
                automationAwaitsSetupState(effectiveProgress),
                !(await bringAutomationToSetupState(effectiveProgress))
            {
                resumeFailed = true
                Self.persistenceLogger.error(
                    "Automation could not resume after setup finished"
                )
            }
            let clockChanged = checksClock
                && hasClockDiscontinuity(
                    from: lastTrustedClockReading,
                    to: readClock()
                )
            checksClock = false
            reconciled = await synchronizeRuntimeWithinOperation()
            reconcilesAgain = !terminationRequested
                && (
                    (clockChanged && reconciled)
                        || (
                            !resumeFailed
                                && automationAwaitsSetupState(
                                    effectiveProgress
                                )
                        )
                )
        } while reconcilesAgain
        // A reconcile that failed, such as the session write that begins the
        // first focus, is retried soon, as after a configuration save,
        // instead of waiting for the runtime's next boundary.
        if !reconciled, !terminationRequested {
            configurationReconciliationPending = true
            scheduleNextRuntimeWake()
        }
    }

    /// Runs inside `completeOnboarding`'s operation.
    ///
    /// Automation reaches the state setup promised before setup is saved as
    /// finished. A failed session write therefore leaves setup unfinished
    /// and Finish Setup can be tried again; after a relaunch, unfinished
    /// setup quarantines the runtime as before, keeping the resume request.
    private func finishOnboarding(_ effectiveProgress: OnboardingProgress) async throws {
        try launchAtLoginManager.setEnabled(
            effectiveProgress.launchAtLoginEnabled
        )

        guard await bringAutomationToSetupState(effectiveProgress) else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }

        var completed = effectiveProgress
        completed.markCompleted()
        try await onboardingPersistence?.save(completed)
        onboardingProgress = completed
        launchAtLoginEnabled = launchAtLoginManager.isEnabled
    }

    /// Whether automation has not yet been brought to the state `progress`
    /// asks for: a suspension to lift, or a pause that setup was asked to
    /// resume.
    private func automationAwaitsSetupState(
        _ progress: OnboardingProgress
    ) -> Bool {
        switch sessionState.automation {
        case .suspendedForAccess:
            return true
        case .paused(until: .indefinitely):
            return progress.shouldResumeAutomationOnCompletion
        default:
            return false
        }
    }

    /// Lifts setup's suspension and honours its resume request. False when a
    /// session write fails.
    private func bringAutomationToSetupState(
        _ progress: OnboardingProgress
    ) async -> Bool {
        if case .suspendedForAccess = sessionState.automation {
            guard await apply(.restorePaidAccess, at: readClock()) else {
                return false
            }
        }
        if
            progress.shouldResumeAutomationOnCompletion,
            case .paused(until: .indefinitely) = sessionState.automation
        {
            guard await apply(.resumeAutomation, at: readClock()) else {
                return false
            }
        }
        return true
    }

    /// When Finish Setup's automation begins the first focus, judged as
    /// `completeOnboarding` would apply `progress` now. Nil when automation
    /// stays off after setup (a pause the user chose), when a Schedule
    /// occurrence takes that turn, when no enabled workday lies ahead, or
    /// while the scheduled executor owns reminders: then the plan's own
    /// blocks start, not a routine focus.
    public func onboardingFirstFocus(
        for progress: OnboardingProgress
    ) async -> OnboardingFirstFocus? {
        let base = configuration
        guard
            !scheduledExecutionOwnsReminders,
            let chosen = try? configuration(applying: progress, to: base)
        else {
            return nil
        }
        // Setup's Workday choices are saved the way Settings saves them; the
        // store derives the committed value (today's window stays fixed once
        // a Workday exists) from the same evidence a save would read, off
        // the main actor.
        let projected: GentleLoopConfiguration
        if let configurationPersistence {
            guard
                let value = try? await configurationPersistence
                    .projectedCommit(chosen),
                configuration == base
            else {
                return nil
            }
            projected = value
        } else {
            projected = chosen
        }
        let now = readClock().wallTime
        guard
            let resumesAt = automationResumes(
                after: progress,
                at: now,
                in: projected
            )
        else {
            return nil
        }
        let firstFocus: OnboardingFirstFocus
        let startsAt: Date
        if resumesAt == now, effectiveWorkWindow(at: now, in: projected) != nil {
            firstFocus = .atFinish
            startsAt = now
        } else if let window = nextWorkWindow(from: resumesAt, in: projected) {
            firstFocus = .atWorkdayStart(
                window.startAt,
                timeZoneIdentifier: window.timeZoneIdentifier
            )
            startsAt = window.startAt
        } else {
            return nil
        }
        // A Schedule occurrence due then takes that turn instead. A Stop for
        // Today ends only when the routine enters a new workday, and the
        // Schedule reconciles before the routine, so while automation is
        // stopped it records an occurrence that comes due as suppressed; then
        // only one already waiting or running counts.
        let automationIsStopped: Bool
        if case .stoppedForLogicalWorkday = sessionState.automation {
            automationIsStopped = true
        } else {
            automationIsStopped = false
        }
        guard
            !scheduleHoldsRoutine(
                at: startsAt,
                now: now,
                in: projected,
                countsDueOccurrences: !automationIsStopped
            )
        else {
            return nil
        }
        return firstFocus
    }

    /// Whether a Schedule occurrence can hold the routine at `date`, as
    /// `ScheduleSessionReducer` reconciles it: one waiting or running now,
    /// or, when `countsDueOccurrences`, one not already recorded whose time
    /// has come by `date` and which still runs then (until its end) and can
    /// still start: some moment from `now` and from its own start comes
    /// before its grace ends, so Finish Setup's first reconcile or its own
    /// time can start it (with no grace, it expires as it comes due).
    /// Whether it does start, on presence or confirmation, cannot be known
    /// ahead, so it counts. A later occurrence only takes over once its own
    /// time comes.
    private func scheduleHoldsRoutine(
        at date: Date,
        now: Date,
        in configuration: GentleLoopConfiguration,
        countsDueOccurrences: Bool
    ) -> Bool {
        if
            sessionState.pendingScheduleOccurrence != nil
                || sessionState.activeScheduleOccurrence != nil
        {
            return true
        }
        guard countsDueOccurrences else {
            return false
        }
        let recorded = sessionState.completedScheduleOccurrences.map {
            $0.occurrence.id
        }
        return ScheduleRecurrenceResolver.relevantOccurrences(
            at: date,
            rules: configuration.scheduleRules,
            timeZone: timeZone
        ).contains { occurrence in
            occurrence.scheduledStartAt <= date
                && date < occurrence.scheduledEndAt
                && max(now, occurrence.scheduledStartAt)
                    < min(occurrence.graceEndsAt, occurrence.scheduledEndAt)
                && !recorded.contains {
                    $0.ruleID == occurrence.id.ruleID
                        && $0.logicalLocalDate == occurrence.id.logicalLocalDate
                }
        }
    }

    /// When the routine may run after `finishOnboarding`, judged as the
    /// routine reducer judges `sessionState.automation`: a pause whose time
    /// has passed resumes, Stop for Today holds only the workday it
    /// stopped, and an indefinite pause or access suspension resumes only
    /// when setup was asked to resume it. Nil while a pause the user chose
    /// is kept.
    private func automationResumes(
        after progress: OnboardingProgress,
        at now: Date,
        in projected: GentleLoopConfiguration
    ) -> Date? {
        switch sessionState.automation {
        case .running:
            return now
        case let .paused(until: .date(date)):
            return date <= now ? now : nil
        case .suspendedForAccess, .paused(until: .indefinitely):
            return progress.shouldResumeAutomationOnCompletion
                || onboardingProgress.shouldResumeAutomationOnCompletion
                ? now : nil
        case let .stoppedForLogicalWorkday(logicalWorkdayID):
            // The stop holds while the window read now belongs to the
            // workday it stopped; a later window starts a new workday.
            guard
                let window = effectiveWorkWindow(at: now, in: projected),
                sessionState.workdayInstances.contains(where: {
                    $0.logicalWorkdayID == logicalWorkdayID
                        && $0.matches(window)
                })
            else {
                return now
            }
            return window.endAt
        }
    }

    public func setLaunchAtLoginEnabled(
        _ enabled: Bool
    ) throws {
        guard !resetRecoveryPending, !historyRecoveryPending, !terminationRequested else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        try launchAtLoginManager.setEnabled(enabled)
        launchAtLoginEnabled = launchAtLoginManager.isEnabled
    }

    /// Mirrors the refusals at the top of `send(_:)`: while any holds, it
    /// performs Quit and nothing else, so no surface may offer a control
    /// or open a window for one.
    var refusesOrdinaryActions: Bool {
        terminationRequested
            || submissionDrainRequested
            || historyRecoveryPending
            || resetRecoveryPending
    }

    /// The actions `send(_:)` still performs while setup is unfinished.
    /// Everything else is dropped, so no surface may offer it then.
    static func isAvailableBeforeOnboardingCompletes(
        _ action: AppAction
    ) -> Bool {
        switch action {
        case
            .openToday,
            .openOnboarding,
            .openSettings,
            .startBreakPreview,
            .resetGentleLoop,
            .quit:
            true
        default:
            false
        }
    }

    public func status() -> StatusPopoverViewState {
        // While an Ask First click's record is written on its own thread, a
        // status read would wait for it (the menu bar re-reads every 30 s):
        // show the last status until the record is in. Either way it reads
        // the count of records written, so a view shown the last status is
        // drawn again once the record is in.
        _ = offMainWritesEnded
        if StorageOffMainWrite.isActive, let lastStatus { return lastStatus }
        let reading = projectionReading(for: readClock())
        let state = status(at: reading)
        lastStatus = state
        return state
    }
    @ObservationIgnored private var lastStatus: StatusPopoverViewState?
    /// Ask First records written off the main thread, counted as each one's
    /// click is done: what status() shows may have changed.
    var offMainWritesEnded = 0

    private func status(
        at reading: ClockReading
    ) -> StatusPopoverViewState {
        let activeIntent = sessionState.activeIntent
        let pendingRest = sessionState.pendingRoutineRest
        let pendingSchedule = sessionState.pendingScheduleOccurrence
        let pendingScheduleIsPrimary =
            pendingSchedule != nil
                && activeIntent?.source != .manual
        let protectionDelay = protectionDelay(
            pendingRoutineRest: pendingRest,
            pendingSchedule: pendingScheduleIsPrimary
                ? pendingSchedule
                : nil,
            at: reading
        )
        let timeline = timeline(at: reading)
        let scheduledBlock = activeIntent == nil && pendingRest == nil && !pendingScheduleIsPrimary
            && scheduledExecutionOwnsReminders
            ? scheduledBlockInProgress.flatMap { $0.startsAt <= reading.wallTime ? $0.effective(at: reading.wallTime) : nil } : nil
        let phase: StatusPhase
        var controls: [StatusControl]
        var restExtensionMinutes: Int?

        if let pendingSchedule, pendingScheduleIsPrimary {
            phase = pendingSchedule.occurrence.kind == .focus
                ? .focusPending
                : .breakPending
            controls = [
                .beginScheduled,
                .snoozeSchedule,
                .skipSchedule,
            ]
        } else if pendingRest != nil {
            phase = .breakPending
            controls = [.beginRest, .snooze, .skip]
        } else {
            switch activeIntent?.kind {
        case .some(.focus):
            phase = .focus
            controls = [.endFocus, .startRest]
        case .some(.timedRest):
            phase = .rest
            controls = [.endRest]
            let routineOccurrence = sessionState.activeRoutineRest
                .flatMap {
                    activeIntent?.routineOccurrenceID == $0.id
                        ? $0 : nil
                }
            if
                let activeIntent,
                (
                    activeIntent.source != .routine
                        || routineOccurrence != nil
                )
            {
                let optionsMinutes = restExtensionProjection(
                    for: activeIntent,
                    routineOccurrence: routineOccurrence,
                    at: reading
                ).optionsMinutes
                if let minutes = optionsMinutes.contains(5)
                    ? 5 : optionsMinutes.max()
                {
                    restExtensionMinutes = minutes
                    controls.append(.extend)
                }
            }
            if activeIntent?.source != .routine {
                controls.append(.startFocus)
            }
            if activeIntent?.id != breakPresentationIntentID {
                controls.insert(.showBreak, at: 0)
            }
        case nil:
            if let scheduledBlock {
                phase = scheduledBlock.kind == .focus ? .focus : .rest
                controls = [.startFocus, .startRest]
            } else if sessionState.automation != .running, !scheduledExecutionOwnsReminders {
                phase = .paused
                controls = [.resume, .startFocus, .startRest]
            } else {
                phase = .ready
                controls = [.startFocus, .startRest]
            }
            }
        }
        if pendingSchedule != nil, activeIntent?.source == .manual {
            controls.append(contentsOf: [
                .snoozeSchedule,
                .skipSchedule,
            ])
        }
        if refusesOrdinaryActions {
            // send(_:) honours only Quit, which the footer already offers.
            controls = []
            restExtensionMinutes = nil
        } else if !onboardingProgress.isCompleted {
            // send(_:) drops runtime work until setup finishes, so the only
            // control that can act here is the way back to setup.
            controls = [.continueSetup]
            restExtensionMinutes = nil
        }
        return StatusPopoverViewState(
            phase: phase,
            remainingSeconds: Int(ceil(
                (pendingScheduleIsPrimary ? pendingSchedule : nil).map {
                    max(
                        0,
                        min(
                            $0.occurrence.graceEndsAt,
                            $0.occurrence.scheduledEndAt
                        ).timeIntervalSince(reading.wallTime)
                    )
                } ?? pendingRest.map {
                    max(
                        0,
                        $0.scheduledStartAt.timeIntervalSince(
                            reading.wallTime
                        )
                    )
                } ?? activeIntent?.authoritativeRemainingDuration(
                    at: reading
                ) ?? scheduledBlock?.remaining(at: reading.wallTime) ?? 0
            )),
            nextTransition: (pendingScheduleIsPrimary
                ? pendingSchedule
                : nil).map {
                let occurrence = $0.occurrence
                return StatusTransition(
                    at: $0.eligibleAt,
                    destination: occurrence.kind == .focus
                        ? .focus
                        : .rest,
                    plannedDurationSeconds: Int(max(
                        0,
                        occurrence.scheduledEndAt.timeIntervalSince(
                            $0.eligibleAt
                        )
                    ))
                )
            } ?? pendingRest.map {
                StatusTransition(
                    at: $0.scheduledStartAt,
                    destination: .rest,
                    plannedDurationSeconds: Int($0.plannedDuration)
                )
            } ?? nextTransition(for: activeIntent, at: reading)
                ?? scheduledBlock?.transition,
            context: pendingScheduleIsPrimary || scheduledBlock != nil
                ? .schedule
                : pendingRest == nil
                    ? context(for: activeIntent?.source)
                    : .routine,
            controls: controls,
            restExtensionMinutes: restExtensionMinutes,
            phaseProgress: phaseProgress(
                for: activeIntent,
                at: reading
            ) ?? scheduledBlock?.progress(at: reading.wallTime),
            todaySummary: TodaySummary(
                activeUseSeconds: timeline.elapsedDuration(for: .activeUse),
                breakScreenSeconds: timeline.elapsedDuration(
                    for: .breakScreenVisible
                ),
                awaySeconds: timeline.elapsedDuration(for: .away),
                unknownSeconds: timeline.elapsedDuration(for: .unknown)
            ),
            timeZoneIdentifier: timeZone.identifier,
            isPreview: isPreview,
            isOutsideWorkWindow: routineIsEnabled
                && effectiveWorkWindow(at: reading.wallTime) == nil,
            showsHistoryDeletedNotice:
                sessionState.historyDeletionAt != nil,
            protectionDelay: protectionDelay,
            // Its Dismiss is dropped until setup finishes and while
            // send(_:) refuses ordinary actions; keep it for then.
            protectionSuppression:
                onboardingProgress.isCompleted && !refusesOrdinaryActions
                    ? sessionState.protectionSuppression
                    : nil,
            // send(_:) drops both window actions while it honours only Quit.
            offersOpenAndSettings: !refusesOrdinaryActions
        )
    }

    private func protectionDelay(
        pendingRoutineRest: RoutineRestOccurrence?,
        pendingSchedule: PendingScheduleOccurrence?,
        at reading: ClockReading
    ) -> ProtectionDelayViewState? {
        let evaluation = protectionEvaluation(
            at: reading.wallTime
        )
        if
            let pendingSchedule,
            pendingSchedule.reason == .protectionBlocked
                || pendingSchedule.reason == .protectionUnknown,
            evaluation.confidence != .clear
        {
            return ProtectionDelayViewState(
                confidence: evaluation.confidence,
                reason: evaluation.reason,
                reevaluationAt: pendingSchedule.eligibleAt
            )
        }
        guard let pendingRoutineRest else {
            return nil
        }
        if
            pendingRoutineRest.totalProtectionDeferredDuration > 0,
            evaluation.confidence != .clear
        {
            return ProtectionDelayViewState(
                confidence: evaluation.confidence,
                reason: evaluation.reason,
                reevaluationAt: pendingRoutineRest.scheduledStartAt
            )
        }
        let ordinaryExpiry = min(
            pendingRoutineRest.scheduledStartAt
                .addingTimeInterval(5 * 60),
            pendingRoutineRest.latestStartAt
        )
        guard
            evaluation.confidence == .unknown,
            reading.wallTime >= pendingRoutineRest.scheduledStartAt,
            reading.wallTime < ordinaryExpiry
        else {
            return nil
        }
        return ProtectionDelayViewState(
            confidence: .unknown,
            reason: evaluation.reason,
            reevaluationAt: min(
                reading.wallTime.addingTimeInterval(30),
                ordinaryExpiry
            )
        )
    }

    public func today() -> TodayWindowViewState {
        let reading = projectionReading(for: readClock())
        let recorded = scheduledHistoryToday(at: reading.wallTime)
        let status = status(at: reading)
        var state = TodayWindowViewState(
            status: status,
            timeline: timeline(at: reading, plan: planOutlook(), scheduledDay: recorded),
            ambientSnapshot: ambient(at: reading.wallTime)
        )
        state.scheduled = scheduledToday(recorded, controls: status.controls, at: reading)
        return state
    }

    /// Today as the scheduled executor runs it. Nil, so Today keeps its
    /// earlier content, while it does not own reminders, before setup is
    /// finished, and until today's plan has been read.
    private func scheduledToday(
        _ recorded: M3ScheduledHistoryDay?, controls: [StatusControl], at reading: ClockReading
    ) -> TodayScheduledViewState? {
        guard scheduledExecutionOwnsReminders, onboardingProgress.isCompleted, let plans = panelPlans else { return nil }
        let now = reading.wallTime
        let zone = configuration.workdayCalendar
            .flatMap { TimeZone(identifier: $0.anchorTimeZoneIdentifier) } ?? timeZone
        let date = WorkdayCalendar.date(at: now, in: zone)
        let manual = sessionState.activeIntent.map { intent in
            TodayScheduledProjector.ManualTimer(
                id: intent.id, isRest: intent.kind == .timedRest, startedAt: min(intent.startedAt, now),
                endsAt: now.addingTimeInterval(intent.authoritativeRemainingDuration(at: reading)
                    ?? intent.wallProjectedRemainingDuration(at: now))
            )
        }
        do {
            let window = try configuration.workWindow(on: date, fallbackTimeZone: zone)
            return try TodayScheduledProjector.project(.init(
                now: now, dateKey: date.storageKey, timeZone: zone,
                workday: window.map {
                    .init(ruleID: $0.ruleID, ruleRevision: $0.ruleRevision, localDayKey: $0.localDayKey,
                          startsAt: $0.startAt, endsAt: $0.endAt, timeZoneIdentifier: $0.timeZoneIdentifier)
                },
                plan: plans.today, tomorrow: plans.tomorrow,
                planTimeZone: TimeZone(identifier: plans.zoneIdentifier) ?? zone,
                recorded: recorded, run: scheduledRunNow, block: scheduledBlockInProgress,
                restMode: scheduledExecution?.restPresentation.restPresentationMode,
                pausedToday: remindersPause.isPausedToday, manual: manual, controls: controls
            ))
        } catch {
            let description = String(describing: error)
            Self.logger.error("Scheduled Today projection rejected: \(description, privacy: .public)")
            return nil
        }
    }

    /// The Schedule adapter receives the same injected clock as the running
    /// app, which keeps Debug fixture day selection deterministic.
    public func scheduleInitialDate() -> Date {
        readClock().wallTime
    }

    public func insights() -> InsightsViewState {
        let reading = projectionReading(for: readClock())
        return HistoryPresentationProjector.project(
            state: sessionState,
            workdayRules: workdayRules,
            through: reading.wallTime,
            timeZone: timeZone,
            permitsLegacyHistoryManagement: permitsLegacyHistoryManagement,
            scheduledDays: scheduledHistoryReader()?.days(
                HistoryPresentationProjector.dayKeys(through: reading.wallTime, timeZone: timeZone),
                observedAt: reading.wallTime
            ) ?? [:]
        )
    }

    /// Reads, never writes, the days scheduled breaks ran from this calendar.
    /// Recreated when Clear History or a reopen replaces the calendar. Nothing
    /// is read while Clear History or its recovery has the calendar.
    private func scheduledHistoryReader() -> M3ScheduledHistoryReader? {
        #if DEBUG
        if let scheduledHistoryReaderForTesting { return scheduledHistoryReaderForTesting }
        #endif
        guard !historyRecoveryPending, !resetRecoveryPending,
              let repository = m3Repository, let admission = repository.rootAdmission,
              let scope = try? M3ExecutorLaunchScope.executing(dataRoot: admission.rootURL) else { return nil }
        if let reader = scheduledHistory, reader.calendar == admission.stamp,
           reader.calendarDirectory == scope.calendarDirectory {
            return reader
        }
        let reader = M3ScheduledHistoryReader(calendarDirectory: scope.calendarDirectory, calendar: admission.stamp,
            historyCutoff: { [weak repository] in
                guard let repository else { throw M3DataRepositoryError.storeUnavailable }
                return try repository.loadSnapshot().retentionState?.historyClearedBefore
            },
            executingRun: { [weak self] in self?.scheduledExecution?.executingRun },
            pauses: { [remindersPause] in remindersPause.log.intervals(observedAt: $0) })
        scheduledHistory = reader
        return reader
    }

    /// Today's local day for scheduled breaks' records: the workday calendar's anchor day.
    private func scheduledHistoryToday(at date: Date) -> M3ScheduledHistoryDay? {
        guard let reader = scheduledHistoryReader() else { return nil }
        let zone = configuration.workdayCalendar
            .flatMap { TimeZone(identifier: $0.anchorTimeZoneIdentifier) } ?? timeZone
        return reader.day(WorkdayCalendar.date(at: date, in: zone).storageKey, observedAt: date)
    }

    public func historyCSV() -> String {
        let reading = projectionReading(for: readClock())
        return HistoryCSVExporter.render(
            HistoryAggregator.summarize(
                sessionState,
                through: reading.wallTime
            )
        )
    }

    public var timeline: TodayTimeline {
        timeline(at: projectionReading(for: readClock()))
    }

    private func timeline(
        at reading: ClockReading,
        plan: PanelPlanOutlook? = nil,
        scheduledDay: M3ScheduledHistoryDay?? = nil
    ) -> TodayTimeline {
        let seed = timelineSeed(for: reading.wallTime)
        do {
            return try TodayTimelineProjector.project(
                seed: seed,
                sessionState: sessionState,
                at: reading,
                scheduleRules: scheduleRules,
                timeZone: timeZone,
                scheduledDay: scheduledDay ?? scheduledHistoryToday(at: reading.wallTime),
                plan: plan
            )
        } catch {
            let errorDescription = String(describing: error)
            Self.logger.error(
                "Today projection rejected; fallback seed: \(errorDescription, privacy: .public)"
            )
            return seed
        }
    }

    /// Reconciles an external configuration save before this process offers
    /// another local edit. This is deliberately a read/reconcile operation;
    /// it never retries or overwrites the external change.
    public func reloadConfigurationFromPersistence() async throws {
        let historyEntry = historySubmission
        await acquireOperation()
        defer {
            releaseOperation()
            if isCurrentHistorySubmission(historyEntry) { scheduleNextRuntimeWake() }
        }
        guard isCurrentHistorySubmission(historyEntry), !terminationRequested && !submissionDrainRequested && !historyRecoveryPending, !resetRecoveryPending,
              let persisted = try await configurationPersistence?.load()
        else {
            throw GentleLoopConfigurationApplicationError
                .runtimeReconciliationFailed
        }
        try persisted.validate()
        guard persisted != configuration else { return }
        await reconcile(adopting: persisted)
    }

    /// Adopts the configuration a Schedule Workday save committed, from that
    /// transaction's own result. A separate read-back can fail after the
    /// commit and leave Settings on the superseded revision, so its next
    /// healthy save would be refused as stale. Only the exact Workday-calendar
    /// successor of this instance's configuration is adopted; a result that a
    /// later save, reload or Reset already superseded is ignored, so it can
    /// never roll this instance back or hide a real conflict. Writes nothing.
    @discardableResult
    public func adoptCommittedWorkdayConfiguration(
        _ committed: GentleLoopConfiguration
    ) async -> Bool {
        let historyEntry = historySubmission
        await acquireOperation()
        defer {
            releaseOperation()
            if isCurrentHistorySubmission(historyEntry) { scheduleNextRuntimeWake() }
        }
        guard isCurrentHistorySubmission(historyEntry), !terminationRequested, !resetRecoveryPending,
              let calendar = committed.workdayCalendar,
              committed == configuration.withNextRevision(workdayCalendar: calendar),
              (try? committed.validate()) != nil
        else { return false }
        await reconcile(adopting: committed)
        return true
    }

    private func reconcile(
        adopting persisted: GentleLoopConfiguration
    ) async {
        configuration = persisted
        let reading = readClock()
        if await advanceRuntimeState(to: reading) {
            configurationReconciliationPending = false
            await checkpoint(at: reading)
        } else {
            configurationReconciliationPending = true
            Self.persistenceLogger.error(
                "Configuration adopted; runtime reconciliation deferred"
            )
        }
        await refreshScheduleNotifications(
            at: reading.wallTime,
            force: true
        )
    }

    public func ambient(at date: Date) -> AmbientSnapshot {
        AmbientSnapshotResolver.resolve(
            at: date,
            timeZone: timeZone
        )
    }

    @discardableResult
    private func apply(
        _ action: SessionAction,
        at reading: ClockReading
    ) async -> Bool {
        let command = SessionCommand(
            id: makeID(),
            clock: reading,
            action: action
        )
        if let sessionPersistence {
            do {
                let reduction = try await sessionPersistence
                    .process(command)
                sessionState = reduction.state
                return reduction.result == .applied
            } catch {
                let description = String(describing: error)
                Self.persistenceLogger.error(
                    "Session commit failed: \(description, privacy: .public)"
                )
                return false
            }
        } else {
            let reduction = SessionReducer.reduce(
                sessionState,
                command: command
            )
            sessionState = reduction.state
            return reduction.result == .applied
        }
    }

    public func currentDate() -> Date {
        projectionReading(for: readClock()).wallTime
    }

    /// Today's saved plan as the menu-bar panel lists it, from the plans
    /// last read; nil until a read for today has finished, when no plan
    /// authority is installed, or when the plan cannot be read (the panel
    /// then renders as before). Calling it schedules a new read once the
    /// last one is a minute old; the read runs after the render, never in it.
    public func planOutlook() -> PanelPlanOutlook? {
        guard planCommandService != nil else { return nil }
        let now = currentDate()
        let zone = selectedPlanTimeZone
        if panelPlansNeedRefresh(now: now, zone: zone) {
            schedulePanelPlanRead()
        }
        guard let plans = panelPlans, plans.zoneIdentifier == zone.identifier,
              plans.today.date == LocalPlanCommandEnvironment.currentLocalDate(now: now, timeZone: zone)
        else { return nil }
        return PanelPlanOutlook.make(today: plans.today, tomorrow: plans.tomorrow, now: now, timeZone: zone)
    }

    /// Reads the plans again soon, on the main actor but outside any render:
    /// after a Schedule save, and when the panel opens. The plan authority's
    /// own adapters belong to the main actor, so the read stays on it.
    public func schedulePanelPlanRead() {
        guard planCommandService != nil, !panelPlanReadScheduled else { return }
        panelPlanReadScheduled = true
        Task { @MainActor [weak self] in
            self?.panelPlanReadScheduled = false
            self?.refreshPanelPlans()
        }
    }

    /// Reads today's and tomorrow's plans now and keeps them for
    /// `planOutlook()`. A failed read clears them.
    public func refreshPanelPlans() {
        guard let planCommandService else {
            panelPlans = nil
            return
        }
        let now = currentDate()
        let zone = selectedPlanTimeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = LocalPlanCommandEnvironment.currentLocalDate(now: now, timeZone: zone)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)
            .map { LocalPlanCommandEnvironment.currentLocalDate(now: $0, timeZone: zone) }
        guard let todayPlan = try? planCommandService.load(for: today) else {
            panelPlans = nil
            panelPlanReadFailedAt = now
            return
        }
        panelPlanReadFailedAt = nil
        panelPlans = PanelPlans(
            zoneIdentifier: zone.identifier, today: todayPlan,
            tomorrow: tomorrow.flatMap { try? planCommandService.load(for: $0) }, readAt: now
        )
    }

    private func panelPlansNeedRefresh(now: Date, zone: TimeZone) -> Bool {
        // A failed read is retried after a minute, not on every redraw.
        if let failedAt = panelPlanReadFailedAt, abs(now.timeIntervalSince(failedAt)) < 60 {
            return false
        }
        guard let plans = panelPlans, plans.zoneIdentifier == zone.identifier,
              plans.today.date == LocalPlanCommandEnvironment.currentLocalDate(now: now, timeZone: zone)
        else { return true }
        return abs(now.timeIntervalSince(plans.readAt)) >= 60
    }

    public func availableProtectionApplications()
        -> [ProtectionApplicationDescriptor]
    {
        readProtectionApplications()
    }

    public func currentProtectionEvaluation()
        -> InterruptionProtectionEvaluation
    {
        protectionEvaluation(at: currentDate())
    }

    public func startRuntime() async {
        let historyEntry = historySubmission
        guard !runtimeStarted, !terminationRequested && !submissionDrainRequested && !historyRecoveryPending else {
            return
        }
        guard !resetRecoveryRequiresRelaunch else {
            return
        }
        guard await completePendingResetRecovery(historyEntry: historyEntry) else {
            return
        }
        guard isCurrentHistorySubmission(historyEntry) else { return }
        runtimeStarted = true
        await liftAccessSuspension(historyEntry: historyEntry)
        await synchronizeRuntime(historyEntry: historyEntry)
        guard isCurrentHistorySubmission(historyEntry), !terminationRequested && !submissionDrainRequested && !historyRecoveryPending else {
            return
        }
        await refreshScheduleNotifications(
            at: projectionReading(for: readClock()).wallTime,
            force: true
        )
    }

    @discardableResult
    public func completePendingResetRecovery() async -> Bool {
        let historyEntry = historySubmission
        return await completePendingResetRecovery(historyEntry: historyEntry)
    }

    private func completePendingResetRecovery(historyEntry: UUID?) async -> Bool {
        await acquireOperation()
        defer {
            releaseOperation()
        }
        guard isCurrentHistorySubmission(historyEntry) else { return false }
        guard resetRecoveryPending else {
            return true
        }
        guard !resetRecoveryRequiresRelaunch else {
            return false
        }
        do {
            try await cancelScheduleNotificationsForReset(
                at: projectionReading(for: readClock()).wallTime
            )
            // Repeats the interrupted reset's icon removal before its marker
            // commits; idempotent if the first attempt already ran.
            iconPreference.resetToDefault()
            remindersPause.resetToDefault()
            try ResetRecoveryCoordinator.commitSelectedDayPlanReset(
                in: dataStoreURL, admission: m3Repository?.rootAdmission
            )
            resetRecoveryPending = false
            return true
        } catch {
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Reset recovery remains pending: \(description, privacy: .public)"
            )
            return false
        }
    }

    public func stopRuntime() {
        runtimeStarted = false
        runtimeWakeGeneration &+= 1
        runtimeWake?.cancel()
        runtimeWake = nil
    }

    private func enterResetRecoveryQuarantine() {
        // The marker may already be gone if staged plan disposal failed after
        // its serialized commit. Keep every ordinary command gated until the
        // process relaunches and bootstrap retries orphan-stage cleanup.
        resetRecoveryPending = true
        resetRecoveryRequiresRelaunch = true
        runtimeStarted = false
        runtimeWakeGeneration &+= 1
        runtimeWake?.cancel()
        runtimeWake = nil
        detachedBreakPresentation = nil
        breakPresentationIntentID = nil
        breakPresentationIsVisible = false
    }

    public func prepareForOrderlyShutdown() async {
        // The scheduled run records its clean exit while the calendar is still open.
        scheduledExecution?.shutdown()
        requestOrderlyTermination()
        await acquireOperation()
        defer {
            releaseOperation()
        }
        await diagnostics.stopAndDrain()
        if historyRecoveryPending {
            orderlyShutdownPrepared = closeAuthorityForTermination()
            return
        }
        guard !orderlyShutdownPrepared else {
            return
        }
        guard !resetRecoveryPending else {
            orderlyShutdownPrepared = closeAuthorityForTermination()
            return
        }
        let reading = readClock()
        guard await advanceRuntimeState(to: reading) else {
            return
        }
        guard await markOrderlyShutdown(at: reading) else { return }
        orderlyShutdownPrepared = closeAuthorityForTermination()
    }

    private func closeAuthorityForTermination() -> Bool {
        do {
            try m3Repository?.shutdown()
            try m3Repository?.rootAdmission?.close()
            return true
        } catch {
            Self.persistenceLogger.error("Authority did not detach cleanly for termination")
            return false
        }
    }

    /// An earlier build suspended automation when its access check failed.
    /// Nothing lifts that now, so a finished setup resumes at launch.
    /// Unfinished setup keeps its own suspension until Finish Setup.
    private func liftAccessSuspension(historyEntry: UUID?) async {
        await acquireOperation()
        defer { releaseOperation() }
        guard
            isCurrentHistorySubmission(historyEntry),
            onboardingProgress.isCompleted,
            case .suspendedForAccess = sessionState.automation
        else {
            return
        }
        let reading = projectionReading(for: readClock())
        guard await apply(.restorePaidAccess, at: reading) else { return }
        _ = await apply(.resumeAutomation, at: reading)
    }

    /// Handles scheduled wakes and lifecycle boundaries outside SwiftUI body
    /// evaluation, then re-arms the next continuous-clock wake.
    public func synchronizeRuntime() async {
        let historyEntry = historySubmission
        await synchronizeRuntime(historyEntry: historyEntry)
    }

    private func synchronizeRuntime(historyEntry: UUID?) async {
        await acquireOperation()
        defer {
            releaseOperation()
        }
        guard isCurrentHistorySubmission(historyEntry) else {
            return
        }
        await synchronizeRuntimeWithinOperation()
    }

    /// The body of `synchronizeRuntime`, for a caller that already holds
    /// the operation.
    /// False when the runtime state could not be advanced, such as after a
    /// failed session write.
    @discardableResult
    private func synchronizeRuntimeWithinOperation() async -> Bool {
        guard
            !terminationRequested && !submissionDrainRequested && !historyRecoveryPending,
            !resetRecoveryPending
        else {
            return true
        }
        retireScheduledBreaksHistoryAtLaunch()
        let reading = readClock()
        let advanced = await advanceRuntimeState(to: reading)
        if advanced {
            synchronizeBreakPresentationRequest()
            configurationReconciliationPending = false
            await checkpoint(at: reading)
            await refreshScheduleNotifications(at: reading.wallTime)
        }
        scheduleNextRuntimeWake(evaluatedAt: reading)
        return advanced
    }

    /// Applies the immutable presence fact captured at a macOS lifecycle
    /// notification, rather than resampling after asynchronous delivery.
    public func synchronizePresenceBoundary(
        _ boundary: SystemPresenceBoundary
    ) async {
        let historyEntry = historySubmission
        await acquireOperation()
        defer {
            releaseOperation()
        }
        guard
            isCurrentHistorySubmission(historyEntry),
            !terminationRequested && !submissionDrainRequested && !historyRecoveryPending,
            !resetRecoveryPending
        else {
            return
        }
        if await advanceRuntimeState(
            to: boundary.reading,
            deadlinePresenceOverride: boundary.deadlinePresence,
            observationPresenceOverride: boundary.observationPresence
        ) {
            synchronizeBreakPresentationRequest()
            configurationReconciliationPending = false
            await checkpoint(at: boundary.reading)
            await refreshScheduleNotifications(
                at: boundary.reading.wallTime
            )
        }
        scheduleNextRuntimeWake(evaluatedAt: boundary.reading)
    }

    private func requestBreakPresentationForActiveRest() {
        guard
            let activeIntent = sessionState.activeIntent,
            activeIntent.kind == .timedRest
        else {
            return
        }
        detachedBreakPresentation = nil
        breakPresentationIntentID = activeIntent.id
    }

    private func synchronizeBreakPresentationRequest() {
        if
            let detachedBreakPresentation,
            detachedBreakPresentation.id == breakPresentationIntentID,
            detachedBreakPresentation.endsAt
                > projectionReading(for: readClock()).wallTime
        {
            return
        }
        detachedBreakPresentation = nil
        guard
            let activeIntent = sessionState.activeIntent,
            activeIntent.kind == .timedRest,
            activeIntent.id == breakPresentationIntentID
        else {
            breakPresentationIntentID = nil
            return
        }
    }

    private func restExtensionProjection(
        for intent: Intent,
        routineOccurrence: RoutineRestOccurrence?,
        at reading: ClockReading
    ) -> (total: TimeInterval, optionsMinutes: [Int]) {
        let total = max(
            intent.totalExtendedDuration,
            routineOccurrence?.totalExtendedDuration ?? 0
        )
        let hardEnd = restExtensionHardEnd()
        let optionsMinutes = [1, 5, 10].filter { minutes in
            let duration = TimeInterval(minutes * 60)
            let proposedEnd = intent.plannedEnd.addingTimeInterval(
                duration
            )
            let fitsHardBoundary = hardEnd.map {
                proposedEnd <= $0
            } ?? true
            return total + duration <= 15 * 60
                && fitsHardBoundary
        }
        return (
            total: total,
            optionsMinutes: optionsMinutes
        )
    }

    private func restExtensionHardEnd() -> Date? {
        guard
            let intent = sessionState.activeIntent,
            intent.kind == .timedRest
        else {
            return nil
        }
        var boundaries: [Date] = []
        if
            let workdayInstanceID = intent.workdayInstanceID,
            let instance = sessionState.workdayInstances.first(
                where: { $0.id == workdayInstanceID }
            )
        {
            boundaries.append(instance.endAt)
        }

        return boundaries.min()
    }

    private func phaseProgress(
        for intent: Intent?,
        at reading: ClockReading
    ) -> Double? {
        guard
            let intent,
            let remaining = intent.authoritativeRemainingDuration(
                at: reading
            )
        else {
            return nil
        }
        let duration = intent.clockAnchor.plannedDuration
        guard duration > 0 else {
            return nil
        }
        return (duration - remaining) / duration
    }

    private func reconcileDeadlineIfNeeded(
        at reading: ClockReading,
        presence: IntentDeadlinePresence? = nil
    ) async -> Bool {
        guard
            let intent = sessionState.activeIntent,
            intent.authoritativeRemainingDuration(at: reading) == 0
        else {
            return true
        }
        return await apply(
            .reconcileDeadline(
                presence: presence
                    ?? effectivePresence(
                        at: reading,
                        deadlineOverride: nil,
                        observationOverride: nil
                    ).deadline
            ),
            at: reading
        )
    }

    private var routineIsEnabled: Bool {
        guard !scheduledExecutionOwnsReminders, onboardingProgress.isCompleted else { return false }
        // The routine keeps running while it holds a window, so it can close it.
        if sessionState.currentWorkdayInstanceID != nil { return true }
        return workdayLiesAhead
    }

    /// Whether a Workday window is open now or lies ahead: today's
    /// materialized window while it lasts, saved date overrides, then the
    /// recurring rules.
    public var workdayIsEnabled: Bool {
        let now = readClock().wallTime
        if
            let currentID = sessionState.currentWorkdayInstanceID,
            let instance = sessionState.workdayInstances.first(
                where: { $0.id == currentID }
            ),
            instance.startAt <= now,
            now < instance.endAt
        {
            return true
        }
        if configuration.workdayCalendar != nil {
            return workWindow(at: now, in: configuration) != nil
                || nextWorkWindow(from: now, in: configuration) != nil
        }
        return workdayRules.contains(where: \.enabled)
    }

    private var workdayLiesAhead: Bool {
        if configuration.workdayCalendar != nil {
            // Latest recurring rows describe future defaults. Today's frozen
            // baseline and saved date overrides still own their boundaries.
            return nextWorkdayBoundary(after: readClock().wallTime) != nil
        }
        return workdayRules.contains(where: \.enabled)
    }

    private var workdayRules: [WorkdayRule] {
        configuration.workdayRules
    }

    private var routineCadence: RoutineCadence {
        configuration.routineCadence
    }

    private var scheduleRules: [ScheduleRule] {
        configuration.scheduleRules
    }

    private var scheduleIsEnabled: Bool {
        !scheduledExecutionOwnsReminders
            && onboardingProgress.isCompleted
            && scheduleRules.contains(where: \.enabled)
    }

    private static func validScheduleRules(
        from candidates: [ScheduleRule],
        within workdayRules: [WorkdayRule]
    ) -> [ScheduleRule] {
        candidates.reduce(into: []) { accepted, candidate in
            let proposed = accepted + [candidate]
            guard
                (try? ScheduleValidator.validate(
                    proposed,
                    within: workdayRules
                )) != nil
            else {
                return
            }
            accepted.append(candidate)
        }
    }

    private var automationIsStoppedForToday: Bool {
        if case .stoppedForLogicalWorkday = sessionState.automation {
            return true
        }
        return false
    }

    private func effectiveWorkWindow(
        at date: Date
    ) -> WorkWindowMatch? {
        effectiveWorkWindow(at: date, in: configuration)
    }

    /// Today's materialized window first, as the routine reads it, then
    /// the window `configuration` gives.
    private func effectiveWorkWindow(
        at date: Date,
        in configuration: GentleLoopConfiguration
    ) -> WorkWindowMatch? {
        if
            let currentID = sessionState.currentWorkdayInstanceID,
            let currentInstance = sessionState.workdayInstances.first(
                where: { $0.id == currentID }
            ),
            date >= currentInstance.startAt,
            date < currentInstance.endAt
        {
            return WorkWindowMatch(instance: currentInstance)
        }
        return workWindow(at: date, in: configuration)
    }

    private func workWindow(
        at date: Date,
        in configuration: GentleLoopConfiguration
    ) -> WorkWindowMatch? {
        if let authority = configuration.workdayCalendar,
           let zone = TimeZone(identifier: authority.anchorTimeZoneIdentifier) {
            let window = try? configuration.workWindow(on: WorkdayCalendar.date(at: date, in: zone), fallbackTimeZone: zone)
            return window?.contains(date) == true ? window : nil
        }
        return WorkWindowResolver.match(
            at: date,
            rules: configuration.workdayRules,
            timeZone: timeZone
        )
    }

    /// The first window that starts at or after `date`, from the days the
    /// runtime reads ahead (`workdayCalendarLookaheadDays`) and saved date
    /// overrides. A window that starts exactly when a stopped one ends
    /// counts.
    private func nextWorkWindow(
        from date: Date,
        in configuration: GentleLoopConfiguration
    ) -> WorkWindowMatch? {
        guard let authority = configuration.workdayCalendar,
              let zone = TimeZone(identifier: authority.anchorTimeZoneIdentifier) else {
            let rules = configuration.workdayRules
            if
                let window = WorkWindowResolver.match(
                    at: date,
                    rules: rules,
                    timeZone: timeZone
                ),
                window.startAt == date
            {
                return window
            }
            var cursor = date
            while let boundary = WorkWindowResolver.nextBoundary(
                after: cursor,
                rules: rules,
                timeZone: timeZone
            ) {
                if
                    let window = WorkWindowResolver.match(
                        at: boundary,
                        rules: rules,
                        timeZone: timeZone
                    ),
                    window.startAt == boundary
                {
                    return window
                }
                cursor = boundary
            }
            return nil
        }
        // Saved date overrides count however far ahead they lie, as in
        // `nextWorkdayBoundary`.
        var days = authority.dateSnapshots.map(\.date)
        var day = WorkdayCalendar.date(at: date, in: zone)
        for _ in 0...Self.workdayCalendarLookaheadDays {
            days.append(day)
            guard let next = try? WorkdayCalendar.day(after: day) else { break }
            day = next
        }
        return days
            .compactMap { try? configuration.workWindow(on: $0, fallbackTimeZone: zone) }
            .filter { $0.startAt >= date }
            .min { $0.startAt < $1.startAt }
    }

    private func routineContext(
        at reading: ClockReading
    ) -> RoutineReconciliationContext {
        let effective = effectivePresence(
            at: reading,
            deadlineOverride: nil,
            observationOverride: nil
        )
        return makeRoutineContext(
            workWindow: effectiveWorkWindow(at: reading.wallTime),
            presence: effective.deadline,
            protection: protectionEvaluation(
                at: reading.wallTime
            ).confidence
        )
    }

    private func makeRoutineContext(
        workWindow: WorkWindowMatch?,
        presence: IntentDeadlinePresence,
        protection: RoutineProtectionConfidence
    ) -> RoutineReconciliationContext {
        RoutineReconciliationContext(
            workWindow: workWindow,
            cadence: routineCadence,
            presence: presence,
            protection: protection,
            ids: RoutineCommandIDs(
                workdayInstanceID: makeID(),
                logicalWorkdayID: makeID(),
                nextIntentID: makeID(),
                nextOccurrenceID: makeID()
            )
        )
    }

    private func reconcileRoutineIfEnabled(
        at reading: ClockReading,
        presence presenceOverride: IntentDeadlinePresence? = nil
    ) async -> Bool {
        guard routineIsEnabled else {
            return true
        }
        let workWindow = effectiveWorkWindow(at: reading.wallTime)
        let presence = presenceOverride
            ?? effectivePresence(
                at: reading,
                deadlineOverride: nil,
                observationOverride: nil
            ).deadline
        let protection = protectionEvaluation(
            at: reading.wallTime
        ).confidence
        guard routineNeedsReconciliation(
            at: reading,
            workWindow: workWindow,
            presence: presence,
            protection: protection
        ) else {
            return true
        }
        let context = makeRoutineContext(
            workWindow: workWindow,
            presence: presence,
            protection: protection
        )
        return await apply(
            .reconcileRoutine(context),
            at: reading
        )
    }

    private func reconcileScheduleIfEnabled(
        at reading: ClockReading,
        presence presenceOverride: IntentDeadlinePresence? = nil
    ) async -> Bool {
        if scheduledExecutionOwnsReminders, sessionState.pendingScheduleOccurrence != nil {
            // An earlier build queued it. The planner app's executor owns
            // reminders now, so it closes as superseded and never starts,
            // whatever presence or protection says.
            return await apply(.retirePendingScheduleOccurrence, at: reading)
        }
        guard
            scheduleIsEnabled
                || sessionState.activeIntent?.source == .schedule
                || sessionState.pendingScheduleOccurrence != nil
                || sessionState.activeScheduleOccurrence != nil
        else {
            return true
        }
        let occurrences: [ScheduleOccurrence]
        do {
            let cutoff = try m3Repository?.historyClearCutoff()
            occurrences = ScheduleRecurrenceResolver.relevantOccurrences(
                at: reading.wallTime, rules: scheduleRules, timeZone: timeZone
            ).filter { occurrence in
                guard let cutoff else { return true }
                // Resolver lookback uses max(end, grace), while an unstarted
                // occurrence expires at min(end, grace). Do not reconstruct a
                // completion already covered by the durable clear watermark.
                // Actual live work still follows its normal reconciliation.
                return min(occurrence.scheduledEndAt, occurrence.graceEndsAt) > cutoff
                    || sessionState.activeScheduleOccurrence?.id == occurrence.id
                    || sessionState.pendingScheduleOccurrence?.occurrence.id == occurrence.id
            }
        } catch {
            return false
        }
        return await apply(
            .reconcileSchedule(
                ScheduleReconciliationContext(
                    occurrences: occurrences,
                    presence:
                        presenceOverride
                            ?? effectivePresence(
                                at: reading,
                                deadlineOverride: nil,
                                observationOverride: nil
                            ).deadline,
                    protection: protectionEvaluation(
                        at: reading.wallTime
                    ).confidence,
                    nextIntentID: makeID()
                )
            ),
            at: reading
        )
    }

    private func protectionEvaluation(
        at date: Date
    ) -> InterruptionProtectionEvaluation {
        if let protectionConfidenceOverride {
            let confidence = protectionConfidenceOverride()
            return InterruptionProtectionEvaluation(
                confidence: confidence,
                reason: {
                    switch confidence {
                    case .blocked:
                        .conditionalSignalBlocked
                    case .clear:
                        nil
                    case .unknown:
                        .conditionalSignalsUnavailable
                    }
                }()
            )
        }
        return InterruptionProtectionEvaluator.evaluate(
            configuration: configuration.interruptionProtection,
            inputs: readProtectionInputs(),
            at: date
        )
    }

    private func effectivePresence(
        at reading: ClockReading,
        deadlineOverride: IntentDeadlinePresence?,
        observationOverride: ObservationPresence?
    ) -> EffectivePresence {
        let baseDeadline = deadlineOverride ?? deadlinePresence()
        let baseObservation =
            observationOverride ?? observationPresence()
        let rawIdleDuration = readSystemIdleDuration()
        let idleDuration = rawIdleDuration.flatMap {
            $0.isFinite && $0 >= 0 ? $0 : nil
        }
        let threshold =
            configuration.interruptionProtection.idleThreshold

        let deadline: IntentDeadlinePresence
        if baseDeadline == .away {
            deadline = .away
        } else if let idleDuration {
            deadline = idleDuration >= threshold ? .away : .active
        } else {
            deadline = .away
        }

        let observation: ObservationPresence
        let idleBackfillStart: Date?
        switch baseObservation {
        case .away:
            observation = .away
            idleBackfillStart = nil
        case .unknown:
            observation = .unknown
            idleBackfillStart = nil
        case .active:
            if let idleDuration {
                if idleDuration >= threshold {
                    observation = .away
                    idleBackfillStart = reading.wallTime
                        .addingTimeInterval(-idleDuration)
                } else {
                    observation = .active
                    idleBackfillStart = nil
                }
            } else {
                observation = .unknown
                idleBackfillStart = nil
            }
        }
        return EffectivePresence(
            deadline: deadline,
            observation: observation,
            idleBackfillStart: idleBackfillStart
        )
    }

    private func routineNeedsReconciliation(
        at reading: ClockReading,
        workWindow: WorkWindowMatch?,
        presence: IntentDeadlinePresence,
        protection: RoutineProtectionConfidence
    ) -> Bool {
        let currentInstance = sessionState.currentWorkdayInstanceID.flatMap {
            currentID in
            sessionState.workdayInstances.first {
                $0.id == currentID
            }
        }
        switch (currentInstance, workWindow) {
        case let (.some(instance), .some(match)):
            if !instance.matches(match) {
                return true
            }
        case (.some, .none), (.none, .some):
            return true
        case (.none, .none):
            break
        }

        if
            case let .paused(until: .date(date)) =
                sessionState.automation,
            date <= reading.wallTime
        {
            return true
        }
        if let activeIntent = sessionState.activeIntent {
            if
                activeIntent.source == .routine,
                activeIntent.workdayInstanceID != currentInstance?.id
            {
                return true
            }
            return activeIntent.authoritativeRemainingDuration(
                at: reading
            ) == 0
        }
        if let pending = sessionState.pendingRoutineRest {
            guard
                let currentInstance,
                let workWindow,
                currentInstance.matches(workWindow),
                pending.workdayInstanceID == currentInstance.id
            else {
                return true
            }
            let expiry = min(
                pending.scheduledStartAt.addingTimeInterval(5 * 60),
                pending.latestStartAt
            )
            if
                presence != .active,
                reading.wallTime >= expiry
            {
                return true
            }
            guard
                reading.wallTime >= pending.scheduledStartAt,
                presence == .active
            else {
                return false
            }
            switch protection {
            case .clear, .blocked:
                return true
            case .unknown:
                return reading.wallTime >= expiry
            }
        }
        guard
            case .running = sessionState.automation,
            presence == .active,
            workWindow != nil
        else {
            return false
        }
        return true
    }

    private func context(for source: IntentSource?) -> StatusContext {
        switch source {
        case .manual:
            .manual
        case .routine:
            .routine
        case .schedule:
            .schedule
        case .none:
            .none
        }
    }

    private func nextTransition(
        for intent: Intent?,
        at reading: ClockReading
    ) -> StatusTransition? {
        guard
            let intent,
            let remaining = intent.authoritativeRemainingDuration(
                at: reading
            )
        else {
            return nil
        }
        let projectedEnd = reading.wallTime.addingTimeInterval(remaining)
        switch intent.kind {
        case .focus:
            return StatusTransition(
                at: projectedEnd,
                destination: .rest,
                plannedDurationSeconds: 10 * 60
            )
        case .timedRest:
            return StatusTransition(
                at: projectedEnd,
                destination: .focus,
                plannedDurationSeconds: 50 * 60
            )
        }
    }

    private func advanceRuntimeState(
        to reading: ClockReading,
        deadlinePresenceOverride:
            IntentDeadlinePresence? = nil,
        observationPresenceOverride:
            ObservationPresence? = nil
    ) async -> Bool {
        let priorActiveIntentID = sessionState.activeIntent?.id
        let effective = effectivePresence(
            at: reading,
            deadlineOverride: deadlinePresenceOverride,
            observationOverride: observationPresenceOverride
        )
        if
            let detachedBreakPresentation,
            reading.wallTime >= detachedBreakPresentation.endsAt
        {
            self.detachedBreakPresentation = nil
            if breakPresentationIntentID == detachedBreakPresentation.id {
                breakPresentationIntentID = nil
            }
            breakPresentationIsVisible = false
        }
        guard onboardingProgress.isCompleted else {
            await quarantineRuntimeForIncompleteOnboarding(
                at: reading
            )
            return true
        }
        let lastTrusted = lastTrustedClockReading
        if hasClockDiscontinuity(
            from: lastTrusted,
            to: reading
        ) {
            if
                sessionState.activeIntent != nil
                    || sessionState.pendingRoutineRest != nil
                    || sessionState.pendingScheduleOccurrence != nil
            {
                guard await apply(
                    .reconcileClockDiscontinuity(
                        lastTrustedObservation: lastTrusted
                    ),
                    at: reading
                ) else {
                    return false
                }
            }
            lastTrustedClockReading = reading
            _ = await recordCurrentPresence(
                at: reading,
                presence: effective.observation
            )
            return true
        }

        if
            routineIsEnabled,
            sessionState.activeIntent?.source == .routine
        {
            guard await reconcileRoutineIfEnabled(
                at: reading,
                presence: effective.deadline
            ) else {
                return false
            }
        } else {
            guard await reconcileDeadlineIfNeeded(
                at: reading,
                presence: effective.deadline
            ) else {
                return false
            }
        }
        guard await reconcileScheduleIfEnabled(
            at: reading,
            presence: effective.deadline
        ) else {
            return false
        }
        if routineIsEnabled {
            guard await reconcileRoutineIfEnabled(
                at: reading,
                presence: effective.deadline
            ) else {
                return false
            }
        }
        lastTrustedClockReading = reading
        _ = await recordCurrentPresence(
            at: reading,
            presence: effective.observation,
            idleBackfillStart: effective.idleBackfillStart
        )
        requestAutomaticBreakPresentationIfNeeded(
            priorActiveIntentID: priorActiveIntentID
        )
        return true
    }

    private func requestAutomaticBreakPresentationIfNeeded(
        priorActiveIntentID: UUID?
    ) {
        guard
            configuration.breakExperience.enforcementStyle == .immersive,
            let intent = sessionState.activeIntent,
            intent.id != priorActiveIntentID,
            intent.kind == .timedRest,
            intent.source == .routine || intent.source == .schedule
        else {
            return
        }
        requestBreakPresentationForActiveRest()
    }

    private func configuration(
        applying progress: OnboardingProgress,
        to base: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration {
        var draft = GentleLoopConfigurationDraft(base)
        for choice in progress.workdays {
            guard
                let index = draft.workdays.firstIndex(where: {
                    $0.weekday == choice.weekday
                })
            else {
                throw OnboardingProgressValidationError.invalidWorkdays
            }
            draft.workdays[index].enabled = choice.enabled
            draft.workdays[index].startMinute = choice.startMinute
            draft.workdays[index].endMinute = choice.endMinute
        }
        draft.cadence.focusMinutes = Int(
            progress.cadence.focusDuration / 60
        )
        draft.cadence.shortRestMinutes = Int(
            progress.cadence.shortRestDuration / 60
        )
        draft.cadence.longRestMinutes = Int(
            progress.cadence.longRestDuration / 60
        )
        draft.cadence.longRestAfterFocusCount =
            progress.cadence.longRestAfterFocusCount
        draft.cadence.headsUpSeconds = Int(
            progress.cadence.headsUpDuration
        )
        draft.breakExperience = progress.breakExperience
        return try draft.configuration()
    }

    private func recordCurrentPresence(
        at reading: ClockReading,
        presence presenceOverride: ObservationPresence? = nil,
        idleBackfillStart: Date? = nil
    ) async -> Bool {
        guard
            detachedBreakPresentation == nil,
            onboardingProgress.isCompleted
        else {
            return true
        }
        guard
            let workdayID = sessionState.currentWorkdayInstanceID,
            let instance = sessionState.workdayInstances.first(
                where: { $0.id == workdayID }
            ),
            reading.wallTime >= instance.startAt,
            reading.wallTime <= instance.endAt
        else {
            return true
        }
        let observation = presenceOverride ?? observationPresence()
        let bucket: PresenceBucket
        switch observation {
        case .active:
            bucket = breakPresentationIsVisible
                ? .breakScreenVisible
                : .activeUse
        case .away:
            bucket = .away
        case .unknown:
            bucket = .unknown
        }

        if let sessionPersistence {
            do {
                if
                    bucket == .away,
                    let idleBackfillStart
                {
                    sessionState =
                        try await sessionPersistence.backfillPresence(
                            bucket,
                            workdayInstanceID: workdayID,
                            from: max(
                                instance.startAt,
                                idleBackfillStart
                            ),
                            through: reading,
                            id: makeID()
                        )
                } else {
                    sessionState =
                        try await sessionPersistence.recordPresence(
                            bucket,
                            workdayInstanceID: workdayID,
                            at: reading,
                            id: makeID()
                        )
                }
                return true
            } catch {
                let description = String(describing: error)
                Self.persistenceLogger.error(
                    "Presence commit failed: \(description, privacy: .public)"
                )
                return false
            }
        }
        do {
            if
                bucket == .away,
                let idleBackfillStart
            {
                try PresenceHistoryRecorder.backfill(
                    bucket,
                    for: workdayID,
                    from: max(instance.startAt, idleBackfillStart),
                    through: reading.wallTime,
                    id: makeID(),
                    in: &sessionState
                )
            } else {
                try PresenceHistoryRecorder.record(
                    bucket,
                    for: workdayID,
                    at: reading.wallTime,
                    id: makeID(),
                    in: &sessionState
                )
            }
            return true
        } catch {
            let description = String(describing: error)
            Self.logger.error(
                "Presence boundary rejected: \(description, privacy: .public)"
            )
            return false
        }
    }

    private func hasClockDiscontinuity(
        from previous: ClockReading,
        to current: ClockReading
    ) -> Bool {
        guard
            previous.wallTime.timeIntervalSinceReferenceDate.isFinite,
            current.wallTime.timeIntervalSinceReferenceDate.isFinite,
            previous.continuousTime.seconds.isFinite,
            current.continuousTime.seconds.isFinite,
            previous.continuousTime.scopeID
                == current.continuousTime.scopeID,
            current.continuousTime.seconds
                >= previous.continuousTime.seconds
        else {
            return true
        }

        let wallDelta = current.wallTime.timeIntervalSince(
            previous.wallTime
        )
        let continuousDelta = current.continuousTime.seconds
            - previous.continuousTime.seconds
        return abs(wallDelta - continuousDelta)
            > wallClockDivergenceTolerance
    }

    private func projectionReading(
        for current: ClockReading
    ) -> ClockReading {
        let trusted = lastTrustedClockReading
        guard
            current.continuousTime.scopeID
                == trusted.continuousTime.scopeID,
            current.continuousTime.seconds
                >= trusted.continuousTime.seconds
        else {
            return trusted
        }

        let continuousDelta = current.continuousTime.seconds
            - trusted.continuousTime.seconds
        let projectedWallTime = trusted.wallTime.addingTimeInterval(
            continuousDelta
        )
        guard
            abs(
                current.wallTime.timeIntervalSince(projectedWallTime)
            ) > wallClockDivergenceTolerance
        else {
            return current
        }
        return ClockReading(
            wallTime: projectedWallTime,
            continuousTime: current.continuousTime
        )
    }

    private func timelineSeed(for date: Date) -> TodayTimeline {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        if
            let currentID = sessionState.currentWorkdayInstanceID,
            let instance = sessionState.workdayInstances.first(
                where: { $0.id == currentID }
            ),
            date >= instance.startAt,
            date <= instance.endAt,
            let seed = try? TodayTimelineSeedFactory.empty(
                axisStart: instance.startAt,
                axisEnd: instance.endAt,
                at: date
            )
        {
            return seed
        }
        let seedIsToday = timeZone.identifier == timelineSeedTimeZoneIdentifier
            && calendar.isDate(date, inSameDayAs: timelineSeed.axisStart)
        if seedIsToday, !TodayTimelineSeedFactory.isEmpty(timelineSeed) {
            return timelineSeed
        }
        // Before the day's first session there is no workday instance yet,
        // so the axis comes from the saved Workday rather than 9 to 5.
        let workdayZone = configuration.workdayCalendar.flatMap {
            TimeZone(identifier: $0.anchorTimeZoneIdentifier)
        } ?? timeZone
        if
            let window = try? configuration.workWindow(
                on: WorkdayCalendar.date(at: date, in: workdayZone),
                fallbackTimeZone: workdayZone
            ),
            let seed = try? TodayTimelineSeedFactory.empty(
                axisStart: window.startAt,
                axisEnd: window.endAt,
                at: date
            )
        {
            return seed
        }
        if seedIsToday {
            return timelineSeed
        }
        return (try? TodayTimelineSeedFactory.empty(
            at: date,
            timeZone: timeZone
        )) ?? timelineSeed
    }

    /// Days after today that the runtime's wakes and Ready read from the
    /// workday calendar. Two weeks and a day: a weekday whose start a clock
    /// change skips still has its next valid start inside the scan.
    private static let workdayCalendarLookaheadDays = 15

    private func nextWorkdayBoundary(after date: Date) -> Date? {
        guard let authority = configuration.workdayCalendar,
              let zone = TimeZone(identifier: authority.anchorTimeZoneIdentifier) else {
            return WorkWindowResolver.nextBoundary(after: date, rules: workdayRules, timeZone: timeZone)
        }
        var day = WorkdayCalendar.date(at: date, in: zone)
        var boundaries = authority.dateSnapshots.filter { $0.workday.isEnabled }.flatMap { [$0.startsAt, $0.endsAt] }
        for _ in 0...Self.workdayCalendarLookaheadDays {
            if let window = try? configuration.workWindow(on: day, fallbackTimeZone: zone) {
                boundaries += [window.startAt, window.endAt]
            }
            guard let next = try? WorkdayCalendar.day(after: day) else { break }
            day = next
        }
        return boundaries.filter { $0 > date }.min()
    }

    /// Schedule, plan commands and reminders must select the same civil day
    /// when the device travels away from the persisted plan anchor. A mixed
    /// historical store presents in its display zone without write authority.
    public var selectedPlanTimeZone: TimeZone {
        planTimeZoneResolution?.displayTimeZone
            ?? (try? futureWorkdayService?.planTimeZones().displayTimeZone) ?? timeZone
    }

    /// Lets reminders prove a day's persisted instants match their zone.
    public var selectedPlanOccurrenceTiming: ((SelectedDayPlan, TimeZone) throws -> Bool)? {
        guard m3Repository != nil else { return nil }
        return { [weak self] plan, zone in
            guard let repository = self?.m3Repository else { return false }
            return try M3SelectedDayPlanOccurrenceTiming(repository: repository).matches(plan, in: zone)
        }
    }

    public var futureWorkdayService: FutureWorkdayService? {
        guard let m3Repository else { return nil }
        let clock = readClock
        return FutureWorkdayService(repository: m3Repository, clock: { clock().wallTime }, timeZone: timeZone)
    }

    /// - Parameter evaluated: the reading the caller just advanced the
    ///   runtime to. Candidates are measured from it, not from a later read,
    ///   so an instant between the two reads stays due and is handled by a
    ///   prompt catch-up wake instead of being skipped.
    private func scheduleNextRuntimeWake(evaluatedAt evaluated: ClockReading? = nil) {
        runtimeWakeGeneration &+= 1
        runtimeWake?.cancel()
        runtimeWake = nil
        guard !historyRecoveryPending, runtimeStarted, let runtimeScheduler else {
            return
        }

        let current = readClock()
        let reading = projectionReading(for: evaluated ?? current)
        // Continuous time already spent since that reading comes off the
        // delay below.
        let elapsed: TimeInterval =
            reading.continuousTime.scopeID == current.continuousTime.scopeID
            ? max(0, current.continuousTime.seconds - reading.continuousTime.seconds)
            : 0
        var candidateDelays: [TimeInterval] = []
        if configurationReconciliationPending {
            candidateDelays.append(1)
        }
        if
            let currentID = sessionState.currentWorkdayInstanceID,
            let currentInstance = sessionState.workdayInstances.first(
                where: { $0.id == currentID }
            ),
            reading.wallTime < currentInstance.endAt
        {
            candidateDelays.append(60)
            if
                let idleDuration = readSystemIdleDuration(),
                idleDuration.isFinite,
                idleDuration >= 0
            {
                let threshold =
                    configuration.interruptionProtection.idleThreshold
                candidateDelays.append(
                    idleDuration < threshold
                        ? threshold - idleDuration + 0.05
                        : 2
                )
            }
        }
        if let activeIntent = sessionState.activeIntent {
            let remaining = activeIntent.authoritativeRemainingDuration(
                at: reading
            )
            candidateDelays.append(min(remaining ?? 60, 60))
        }
        if let detachedBreakPresentation {
            candidateDelays.append(
                detachedBreakPresentation.endsAt.timeIntervalSince(
                    reading.wallTime
                )
            )
        }
        if let pending = sessionState.pendingRoutineRest {
            candidateDelays.append(
                pending.scheduledStartAt.timeIntervalSince(
                    reading.wallTime
                )
            )
            candidateDelays.append(
                min(
                    pending.scheduledStartAt.addingTimeInterval(
                        5 * 60
                    ),
                    pending.latestStartAt
                ).timeIntervalSince(reading.wallTime) + 0.05
            )
            candidateDelays.append(30)
        }
        if let pending = sessionState.pendingScheduleOccurrence {
            candidateDelays.append(
                pending.eligibleAt.timeIntervalSince(reading.wallTime)
            )
            candidateDelays.append(
                min(
                    pending.occurrence.graceEndsAt,
                    pending.occurrence.scheduledEndAt
                ).timeIntervalSince(reading.wallTime)
            )
            candidateDelays.append(30)
        }
        if
            scheduleIsEnabled,
            let boundary = ScheduleRecurrenceResolver.nextBoundary(
                after: reading.wallTime,
                rules: scheduleRules,
                timeZone: timeZone
            )
        {
            candidateDelays.append(
                boundary.timeIntervalSince(reading.wallTime)
            )
        }
        if routineIsEnabled {
            if
                let currentID = sessionState.currentWorkdayInstanceID,
                let currentInstance = sessionState.workdayInstances.first(
                    where: { $0.id == currentID }
                ),
                currentInstance.endAt > reading.wallTime
            {
                candidateDelays.append(
                    currentInstance.endAt.timeIntervalSince(
                        reading.wallTime
                    )
                )
            }
            if let boundary = nextWorkdayBoundary(after: reading.wallTime) {
                candidateDelays.append(boundary.timeIntervalSince(reading.wallTime))
            }
            if
                case let .paused(until: .date(date)) =
                    sessionState.automation
            {
                candidateDelays.append(
                    date.timeIntervalSince(reading.wallTime)
                )
            }
        }
        let eligibleDelays = candidateDelays.filter {
            $0.isFinite && $0 > 0
        }
        guard let nextDelay = eligibleDelays.min() else {
            return
        }
        let delay = max(0.05, nextDelay - elapsed)
        let generation = runtimeWakeGeneration
        let intentID = sessionState.activeIntent?.id
        let pendingRestID = sessionState.pendingRoutineRest?.id
        let pendingScheduleID =
            sessionState.pendingScheduleOccurrence?.occurrence.id
        runtimeWake = runtimeScheduler.schedule(after: delay) {
            [weak self] in
            guard
                let self,
                self.runtimeWakeGeneration == generation,
                self.sessionState.activeIntent?.id == intentID,
                self.sessionState.pendingRoutineRest?.id == pendingRestID,
                self.sessionState.pendingScheduleOccurrence?.occurrence.id
                    == pendingScheduleID
            else {
                return
            }
            self.runtimeWake = nil
            await self.synchronizeRuntime()
        }
    }

    private func checkpoint(at reading: ClockReading) async {
        guard let sessionPersistence else {
            return
        }
        do {
            try await sessionPersistence.checkpoint(
                at: reading,
                timeZoneIdentifier: timeZone.identifier
            )
        } catch {
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Session checkpoint failed: \(description, privacy: .public)"
            )
        }
    }

    private func refreshScheduleNotifications(
        at date: Date,
        force: Bool = false
    ) async {
        if
            !onboardingProgress.isCompleted || scheduledExecutionOwnsReminders,
            let scheduleNotificationScheduler
        {
            if force {
                do {
                    try await scheduleNotificationScheduler.replacePending(
                        with: [],
                        now: date
                    )
                } catch {
                    let description = String(describing: error)
                    Self.logger.error(
                        "Schedule notification backup unavailable: \(description, privacy: .public)"
                    )
                }
            }
            return
        }
        guard
            force || scheduleIsEnabled,
            let scheduleNotificationScheduler
        else {
            return
        }
        let horizon = date.addingTimeInterval(8 * 24 * 60 * 60)
        let requests: [ScheduleNotificationRequest]
        if case .running = sessionState.automation {
            var materializedSlots = Set(
                sessionState.completedScheduleOccurrences.map {
                    $0.occurrence.id.logicalSlot
                }
            )
            if
                let pending =
                    sessionState.pendingScheduleOccurrence?.occurrence
            {
                materializedSlots.insert(pending.id.logicalSlot)
            }
            if let active = sessionState.activeScheduleOccurrence {
                materializedSlots.insert(active.id.logicalSlot)
            }
            requests = ScheduleNotificationPlanner.requests(
                after: date,
                through: horizon,
                rules: scheduleRules,
                timeZone: timeZone,
                excludingLogicalSlots: materializedSlots
            )
        } else {
            requests = []
        }
        do {
            try await scheduleNotificationScheduler.replacePending(
                with: requests,
                now: date
            )
        } catch {
            let description = String(describing: error)
            Self.logger.error(
                "Schedule notification backup unavailable: \(description, privacy: .public)"
            )
        }
    }

    private func cancelScheduleNotificationsForReset(
        at date: Date
    ) async throws {
        try await scheduleNotificationScheduler?.replacePending(
            with: [],
            now: date
        )
    }

    private func quarantineRuntimeForIncompleteOnboarding(
        at reading: ClockReading
    ) async {
        let hasProductionState =
            sessionState.activeIntent != nil
                || sessionState.pendingRoutineRest != nil
                || sessionState.pendingScheduleOccurrence != nil
        let automationWasRunning: Bool
        if case .running = sessionState.automation {
            automationWasRunning = true
        } else {
            automationWasRunning = false
        }
        guard hasProductionState || automationWasRunning else {
            return
        }
        if automationWasRunning {
            await requestAutomationResumeAfterOnboarding()
        }
        _ = await apply(
            .quarantineForOnboarding,
            at: reading
        )
        breakPresentationIntentID = nil
        breakPresentationIsVisible = false
    }

    private func requestAutomationResumeAfterOnboarding() async {
        guard
            !onboardingProgress.isCompleted,
            !onboardingProgress.shouldResumeAutomationOnCompletion
        else {
            return
        }
        var progress = onboardingProgress
        progress.requestAutomationResumeOnCompletion()
        do {
            try await onboardingPersistence?.save(progress)
        } catch {
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Onboarding runtime disposition could not persist: \(description, privacy: .public)"
            )
        }
        onboardingProgress = progress
    }

    private func markOrderlyShutdown(
        at reading: ClockReading
    ) async -> Bool {
        guard let sessionPersistence else {
            return true
        }
        do {
            try await sessionPersistence.markOrderlyShutdown(
                at: reading,
                timeZoneIdentifier: timeZone.identifier,
                transitionID: makeID()
            )
            return true
        } catch {
            let description = String(describing: error)
            Self.persistenceLogger.error(
                "Orderly shutdown commit failed: \(description, privacy: .public)"
            )
            return false
        }
    }

    public func beginOrderlySubmissionDrain() {
        submissionDrainRequested = true
        stopRuntime()
    }

    public func requestOrderlyTermination() {
        terminationRequested = true
        stopRuntime()
    }

    /// Captured at the request's entry, before any wait. A maintenance attempt
    /// retires queued submissions even when it later resumes unchanged actors.
    private var historySubmission: UUID? { historyRecoveryPending ? nil : historyAdmissionID }

    private func isCurrentHistorySubmission(_ entry: UUID?) -> Bool {
        entry == historyAdmissionID && !historyRecoveryPending
    }

    private func acquireOperation() async {
        if !operationIsActive {
            operationIsActive = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
            #if DEBUG
            operationQueuedForTesting?()
            #endif
        }
    }

    private func releaseOperation() {
        guard !operationWaiters.isEmpty else {
            operationIsActive = false
            return
        }
        operationWaiters.removeFirst().resume()
    }
}

extension GentleLoopAppStore {
    func makeHistorySettingsModel() -> HistorySettingsModel {
        if permitsLegacyHistoryManagement {
            return HistorySettingsModel(legacyHistoryManagement: true,
                unavailableReason: "Clearing history across backups needs a verified upgrade path for this data folder. Existing live-history controls remain available in Insights.")
        }
        do {
            // Settings construction checks only the root's small birth record.
            // The current Workday context and full history are sampled by the
            // async preview, so the same model works after Workday setup.
            guard let admission = m3Repository?.rootAdmission,
                  try admission.historyCatalogIdentity() != nil else {
                throw M3HistoryRetentionError.ownershipUnavailable
            }
        } catch {
            return HistorySettingsModel(unavailableReason: HistorySettingsModel.unavailableReason(for: error))
        }
        return HistorySettingsModel(prepare: { [weak self] in
            guard let self else { throw M3HistoryRetentionError.ownershipUnavailable }
            return try await self.previewProductionHistory()
        }, commit: { [weak self] preview in
            guard let self else { throw M3HistoryRetentionError.ownershipUnavailable }
            return try await self.confirmProductionHistory(preview)
        }, retry: { [weak self] in
            guard let self else { throw M3HistoryRetentionError.ownershipUnavailable }
            return try await self.retryProductionHistory()
        }, retryScheduledBreaks: { [weak self] in
            guard let self else { throw M3HistoryRetentionError.ownershipUnavailable }
            try await self.retryScheduledBreaksHistory()
        }, scheduledBreaksPending: scheduledBreaksRetirementPending)
    }

    private func productionHistoryService() throws -> M3HistoryRetention {
        guard let repository = m3Repository, let admission = repository.rootAdmission else {
            throw M3HistoryRetentionError.ownershipUnavailable
        }
        if let service = historyService, service.repository === repository { return service }
        return try M3HistoryRetention(repository: repository,
            ownership: M3ProductionHistoryOwnership(admission: admission))
    }

    private func previewProductionHistory() async throws -> M3HistoryClearPreview {
        let historyEntry = historySubmission
        await acquireOperation(); defer { releaseOperation() }
        guard isCurrentHistorySubmission(historyEntry) else { throw M3HistoryRetentionError.stalePreview }
        guard !historyRecoveryPending, !terminationRequested, !resetRecoveryPending else {
            throw M3ApplicationHistoryFailure.pending
        }
        let service = try productionHistoryService(), now = readClock().wallTime
        var preview = try await Task.detached(priority: .userInitiated) { try service.preview(at: now) }.value
        let scheduled = scheduledBreaksClearCounts(cutoff: preview.retention.historyClearedBefore, at: now)
        preview.scheduledBreaksEligibleCount = scheduled.eligible
        preview.scheduledBreaksRetainedCount = scheduled.retained
        return preview
    }

    /// The scheduled-breaks records History shows now: those that ended on
    /// or before `cutoff`, and the rest.
    private func scheduledBreaksClearCounts(cutoff: Date, at now: Date) -> (eligible: Int, retained: Int) {
        guard let reader = scheduledHistoryReader() else { return (0, 0) }
        let intervals = reader.days(reader.recordedDayKeys(), observedAt: now).values.flatMap(\.intervals)
        let eligible = intervals.filter { !$0.isOpen && $0.end <= cutoff }.count
        return (eligible, intervals.count - eligible)
    }

    private func suspendHistoryWriters() async {
        scheduledExecution?.suspendForStoreMaintenance()
        historyAdmissionID = UUID()
        historyRecoveryPending = true
        runtimeWakeGeneration &+= 1; runtimeWake?.cancel(); runtimeWake = nil
        historyReminderWasRunning = historyReminder?.suspendForHistory() ?? false
        await sessionPersistence?.suspendForHistory()
        await configurationPersistence?.suspendForHistory()
        await onboardingPersistence?.suspendForHistory()
        await diagnostics.stopAndDrain()
    }

    private func resumeUnchangedHistoryWriters() async {
        await sessionPersistence?.resumeUnchangedAfterHistory()
        await configurationPersistence?.resumeUnchangedAfterHistory()
        await onboardingPersistence?.resumeUnchangedAfterHistory()
        await diagnostics.resumeUnchangedAfterHistory()
        historyRecoveryPending = false; historyRequest = nil
        historyReminder?.resumeAfterHistory(wasRunning: historyReminderWasRunning && !terminationRequested)
        if !terminationRequested { scheduledExecution?.resumeAfterStoreMaintenance() }
        // An independently committed Workday save can invalidate the preview
        // while its old UI callback is waiting for the operation queue.
        if let saved = try? await configurationPersistence?.load(),
           saved.revision > configuration.revision {
            await reconcile(adopting: saved)
        }
        scheduleNextRuntimeWake()
    }

    private func adoptHistorySuccessor(_ repository: CoreDataM3DataRepository) async throws {
        // The old actors stay suspended permanently. Each new adapter begins
        // with this successor and fresh persisted state, not a copied old CAS.
        m3Repository = repository
        guard let admission = repository.rootAdmission else { throw M3HistoryRetentionError.unsafeEvidence }
        let clock = readClock, zone = timeZone
        let configurationStore = M3GentleLoopConfigurationStore(repository: repository,
            observationClock: { clock().wallTime }, timeZone: zone)
        let onboardingStore = M3OnboardingProgressStore(repository: repository)
        guard let configuration = try configurationStore.load(),
              let onboarding = try onboardingStore.load() else { throw M3HistoryRetentionError.unsafeEvidence }
        let persistence = try SessionPersistenceCoordinator.resumeAfterHistory(
            fileStore: M3SessionSnapshotStore(repository: repository))
        let zones = try FutureWorkdayService(repository: repository,
            clock: { clock().wallTime }, timeZone: zone).planTimeZones()
        self.configuration = configuration
        onboardingProgress = onboarding
        sessionState = persistence.launchState
        sessionPersistence = persistence
        configurationPersistence = GentleLoopConfigurationPersistence(store: configurationStore)
        onboardingPersistence = OnboardingProgressPersistence(store: onboardingStore)
        makePlanCommandService = AppBootstrap.livePlanCommandServiceFactory(repository: repository,
            configurationStore: configurationStore, clock: clock, fallbackTimeZone: zone)
        installPlanAuthority(zones)
        diagnostics = await diagnostics.successorAfterHistory(admission: admission)
        historyRecoveryPending = false; historyRequest = nil
        historyReminder?.resumeAfterHistory(
            occurrenceStore: M3SelectedDayPlanReminderOccurrenceStore(repository: repository),
            wasRunning: historyReminderWasRunning && !terminationRequested)
        synchronizeBreakPresentationRequest()
        scheduleNextRuntimeWake()
        if !terminationRequested { scheduledExecution?.resumeAfterStoreMaintenance() }
    }

    private func hasUnsettledHistory(through cutoff: Date) -> Bool {
        if let active = sessionState.activeIntent, active.plannedEnd <= cutoff { return true }
        if let pending = sessionState.pendingScheduleOccurrence?.occurrence,
           min(pending.graceEndsAt, pending.scheduledEndAt) <= cutoff { return true }
        if let pending = sessionState.pendingRoutineRest {
            return min(pending.scheduledStartAt.addingTimeInterval(5 * 60), pending.latestStartAt) <= cutoff
        }
        return false
    }

    private func confirmProductionHistory(_ preview: M3HistoryClearPreview) async throws -> M3HistoryClearResult {
        let historyEntry = historySubmission
        await acquireOperation(); defer { releaseOperation() }
        guard isCurrentHistorySubmission(historyEntry) else { throw M3HistoryRetentionError.stalePreview }
        guard !historyRecoveryPending, !terminationRequested, !resetRecoveryPending else {
            throw M3ApplicationHistoryFailure.pending
        }
        let service = try productionHistoryService()
        guard let stamp = service.repository.rootAdmission?.stamp, stamp == preview.rootStamp else {
            throw M3HistoryRetentionError.stalePreview
        }
        let cutoff = preview.retention.historyClearedBefore
        if hasUnsettledHistory(through: cutoff) {
            // A delayed deadline can still produce history at its original
            // end time. Settle it before installing a cutoff, then re-preview.
            let advanced = await advanceRuntimeState(to: readClock())
            scheduleNextRuntimeWake()
            guard advanced, !hasUnsettledHistory(through: cutoff) else {
                throw M3ApplicationHistoryFailure.unsettledActivity
            }
            throw M3HistoryRetentionError.stalePreview
        }
        if try M3HistoryRetention.requiresFreshRecoveryObservation(preview.observation.snapshot, cutoff: cutoff) {
            let reading = readClock()
            guard reading.wallTime > cutoff, let persistence = sessionPersistence,
                  await advanceRuntimeState(to: reading) else {
                throw M3ApplicationHistoryFailure.unsettledActivity
            }
            // This is an ordinary, real observation at explicit confirmation,
            // not a timestamp fabricated by preview or history sanitization.
            try await persistence.checkpoint(at: reading, timeZoneIdentifier: timeZone.identifier)
            scheduleNextRuntimeWake()
            throw M3HistoryRetentionError.stalePreview
        }
        historyService = service
        await suspendHistoryWriters()
        #if DEBUG
        await historySuspensionForTesting?()
        #endif
        historyRequest = preview
        #if DEBUG
        let fault = historyFaultForTesting
        historyFaultForTesting = .none
        #else
        let fault = M3HistoryRetention.Fault.none
        #endif
        do {
            let committed = try await Task.detached(priority: .userInitiated) {
                try service.commit(preview, fault: fault)
            }.value
            // The scheduled-breaks records the confirmation counted are removed with it.
            let result = M3HistoryClearResult(removedCount: committed.removedCount + preview.scheduledBreaksEligibleCount,
                retainedCount: committed.retainedCount + preview.scheduledBreaksRetainedCount, cutoff: committed.cutoff)
            try await adoptHistorySuccessor(service.repository)
            try requireScheduledBreaksHistoryRetired(after: result)
            return result
        } catch M3ApplicationHistoryFailure.scheduledBreaksPending(let cleared) {
            throw M3ApplicationHistoryFailure.scheduledBreaksPending(cleared)
        } catch {
            // Before durable pending, preserve the original runtime and resume.
            // A partial control write or unknown state remains fenced.
            let unchanged: Bool
            do {
                unchanged = try service.repository.rootAdmission?.currentHistoryOperationID() == nil
                    && service.repository === m3Repository
                    && service.repository.rootAdmission?.stamp == preview.rootStamp
            } catch { unchanged = false }
            if unchanged {
                await resumeUnchangedHistoryWriters()
                throw error
            }
            throw M3ApplicationHistoryFailure.pending
        }
    }

    /// Applies the cutoff just confirmed to the days scheduled breaks ran from
    /// this calendar. If this is interrupted, the next scheduled-breaks start
    /// applies the same persisted cutoff before it reads its previous day.
    /// Returns whether every scheduled-breaks day the persisted cutoff
    /// applies to has been removed. A calendar that never ran scheduled
    /// breaks, or has no cutoff, has nothing to remove.
    private func retireScheduledBreaksHistory() -> Bool {
        guard let repository = m3Repository, let admission = repository.rootAdmission,
              let scope = try? M3ExecutorLaunchScope.executing(dataRoot: admission.rootURL),
              FileManager.default.fileExists(atPath: scope.calendarDirectory.path) else { return true }
        do {
            guard let cutoff = try repository.loadSnapshot().retentionState?.historyClearedBefore else { return true }
            let executor = try scope.calendarExecutor()
            _ = try scope.withPlanningGate {
                try M3IsolatedLegacyHandover.retireHistory(in: scope.calendarDirectory, source: admission.stamp,
                                                           executorScope: executor, cutoff: cutoff)
            }
            return true
        } catch {
            return false
        }
    }

    private func requireScheduledBreaksHistoryRetired(after result: M3HistoryClearResult) throws {
        scheduledBreaksRetirementPending = !retireScheduledBreaksHistory()
        if scheduledBreaksRetirementPending { throw M3ApplicationHistoryFailure.scheduledBreaksPending(result) }
    }

    /// Retries removing the scheduled-breaks days a completed Clear History
    /// left behind. Nothing else is changed.
    private func retryScheduledBreaksHistory() async throws {
        await acquireOperation(); defer { releaseOperation() }
        guard !historyRecoveryPending, !terminationRequested, !resetRecoveryPending else {
            throw M3ApplicationHistoryFailure.pending
        }
        scheduledBreaksRetirementPending = !retireScheduledBreaksHistory()
        if scheduledBreaksRetirementPending { throw M3ApplicationHistoryFailure.scheduledBreaksPending(nil) }
    }

    /// An ordinary launch finishes removing scheduled-breaks days a previous
    /// Clear History could not remove, once per launch.
    private func retireScheduledBreaksHistoryAtLaunch() {
        guard !scheduledBreaksRetirementChecked else { return }
        scheduledBreaksRetirementChecked = true
        scheduledBreaksRetirementPending = !retireScheduledBreaksHistory()
    }

    private func retryProductionHistory() async throws -> M3HistoryClearResult {
        await acquireOperation(); defer { releaseOperation() }
        guard historyRecoveryPending, let service = historyService, let request = historyRequest else {
            throw M3HistoryRetentionError.stalePreview
        }
        let root = service.ownership.root
        do {
            let next = try await Task.detached(priority: .userInitiated) {
                try service.repository.shutdown()
                try service.repository.rootAdmission?.close()
                guard let admission = try StorageRootAdmission.join(at: root, role: .application) else {
                    throw M3HistoryRetentionError.ownershipUnavailable
                }
                do {
                    return try M3HistoryRetention.openManaged(
                        ownership: M3ProductionHistoryOwnership(admission: admission), admission: admission)
                } catch { try? admission.close(); throw error }
            }.value
            service.replaceRepository(next)
            let aborted = next.rootAdmission?.abortedHistoryOperationID == request.id
            guard aborted || next.rootAdmission?.completedHistory?.binding.operationID == request.id else {
                throw M3HistoryRetentionError.invalidManifest
            }
            let snapshot = try next.loadSnapshot()
            try await adoptHistorySuccessor(next)
            if aborted { throw M3HistoryRetentionError.stalePreview }
            let result = M3HistoryClearResult(removedCount: request.totalEligibleCount,
                retainedCount: snapshot.actualIntervals.count + request.scheduledBreaksRetainedCount,
                cutoff: request.retention.historyClearedBefore)
            try requireScheduledBreaksHistoryRetired(after: result)
            return result
        } catch M3ApplicationHistoryFailure.scheduledBreaksPending(let cleared) {
            throw M3ApplicationHistoryFailure.scheduledBreaksPending(cleared)
        } catch {
            if !historyRecoveryPending { throw error }
            throw M3ApplicationHistoryFailure.pending
        }
    }
}

/// The menu-bar panel's last plan read.
struct PanelPlans: Equatable {
    let zoneIdentifier: String
    let today: SelectedDayPlan
    let tomorrow: SelectedDayPlan?
    let readAt: Date
}
