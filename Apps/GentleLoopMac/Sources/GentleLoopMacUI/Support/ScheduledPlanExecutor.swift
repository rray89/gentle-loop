import AppKit
import Foundation
import GentleLoopCore
import Observation

#if DEBUG
/// The acceptance bundle and its bundled CLI share a signed pointer to one
/// disposable calendar. A missing or stale scope must fail before opening data.
public enum ScheduledRestAcceptanceScope {
    public static func resolve(bundle: Bundle) throws -> M3ExecutorLaunchScope? {
        guard bundle.object(forInfoDictionaryKey: "GentleLoopIsolatedScheduledRestOnly") as? Bool == true else { return nil }
        guard let file = bundle.url(forResource: "ScheduledRestScope", withExtension: "txt") else {
            throw M3ExecutorAdmissionError.unsafeScope
        }
        let path = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines)
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard scope.isolatedDataRoot != nil else { throw M3ExecutorAdmissionError.unsafeScope }
        return scope
    }
}
#endif

/// Executes the calendar the open planner app edits. Each day is executed by
/// one or more runs (per-day successor stores beside the calendar); a run
/// borrows the planner store's own admission and repository instead of
/// joining the calendar a second time.
///
/// Execution is automatic: once setup is complete, today's run opens with no
/// user action and the following workdays follow it. A calendar change is
/// applied by closing the run cleanly at a safe point and opening the day's
/// next run from the changed calendar. Pausing reminders today lets the block
/// in progress finish, then closes the run until the person resumes or the
/// day changes.
@MainActor
public final class ScheduledPlanExecutor {
    enum Phase: Equatable {
        case idle, running, deferred(Date), waitingForNextDay, paused, suspended, failed(String), stopped
    }

    public let statusSource: ScheduleExecutionStatusSource
    public let remindersPause: RemindersPausedTodayStore
    /// The scheduled Rest in progress, On-screen or Off-screen, for the menu bar.
    public let restPresentation = ScheduledRestPresentationController()
    /// Opens onboarding or the Schedule page for a recovery action the
    /// executor cannot perform itself.
    public var openDestination: (@MainActor (ScheduleExecutionRecoveryAction) -> Void)?

    private weak var store: GentleLoopAppStore?
    private let executor: M3ProductionExecutorAdmission
    private let scope: M3ExecutorLaunchScope
    private let clock: @MainActor () -> ClockReading
    private let presence: SystemDeadlinePresenceMonitor
    private let scheduler: any RuntimeWakeScheduling
    private let presenter: any ScheduledPromptPresenting
    /// Used only when `presenter` cannot show a prompt.
    public var promptNotifications: ScheduledPromptNotifications?
    private let makeScreen: (M3NativeAskProducer, TimeZone, BreakDisplaySelection) -> any BreakPresentationCoordinating
    private let changeDebounce: TimeInterval
    private let pollInterval: TimeInterval?

    private(set) var phase: Phase = .idle { didSet { recordPause() } }
    private var lease: M3IsolatedLegacyHandover?
    /// A closed run whose store did not detach. It still holds the calendar,
    /// so no other run opens until Retry detaches it: there is never more
    /// than one writer, and the same process continues afterwards.
    private var closingLease: M3IsolatedLegacyHandover?
    private(set) var producer: M3NativeAskProducer?
    private var screen: (any BreakPresentationCoordinating)?
    private var lifecycle: M3NativeLifecycleSource?
    private var following: M3FollowingWorkdayCoordinator?
    private var lastReasons: Set<M3AwayReason> = []
    private var lastInteractive = false
    private var unfinishedOrigin: UUID?
    private var occurrences: [UUID: M3PlannedOccurrence] = [:]
    private var zone: TimeZone = .autoupdatingCurrent
    private(set) var pending: M3NativePendingToken?
    private var askPromptID: String?
    /// The Ask waiting for a display: its card could not be shown.
    private var askNeedsCard = false
    private var headsUpPrompt: (id: String, until: Date, block: HeadsUpBlock, isCard: Bool)?
    /// A block as its heads-up announced it: the occurrence and its start.
    private struct HeadsUpBlock: Hashable { let occurrenceID: UUID; let startsAt: Date }
    /// Heads-ups already shown today, carried across re-segmented runs: an
    /// unchanged block is announced once, a moved or new one again.
    private var shownHeadsUps: Set<HeadsUpBlock> = []
    /// Set while a run records its clean exit; no prompt is shown meanwhile.
    private var closingRun = false
    /// The calendar changed while a run was open; it is applied at the next safe point.
    private(set) var resegmentPending = false
    /// Pause is on and the block in progress ends here, when the run closes.
    /// Set only while that run is open: `closeDay` clears it.
    private(set) var pauseClosesAt: Date?
    /// Where the run a pause closed ended its block, while that pause begins.
    private var pauseBeganAt: Date?
    /// Resumed after a pause inside a block: that block is not entered. The
    /// next run opens at once and records the block's remaining time as Idle.
    private(set) var resumeSkips: (occurrenceID: UUID, endsAt: Date)?
    /// A changed plan reopened the run inside a planned block the old run
    /// never entered (its Ask was skipped or went unanswered): the next run
    /// enters that block by its own start policy, as after a Rest's end, so
    /// Ask First asks again and nothing starts silently.
    private var reentersByPolicy: UUID?
    /// The block Resume today skipped, until its end: a changed plan keeps
    /// it skipped (Idle until the next block), as the resume left it.
    private var skippedByResume: (occurrenceID: UUID, endsAt: Date)?
    /// A changed plan takes over at this instant, the end of the Rest in
    /// progress (or the changed workday's end inside that Rest, once that end
    /// has come and the close is due). The open run is handed off there: its
    /// owner refuses every
    /// fresh command but the clean exit whose own reading has reached it, so
    /// neither a late wake, a reconcile nor a presence change lets the old
    /// plan act at or after that end. The next run enters the block then in
    /// progress by its own policy, not as already begun. The intent lasts
    /// until a run opens (a failed detach's Retry, a display returning, a
    /// deferred start), or a pause or store maintenance drops it.
    private(set) var handoverAt: Date?
    private var failure: String?
    private var started = false
    /// Clear History or Reset holds the calendar: no run opens until
    /// `resumeAfterStoreMaintenance`, whatever is retried meanwhile.
    private var maintenanceHold = false
    private var shuttingDown = false
    /// Start attempts in a row that found the calendar briefly held by a
    /// store call in this process. A few are retried; then the start fails.
    private var busyStarts = 0
    static let busyStartRetries = 5
    private var migrationFiles: [URL] = []
    private var pollStamp: [String] = []
    private var wakes: [String: (id: UUID, handle: any RuntimeWakeCancellation)] = [:]

    public convenience init(store: GentleLoopAppStore, scope: M3ExecutorLaunchScope,
                            executor: M3ProductionExecutorAdmission, presence: SystemDeadlinePresenceMonitor,
                            scheduler: any RuntimeWakeScheduling, presenter: any ScheduledPromptPresenting,
                            clock: @escaping @MainActor () -> ClockReading) {
        self.init(store: store, scope: scope, executor: executor, clock: clock, presence: presence,
                  scheduler: scheduler, presenter: presenter,
                  makeScreen: { M3ScheduledRestScreen(producer: $0, timeZone: $1, displaySelection: $2) },
                  changeDebounce: 1, pollInterval: 10)
    }

    init(store: GentleLoopAppStore, scope: M3ExecutorLaunchScope, executor: M3ProductionExecutorAdmission,
         clock: @escaping @MainActor () -> ClockReading, presence: SystemDeadlinePresenceMonitor,
         scheduler: any RuntimeWakeScheduling, presenter: any ScheduledPromptPresenting,
         makeScreen: @escaping (M3NativeAskProducer, TimeZone, BreakDisplaySelection) -> any BreakPresentationCoordinating,
         changeDebounce: TimeInterval = 0, pollInterval: TimeInterval? = nil) {
        self.store = store
        self.scope = scope
        self.executor = executor
        self.clock = clock
        self.presence = presence
        self.scheduler = scheduler
        self.presenter = presenter
        self.makeScreen = makeScreen
        self.changeDebounce = changeDebounce
        self.pollInterval = pollInterval
        remindersPause = store.remindersPause
        statusSource = ScheduleExecutionStatusSource()
        statusSource.performRecovery = { [weak self] action in self?.performRecovery(action) }
        let presenceBoundary = presence.onPresenceBoundary
        presence.onPresenceBoundary = { [weak self] boundary in
            await presenceBoundary?(boundary)
            self?.presenceDidChange()
        }
        let awayBoundary = presence.onAwayBoundary
        presence.onAwayBoundary = { [weak self] boundary in
            await awayBoundary?(boundary)
            self?.recordPause(at: boundary.reading.wallTime, reasons: boundary.activeReasons)
            self?.presenceDidChange()
        }
        remindersPause.addChangeHandler { [weak self] _ in self?.pauseDidChange() }
        store.delegateReminders(to: self)
        publishStatus()
    }

    // MARK: Lifecycle

    /// Starts execution once the store runtime is ready. A selection or
    /// request left by the two-process build is honoured once by the ordinary
    /// start, which resumes or closes that day. The files are removed only
    /// once a run of today has opened (directly, or as the following workday)
    /// or today's run is found ended; while the start is deferred, waits or
    /// fails they stay, and every later attempt (a display returning, Retry, a
    /// calendar change, the next launch) checks again.
    public func start() {
        guard !started, !shuttingDown else { return }
        started = true
        let request = scope.scheduledRestSelectionURL.deletingLastPathComponent()
            .appending(path: "scheduled-rest-request.json")
        migrationFiles = [scope.scheduledRestSelectionURL, request].filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        store?.retireLegacyAutomationPause(into: remindersPause)
        removeClearedPauses()
        attemptStart()
        schedulePoll()
    }

    /// Records the open run's clean exit before the store shuts down.
    public func shutdown() {
        settleResponse()
        shuttingDown = true
        cancelAllWakes()
        following?.stop()
        following = nil
        closeRunCleanly()
        closeDay()
        finishClosing()
        phase = .stopped
        store?.scheduledBlockInProgress = nil
        store?.scheduledRunNow = nil
    }

    /// Clear History or Reset is about to replace the calendar: the open run
    /// records its clean exit and nothing opens until `resumeAfterStoreMaintenance`.
    func suspendForStoreMaintenance() {
        guard started, !shuttingDown else { return }
        settleResponse()
        maintenanceHold = true
        closeForHold()
    }

    /// Records the open run's clean exit and keeps every run closed.
    private func closeForHold() {
        resegmentPending = false
        pauseClosesAt = nil
        handoverAt = nil
        cancelAllWakes()
        following?.stop()
        following = nil
        closeRunCleanly()
        closeDay()
        finishClosing()
        phase = .suspended
        publishStatus()
    }

    func resumeAfterStoreMaintenance() {
        guard started, !shuttingDown, maintenanceHold else { return }
        settleResponse()
        maintenanceHold = false
        removeClearedPauses()
        phase = .idle
        attemptStart()
        schedulePoll()
    }

    private func finishMigration() {
        for url in migrationFiles { try? FileManager.default.removeItem(at: url) }
        migrationFiles = []
    }

    // MARK: Start

    private enum StartError: LocalizedError {
        case displayUnavailable, pausedToday
        var errorDescription: String? {
            switch self {
            case .displayUnavailable: "An active, unlocked display is needed to start today's reminders."
            case .pausedToday: "Reminders are paused for today."
            }
        }
    }

    /// `busyRetry`: this attempt is a retry the busy handling below scheduled.
    /// Any other attempt is a new start with its own retries.
    private func attemptStart(busyRetry: Bool = false) {
        if !busyRetry { busyStarts = 0 }
        guard started, !shuttingDown, !maintenanceHold, phase != .suspended, lease == nil else { return }
        guard closingLease == nil else { publishStatus(); return }
        cancelWake("start")
        failure = nil
        guard let store, let source = store.scheduledExecutionRepository else {
            fail("The calendar is not open.")
            return
        }
        guard store.onboardingProgress.isCompleted else {
            phase = .idle
            publishStatus()
            return
        }
        if remindersPause.isPausedToday {
            enterPaused()
            return
        }
        if let skipped = resumeSkips, clock().wallTime >= skipped.endsAt { resumeSkips = nil }
        do {
            try M3IsolatedLegacyHandover.applyHistoryRetention(executor: executor, source: source)
            var prior = try M3IsolatedLegacyHandover.latest(executor: executor, source: source)
            if let running = prior, try endsUnfinished(running, source: source) {
                // An earlier day was left running after its workday ended. Its
                // records stay as they are; the day is closed so today can start.
                try M3IsolatedLegacyHandover.abandon(executor: executor, source: source, day: running.day.storageKey,
                                                     generation: running.generation, at: clock().wallTime)
                prior = try M3IsolatedLegacyHandover.latest(executor: executor, source: source)
            }
            if let prior, prior.status == .trackingEnded {
                try waitForNextDay(after: M3FollowingWorkdayTerminal.read(prior.snapshot))
                // An ended run of today: the day the files were left for is over.
                // Otherwise they stay until the following day's run opens.
                if endedToday(prior) { finishMigration() }
            } else if let prior, prior.status == .running,
                      let audit = try M3NativeReceiptAuthority.audit(prior.snapshot),
                      let origin = Self.unfinishedOriginID(audit),
                      let previous = try M3IsolatedLegacyHandover.latest(executor: executor, source: source, before: prior.day),
                      previous.status == .trackingEnded {
                // A previous launch wrote this day's origin, then stopped before enrolling the display.
                try waitForNextDay(after: M3FollowingWorkdayTerminal.read(previous.snapshot), resuming: origin)
            } else {
                if let prior { try carryBlockInProgress(from: prior) }
                try activateDay()
            }
        } catch let rest as M3FollowingWorkdayCoordinator.RestInProgress {
            closeDay()
            deferStart(until: rest.endsAt)
        } catch StartError.displayUnavailable {
            closeDay()
            deferStart(until: clock().wallTime)
        } catch StorageRootAdmissionError.busy where busyStarts < Self.busyStartRetries {
            // Another call in this process holds the calendar for a moment
            // (at launch, often a store write). Try again shortly.
            busyStarts += 1
            closeDay()
            deferStart(until: clock().wallTime.addingTimeInterval(1), busyRetry: true)
            return
        } catch {
            closeDay()
            fail((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    /// Opening again inside a block (a relaunch, say): what today's latest run
    /// had done about it holds. A Rest the person ended early, or a block
    /// skipped on resume, is not entered again, and the run opens now rather
    /// than at that block's end. A block whose Ask was never answered is
    /// entered by its own policy, so Ask First asks again.
    private func carryBlockInProgress(from prior: M3IsolatedLegacyHandover.PriorDay) throws {
        guard resumeSkips == nil, reentersByPolicy == nil, handoverAt == nil,
              prior.status != .unstarted, let zone = prior.anchor,
              prior.day == WorkdayCalendar.date(at: clock().wallTime, in: zone),
              let block = blockInProgress(),
              let audit = try M3NativeReceiptAuthority.audit(prior.snapshot), audit.latest.lifecycleState != nil else { return }
        if audit.context.startupSkippedOccurrenceID == block.occurrenceID {
            resumeSkips = block
            skippedByResume = block
        } else {
            markBlockInProgress(prior.snapshot, now: clock().wallTime)
        }
    }

    /// Keeps trying at `deadline`, and whenever the display becomes active after it.
    private func deferStart(until deadline: Date, busyRetry: Bool = false) {
        guard !shuttingDown else { return }
        phase = .deferred(deadline)
        schedule("start", at: deadline) { [weak self] in
            guard let self, case .deferred = phase else { return }
            if presence.observationPresence != .active { publishStatus(); return }
            phase = .idle
            attemptStart(busyRetry: busyRetry)
        }
        publishStatus()
    }

    private func fail(_ reason: String) {
        failure = reason
        phase = .failed(reason)
        publishStatus()
    }

    private func waitForNextDay(after terminal: M3FollowingWorkdayTerminal, resuming origin: UUID? = nil) throws {
        closeDay()
        unfinishedOrigin = origin
        guard let source = store?.scheduledExecutionRepository else { throw M3NativeSessionError.invalidAuthority }
        following?.stop()
        let next = M3FollowingWorkdayCoordinator(previous: terminal, clock: clock,
            source: { try source.loadSnapshot() }, scheduler: scheduler) { [weak self] entry in
                guard let self, !self.shuttingDown else { throw M3NativeSessionError.invalidAuthority }
                if self.remindersPause.isPaused(on: entry.reading.wallTime) {
                    Task { @MainActor [weak self] in self?.enterPaused() }
                    throw StartError.pausedToday
                }
                do { try self.activateDay(expected: entry) }
                catch {
                    self.closeDay()
                    self.phase = .waitingForNextDay
                    self.failure = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                    self.publishStatus()
                    // The coordinator records this failure (or a retry) only
                    // after it is thrown; show the state it settles on.
                    Task { @MainActor [weak self] in self?.publishStatus() }
                    throw error
                }
            }
        following = next
        phase = .waitingForNextDay
        publishStatus()
        next.refresh()
        if let error = next.lastError, !(error is StartError) {
            failure = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        publishStatus()
    }

    /// The ended run is today's (by its own anchor zone): today's workday is over.
    private func endedToday(_ prior: M3IsolatedLegacyHandover.PriorDay) -> Bool {
        guard let zone = prior.anchor else { return false }
        return prior.day.storageKey >= WorkdayCalendar.date(at: clock().wallTime, in: zone).storageKey
    }

    /// A running day from an earlier date whose covered workday has ended.
    private func endsUnfinished(_ prior: M3IsolatedLegacyHandover.PriorDay, source: CoreDataM3DataRepository) throws -> Bool {
        let now = clock().wallTime
        guard prior.status == .running, let zone = prior.anchor,
              let audit = try M3NativeReceiptAuthority.audit(prior.snapshot),
              now > (audit.origin.coverage.days.first { $0.dateKey == prior.day.storageKey }?.workday?.endsAt ?? .distantFuture),
              prior.day.storageKey < WorkdayCalendar.date(at: now, in: zone).storageKey else { return false }
        if Self.unfinishedOriginID(audit) != nil,
           try M3IsolatedLegacyHandover.latest(executor: executor, source: source, before: prior.day)?.status == .trackingEnded {
            return false
        }
        return true
    }

    private static func unfinishedOriginID(_ audit: M3NativeReceiptAuthority) -> UUID? {
        let commit = audit.latest
        guard commit.command.operation == .beginOrRecover, commit.command.previousCommitDigest == nil,
              audit.receipts.count == 1, commit.marker.state == .running, commit.lifecycleState == nil
        else { return nil }
        return commit.command.frameID
    }

    private func activateDay(expected: M3FollowingWorkdayCoordinator.Entry? = nil) throws {
        guard let store, let source = store.scheduledExecutionRepository, lease == nil, closingLease == nil else {
            throw M3NativeSessionError.invalidAuthority
        }
        let sourceSnapshot = try source.loadSnapshot()
        let reading = clock()
        // Resumed inside a block: the run opens now and does not enter it.
        let skipped = expected == nil ? resumeSkips.flatMap { skip in
            sourceSnapshot.plannedOccurrences.contains {
                $0.occurrenceID == skip.occurrenceID && $0.startsAt <= reading.wallTime && reading.wallTime < $0.endsAt
            } ? skip.occurrenceID : nil
        } : nil
        // Handed off at a Rest's end: the block in progress at that instant,
        // while it lasts, is entered by its own policy on the run's first
        // reconcile, however late this run opens.
        let entered = expected == nil && skipped == nil ? handoverAt.flatMap { at in
            sourceSnapshot.plannedOccurrences.first {
                $0.startsAt <= at && at < $0.endsAt
                    && $0.startsAt <= reading.wallTime && reading.wallTime < $0.endsAt
            }?.occurrenceID
        } ?? reentersByPolicy.flatMap { id in
            sourceSnapshot.plannedOccurrences.contains {
                $0.occurrenceID == id && $0.startsAt <= reading.wallTime && reading.wallTime < $0.endsAt
            } ? id : nil
        } : nil
        if let expected {
            try M3FollowingWorkdayCoordinator.qualify(expected, snapshot: sourceSnapshot, at: reading)
        } else {
            try M3FollowingWorkdayCoordinator.requireOutsideRest(sourceSnapshot, at: reading.wallTime,
                                                                 skipping: skipped ?? entered)
        }
        guard presence.observationPresence == .active else { throw StartError.displayUnavailable }
        let day = try M3IsolatedLegacyHandover.open(executor: executor, source: source,
            at: reading, readClock: clock, delegated: true,
            // Only a run's first policy save leaves a block to policy entry.
            startingNewRun: entered != nil && entered == reentersByPolicy)
        lease = day
        let prior = try M3NativeReceiptAuthority.audit(day.repository.loadSnapshot())
        if let expected {
            if let unfinishedOrigin {
                guard let prior, Self.unfinishedOriginID(prior) == unfinishedOrigin,
                      day.day == expected.date.storageKey,
                      prior.origin.coverage.days.contains(where: { $0.dateKey == day.day && $0.workday == expected.workday }) else {
                    throw M3IsolatedHandoverError.invalidPredecessor
                }
            } else {
                guard prior == nil else { throw M3IsolatedHandoverError.invalidPredecessor }
                let begun = try day.owner.beginScheduledCalendar(following: expected)
                guard let receipt = begun.receipt else { throw M3NativeSessionError.invalidAuthority }
                unfinishedOrigin = receipt.commitID
            }
        } else if prior?.latest.lifecycleState == nil {
            _ = try day.owner.beginScheduledCalendar(skipping: skipped, enteringByPolicy: entered)
        }
        let facts = try day.owner.makeScheduledLifecycleSource(reasons: presence.activeAwayReasons,
                                                                interactivity: M3NativeInteractivity.confirmed)
        lifecycle = facts
        lastReasons = Set(presence.activeAwayReasons)
        lastInteractive = true
        _ = try day.owner.receiveScheduledCalendarBaseline(following: expected, skipping: skipped, enteringByPolicy: entered)
        unfinishedOrigin = nil
        resumeSkips = nil
        reentersByPolicy = nil
        let seeded = try day.repository.loadSnapshot()
        occurrences = Dictionary(seeded.plannedOccurrences.map { ($0.occurrenceID, $0) }, uniquingKeysWith: { first, _ in first })
        shownHeadsUps = shownHeadsUps.filter { $0.startsAt > reading.wallTime.addingTimeInterval(-86_400) }
        let record: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = { [weak self] claim in
            self?.record(claim) ?? .init(claimID: claim.claimID, notification: .permissionNotRequested, companion: .unavailable)
        }
        let runner: M3NativeAskProducer
        if prior?.context.globalPolicy != nil {
            runner = try .makeScheduledCalendarGlobal(repository: day.repository, owner: day.owner,
                clock: clock, scheduler: scheduler, recorder: record)
        } else {
            runner = try .makeScheduledCalendar(repository: day.repository, owner: day.owner,
                clock: clock, scheduler: scheduler, recorder: record)
        }
        producer = runner
        // The rest screen is attached before the policy is saved: a block left
        // to policy entry is entered right after the save, and an Auto Start
        // Rest entered there opens its screen.
        let configuration = try M3GentleLoopConfigurationStore(repository: source).load()
        zone = try FutureWorkdayService(repository: source, clock: { reading.wallTime }, timeZone: .current)
            .planTimeZones().displayTimeZone
        let window = makeScreen(runner, zone, configuration?.breakExperience.displaySelection ?? .mainDisplay)
        screen = window
        (window as? M3ScheduledRestScreen)?.presentationController = restPresentation
        runner.attachBreakWindows(window)
        try day.owner.prepareExecutionPolicy()
        // The block in progress (entered by the first reconcile) or the next
        // one decides the run's start policy: its own override, else Settings.
        // A skipped block in progress does not count.
        let mode = Self.startPolicy(in: seeded, at: reading.wallTime, includingCurrent: skipped == nil,
                                    default: store.configuration.defaultStartPolicy)
        if prior?.context.globalPolicy?.mode != mode { try Self.save(mode, in: runner) }
        runner.didReconcile = { [weak self, weak runner] in
            guard let self, let runner, self.producer === runner else { return }
            self.runnerDidReconcile(runner)
        }
        runner.observeFollowingWorkday { [weak self, weak runner] result in
            guard let self, let runner, self.producer === runner, !self.shuttingDown else { return }
            do { try self.waitForNextDay(after: result.get()) }
            catch { self.fail("Could not follow the next workday: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))") }
        }
        following?.stop()
        following = nil
        // The handover is complete: this run's first reconcile enters the
        // block left to it, and later policy alignment applies again.
        handoverAt = nil
        phase = .running
        runner.reconcile()
        // A run of today has taken over: what the two-process build left is done.
        finishMigration()
        publishStatus()
    }

    /// The start policy for the block a run is about to enter: the block's
    /// own override, else the Settings default. With `includingCurrent`, a
    /// block already in progress counts (a fresh run enters it on its first
    /// reconcile); otherwise only a block starting after `now`.
    static func startPolicy(in snapshot: M3DataSnapshot, at now: Date, includingCurrent: Bool,
                            default mode: SelectedDayPlanStartPolicy) -> SelectedDayPlanStartPolicy {
        let candidates = snapshot.plannedOccurrences.filter {
            includingCurrent ? $0.endsAt > now : $0.startsAt > now
        }
        guard let next = candidates.min(by: { $0.startsAt < $1.startsAt }),
              let plans = try? M3NativeReceiptAuthority.plans(snapshot, keepingLocks: true),
              let plan = plans.first(where: { $0.date.storageKey == next.dateKey }),
              plan.revision == next.planRevision,
              let block = plan.blocks.first(where: { $0.id == next.occurrenceID }) else { return mode }
        return block.startPolicyOverride ?? mode
    }

    /// The kernel decides each transition with the run's single start policy,
    /// so per-block overrides are honoured by switching that policy to the
    /// next block's own policy once the current block has been entered or
    /// asked about. An Ask that waits for an answer, or a skipped block that
    /// continues, keeps its own episode: the kernel still asks, retries and
    /// expires it as before, and the switched policy only decides the block
    /// after it, which then starts by its own policy.
    /// Returns whether the policy changed (the producer then reconciled again).
    @discardableResult
    private func alignStartPolicy(_ runner: M3NativeAskProducer) -> Bool {
        guard let store, let lease, producer === runner, runner.state == .ready,
              !closingRun, !shuttingDown, pauseClosesAt == nil, handoverAt == nil, !handoffReached,
              // A plain journal read: the save below is the run's own qualified
              // command. A proof qualification here (on every calendar change)
              // can read past a Rest's end and revoke the proof a clean exit
              // there needs.
              let snapshot = try? lease.repository.loadSnapshot(),
              let audit = try? M3NativeReceiptAuthority.audit(snapshot) else { return false }
        let want = Self.startPolicy(in: snapshot, at: clock().wallTime, includingCurrent: false,
                                    default: store.configuration.defaultStartPolicy)
        guard audit.context.globalPolicy?.mode != want else { return false }
        do {
            try Self.save(want, in: runner)
            return true
        } catch {
            // Not fatal: the run keeps its current policy and the next
            // reconcile tries again. Status reports a refused producer.
            return false
        }
    }

    static func save(_ value: SelectedDayPlanStartPolicy, in runner: M3NativeAskProducer) throws {
        let version = try runner.executionPolicyVersion()
        _ = try runner.changeExecutionPolicy(.init(mode: value,
            expectedConfigurationRevision: version.configurationRevision,
            expectedConfigurationDigest: version.configurationDigest,
            expectedPolicyGeneration: version.policyGeneration,
            expectedSettingsGeneration: version.settingsGeneration))
    }

    // MARK: Close

    /// Records the open run's clean exit. A due transition is reconciled first
    /// when the exit is refused because the run is not current, except at a
    /// handover: the old plan never acts there, and a run that cannot record
    /// its exit stays as it is and is closed as stopped when the next opens.
    private func closeRunCleanly() {
        guard let lease, let producer else { return }
        closingRun = true
        defer { closingRun = false }
        do { _ = try lease.owner.cleanClose() }
        catch {
            guard producer.state == .ready, handoverAt == nil else { return }
            producer.holdWakes(from: nil)
            producer.reconcile()
            _ = try? lease.owner.cleanClose()
        }
    }

    /// `keepingHeadsUp`: a re-segment keeps a visible heads-up up; the next
    /// run dismisses it only if its block changed.
    private func closeDay(keepingHeadsUp: Bool = false) {
        producer?.didReconcile = nil
        producer?.stop()
        producer = nil
        lifecycle = nil
        screen = nil
        occurrences = [:]
        if keepingHeadsUp {
            if let askPromptID { dismissPrompt(id: askPromptID) }
            askPromptID = nil
        } else {
            dismissPrompts()
        }
        pending = nil
        cancelWake("safePoint")
        cancelWake("pause")
        // A pause's close belongs to the run it was to close and ends with
        // it, however the run closed (a due workday end, a Retry that gave
        // up): it never caps or silences the run that opens next.
        pauseClosesAt = nil
        if let lease {
            self.lease = nil
            closingLease = lease
            finishClosing()
        }
    }

    /// Detaches a closed run's store. On failure the run stays closing: the
    /// status asks for Retry, which tries the same detach again.
    @discardableResult
    private func finishClosing() -> Bool {
        guard let closing = closingLease else { return true }
        do {
            try closing.shutdown()
            closingLease = nil
            return true
        } catch {
            fail("Today's reminders could not close their records: "
                + ((error as? LocalizedError)?.errorDescription ?? String(describing: error)))
            return false
        }
    }

    // MARK: Producer state

    private func runnerDidReconcile(_ runner: M3NativeAskProducer) {
        // A policy switch reconciles again and re-enters here.
        if alignStartPolicy(runner) { return }
        refreshPrompt(runner)
        if resegmentPending, !closingRun { evaluateSafePoint() }
        publishStatus()
    }

    private func refreshPrompt(_ runner: M3NativeAskProducer) {
        let now = clock().wallTime
        if let headsUp = headsUpPrompt, now >= headsUp.until {
            dismissPrompt(id: headsUp.id)
            headsUpPrompt = nil
        }
        var next: (token: M3NativePendingToken, details: M3AskFirstPendingDetails?)?
        // A handed-off run shows no Ask (none waits when one is handed off) and
        // is not re-qualified for one: past the handoff that revokes its proof.
        if runner.state == .ready, pauseClosesAt == nil, !closingRun, handoverAt == nil, !handoffReached,
           let snapshot = try? lease?.owner.currentPublication().snapshot,
           let prompt = try? M3NativeAskEpisode.pending(snapshot), prompt.status == .awaitingDecision,
           let audit = try? M3NativeReceiptAuthority.audit(snapshot) {
            next = (.init(prompt, settingsGeneration: audit.context.settingsGeneration,
                          policyGeneration: audit.context.policyGeneration), prompt.askFirst)
        }
        guard let next else {
            if let askPromptID { dismissPrompt(id: askPromptID) }
            askPromptID = nil
            pending = nil
            return
        }
        if next.token != pending {
            pending = next.token
            showAsk(next.token, details: next.details)
        }
    }

    private enum Shown: Equatable {
        case card, notification(M3NativeDeliveryResult.Notification), nothing

        var reachedPerson: Bool { self == .card || self == .notification(.accepted) }
    }

    private func show(_ content: ScheduledPromptContent) -> Shown {
        if presenter.show(content) {
            promptNotifications?.remove(id: content.id)
            return .card
        }
        return promptNotifications.map { Shown.notification($0.deliver(content)) } ?? .nothing
    }

    private func dismissPrompt(id: String) {
        presenter.dismiss(id: id)
        promptNotifications?.remove(id: id)
    }

    @discardableResult
    private func showAsk(_ token: M3NativePendingToken, details: M3AskFirstPendingDetails?) -> Shown {
        let id = "ask-\(token.generationID.uuidString)"
        if let askPromptID, askPromptID != id { dismissPrompt(id: askPromptID) }
        if let headsUp = headsUpPrompt { dismissPrompt(id: headsUp.id); headsUpPrompt = nil }
        askPromptID = id
        let occurrence = occurrences[token.occurrenceID]
        let kind = details?.targetKind ?? occurrence?.kind ?? .focus
        let shown = show(.scheduled(id: id, kind: .askToStart, blockKind: kind == .rest ? .rest : .focus,
            start: details?.occurrenceStartsAt ?? occurrence?.startsAt ?? clock().wallTime,
            end: details?.occurrenceEndsAt ?? occurrence?.endsAt ?? clock().wallTime,
            timeZone: zone, locale: .autoupdatingCurrent,
            onStart: { [weak self] in self?.respond(.start(token)) },
            onSkip: { [weak self] in self?.respond(.skip(token)) },
            onStartOnScreen: { [weak self] in self?.respond(.start(token), restPresentation: .onScreen) }))
        askNeedsCard = shown != .card
        if shown == .card {
            // A re-delivery (details nil) is not measured against the block's start.
            ScheduledBoundaryTiming.note(.promptShown, planned: details?.occurrenceStartsAt,
                ["kind=ask", "occurrence=\(token.occurrenceID.uuidString)"])
        }
        return shown
    }

    /// A delivery the run claimed. The result records whether the prompt
    /// panel actually showed it, or else whether macOS took a notification;
    /// nothing activates the app or takes focus.
    private func record(_ claim: M3NativeDeliveryClaim) -> M3NativeDeliveryResult {
        var companion = M3NativeDeliveryResult.Companion.unavailable
        var notification = M3NativeDeliveryResult.Notification.permissionNotRequested
        func note(_ shown: Shown) {
            switch shown {
            case .card: companion = .recorded
            case let .notification(result): notification = result
            case .nothing: break
            }
        }
        if !closingRun, pauseClosesAt == nil, !remindersPause.isPausedToday {
            switch claim.channel {
            case .headsUp:
                if let occurrence = occurrences[claim.occurrenceID] {
                    let block = HeadsUpBlock(occurrenceID: occurrence.occurrenceID, startsAt: occurrence.startsAt)
                    if shownHeadsUps.contains(block) {
                        // An earlier run of today already showed it: never again.
                        if let headsUpPrompt, headsUpPrompt.block == block {
                            note(headsUpPrompt.isCard ? .card : .notification(.accepted))
                        }
                    } else {
                        let shown = showHeadsUp(occurrence, until: claim.eligibleUntil)
                        if shown.reachedPerson { shownHeadsUps.insert(block) }
                        note(shown)
                    }
                }
            case .finalRetry:
                if let pending, pending.generationID == claim.pendingGenerationID {
                    note(showAsk(pending, details: nil))
                }
            case .started, .delayed, .card:
                break
            }
        }
        return .init(claimID: claim.claimID, notification: notification, companion: companion)
    }

    private func showHeadsUp(_ occurrence: M3PlannedOccurrence, until: Date) -> Shown {
        let id = "headsUp-\(occurrence.occurrenceID.uuidString)"
        if askPromptID != nil { return .nothing }
        let shown = show(.scheduled(id: id, kind: .headsUp,
            blockKind: occurrence.kind == .rest ? .rest : .focus,
            start: occurrence.startsAt, end: occurrence.endsAt, timeZone: zone, locale: .autoupdatingCurrent))
        guard shown.reachedPerson else { return shown }
        if shown == .card {
            ScheduledBoundaryTiming.note(.promptShown, planned: nil,
                ["kind=heads-up", "occurrence=\(occurrence.occurrenceID.uuidString)"])
        }
        headsUpPrompt = (id, until, HeadsUpBlock(occurrenceID: occurrence.occurrenceID, startsAt: occurrence.startsAt),
                         shown == .card)
        schedule("headsUp", at: until) { [weak self] in
            guard let self, let headsUp = headsUpPrompt, headsUp.id == id else { return }
            dismissPrompt(id: id)
            headsUpPrompt = nil
        }
        return shown
    }

    private func dismissPrompts() {
        if let askPromptID { dismissPrompt(id: askPromptID) }
        askPromptID = nil
        if let headsUp = headsUpPrompt { dismissPrompt(id: headsUp.id) }
        headsUpPrompt = nil
        cancelWake("headsUp")
    }

    /// Start or Skip on an Ask First prompt. `.onScreen` is Start On-Screen
    /// Rest: the same Start, with the Rest it opens shown On-screen, as if
    /// switched there at once. Presentation only; the records are the same.
    ///
    /// The record is written off the main thread (see
    /// `M3NativeAskProducer.actionOffMain`): only the first click of a prompt
    /// counts, and a click while one is being recorded does nothing.
    func respond(_ value: M3NativePendingAction,
                 restPresentation: ScheduledRestPresentationMode = .offScreen) {
        guard let producer, pending == value.token, response == nil else { return }
        response = Task { @MainActor [weak self] in
            do { try await producer.actionOffMain(value, restPresentation: restPresentation) }
            catch {
                if let self, self.producer === producer, pending == value.token {
                    pending = nil
                    if let askPromptID { dismissPrompt(id: askPromptID) }
                    askPromptID = nil
                    publishStatus()
                }
            }
            self?.response = nil
            if self?.statusDeferred == true { self?.publishStatus() }
            self?.store?.offMainWritesEnded &+= 1
        }
    }
    /// The click being recorded, if any.
    private var response: Task<Void, Never>?
    private var statusDeferred = false
    /// A path that acts on the run while a click is being recorded (off the
    /// main thread) first waits for that record and acknowledges it, so it
    /// acts after the record, in order, as when the record was synchronous.
    /// Only these rare overlaps wait; an ordinary click never does.
    private func settleResponse() {
        guard response != nil else { return }
        lease?.owner.settleWriteInFlight()
    }
    #if DEBUG
    /// Waits until the click being recorded, if any, is recorded and published.
    func settleResponseForTesting() async { await response?.value }
    #endif

    public func displaysChanged() {
        (screen as? M3ScheduledRestScreen)?.displayConfigurationChanged()
        if askNeedsCard, let pending, response == nil, !closingRun, pauseClosesAt == nil {
            showAsk(pending, details: nil)
        }
    }

    func presenceDidChange() {
        // A presence fact changes the lifecycle source the click's frozen
        // command was admitted against: it follows the record, never races it.
        settleResponse()
        // At or after a handover instant the old run gets no presence fact:
        // the changed plan takes over first, and the next run reads presence.
        if let at = handoverAt, lease != nil, clock().wallTime >= at { switchAtRestEnd() }
        if let lifecycle, let producer {
            let reasons = Set(presence.activeAwayReasons)
            let interactive = presence.observationPresence == .active
            if reasons != lastReasons || interactive != lastInteractive {
                lifecycle.emit(added: reasons.subtracting(lastReasons).sorted { $0.rawValue < $1.rawValue },
                    removed: lastReasons.subtracting(reasons).sorted { $0.rawValue < $1.rawValue },
                    interactivity: interactive ? .confirmed : .unproved, reading: clock())
                lastReasons = reasons
                lastInteractive = interactive
                producer.sourceDidChange()
            }
        } else if let following {
            following.refresh()
        } else if case let .deferred(deadline) = phase, clock().wallTime >= deadline,
                  presence.observationPresence == .active {
            phase = .idle
            attemptStart()
        }
        publishStatus()
    }

    // MARK: Calendar changes

    /// A plan, workday or Settings change may have been saved, here or by the
    /// CLI. Bursts are debounced; the change is applied at the next safe point.
    public func calendarMayHaveChanged() {
        guard started, !shuttingDown, phase != .suspended else { return }
        schedule("change", after: changeDebounce) { [weak self] in self?.applyCalendarChange() }
    }

    private func applyCalendarChange() {
        guard started, !shuttingDown, phase != .suspended else { return }
        // A click is being recorded: look again once it is, rather than wait
        // for it on the main thread (the file stamps also move on a record).
        if response != nil {
            schedule("change", after: 0.25) { [weak self] in self?.applyCalendarChange() }
            return
        }
        if let lease {
            do {
                if try lease.executionIsStale() {
                    resegmentPending = true
                    evaluateSafePoint()
                }
            } catch {
                // The calendar is busy (another writer or Clear History). Try again shortly.
                schedule("change", after: max(1, changeDebounce)) { [weak self] in self?.applyCalendarChange() }
                publishStatus()
                return
            }
            // A changed Settings default (or block override) reaches the open
            // run for its next block. Only once the plan is known to stand or
            // the changed one has its safe point: saving a policy reconciles
            // the run first, under the plan and policy it has, and a change
            // first applied late (a block deleted, its start already passed)
            // would enter that block inside the save. A run handed off by the
            // safe point is not saved to.
            if let producer { alignStartPolicy(producer) }
        } else {
            switch phase {
            case .waitingForNextDay: following?.refresh()
            case .idle, .failed: attemptStart()
            case .deferred: break
            default: break
            }
        }
        publishStatus()
    }

    /// Applies a pending calendar change at the first safe point: never while
    /// an Ask waits for an answer, inside a Rest (until it ends, or the
    /// changed workday's end if earlier), or inside a block the run did not
    /// start. Elapsed blocks are never replayed: the next run records time
    /// from now. While Pause today waits to close the run, only a changed
    /// workday end inside a Rest is planned for.
    private func evaluateSafePoint() {
        guard resegmentPending, let lease, let producer else { return }
        // A close that is already due (its Rest's screen leaving, or its
        // wake queued by `handOffDue`) is not planned again: it completes at
        // the instant it was due. Re-planning here would read "now" at that
        // instant and could move the close to a later one.
        if let due = closesInFlight["safePoint"], wakes["safePoint"]?.id == due { return }
        let now = clock().wallTime
        // A plain journal read, not a proof qualification: the old run's own
        // reading can already be past the Rest's end, and a qualification
        // failing there revokes the proof its clean exit at that end needs
        // (and a failed clean exit would let the old plan act past it).
        let current = producer.state == .ready ? (try? lease.repository.loadSnapshot()).flatMap { snapshot in
            (try? M3NativeReceiptAuthority.audit(snapshot)).map { (snapshot, $0) }
        } : nil
        if let pauseEnd = pauseClosesAt {
            // Pause today is closing the run at its block's end, and nothing
            // else is planned for it, except in a Rest that the changed
            // workday ends inside: the paused run closes there, wherever
            // that end has been moved since. Its wakes stay held from the
            // pause; its owner refuses from that end. As without a pause, a
            // hand-over at the Rest's own end is dropped for it.
            guard let (snapshot, _) = current, M3NativeAskEpisode.current(snapshot)?.kind == .rest else { return }
            guard let workdayEnd = changedWorkdayEnd(at: now), workdayEnd < pauseEnd else {
                // Not inside it (any more): a close left at an earlier
                // workday end is dropped, and its refusal point goes back to
                // the pause's close. A hand-over's own wake stays as it was.
                if handoverAt == nil { cancelWake("safePoint") }
                if lease.owner.handoffAt != nil { lease.owner.handOff(at: pauseEnd) }
                return
            }
            handoverAt = nil
            if workdayEnd > now {
                schedule("safePoint", at: workdayEnd, closingRest: true) { [weak self] in
                    // Resume today while this close's screen is leaving
                    // lifts the pause, not the close: it is due, the owner
                    // already refuses the run, and it closes either way.
                    guard let self else { return }
                    if pauseClosesAt != nil { finishPause() } else { resegmentNow() }
                }
                lease.owner.handOff(at: workdayEnd, following: true)
            } else {
                // That end has already come: the paused run closes now.
                cancelWake("safePoint")
                finishPause()
            }
            return
        }
        cancelWake("safePoint")
        if let at = handoverAt {
            // Handed off: the switch happens at that instant, later only when
            // the Rest was extended before it; earlier only when the workday
            // was changed since to end inside the Rest, where the run closes
            // instead (the hand-over at the Rest's end is dropped for it).
            if now >= at { switchAtRestEnd(); return }
            let end = current.flatMap { restEnd($0.0, audit: $0.1) }
            if let end, let workdayEnd = changedWorkdayEnd(at: now), workdayEnd < end {
                handoverAt = nil
                closeAtWorkdayEnd(producer, workdayEnd, now: now)
            } else if let end, end > at {
                handOff(producer, at: end)
            } else {
                schedule("safePoint", at: at, closingRest: true) { [weak self] in self?.switchAtRestEnd() }
            }
            return
        }
        if deferredInResumeSkip(now: now) { return }
        guard let (snapshot, audit) = current else {
            // Not interactive (the screen is locked, say): the run reopens
            // now, and a block it never entered is still entered by policy.
            if let snapshot = try? lease.repository.loadSnapshot() { markBlockInProgress(snapshot, now: now) }
            resegmentNow()
            return
        }
        if (try? M3NativeAskEpisode.pending(snapshot))?.status == .awaitingDecision { return }
        if let skipped = try? M3NativeAskEpisode.skippedContinuation(snapshot), skipped.occurrenceEndsAt > now { return }
        if let current = M3NativeAskEpisode.current(snapshot), current.kind == .rest {
            let restEnd = restEnd(snapshot, audit: audit)
            if let workdayEnd = changedWorkdayEnd(at: now), workdayEnd < (restEnd ?? .distantFuture) {
                closeAtWorkdayEnd(producer, workdayEnd, now: now)
            } else if let restEnd {
                // The old plan never acts at the Rest's end: the run is handed
                // off there, and the Rest closes exactly at its end before the
                // changed plan takes over.
                handOff(producer, at: restEnd)
            }
            return
        }
        markBlockInProgress(snapshot, now: now)
        resegmentNow()
    }

    /// A planned block in progress that this run did not enter (its Ask was
    /// skipped or went unanswered) is entered by the next run through its
    /// own start policy: a changed plan, such as a new end for that Focus,
    /// asks again under Ask First and never starts it silently. A block
    /// Resume today skipped stays skipped, and so does the rest of a Rest the
    /// person ended early with Focus Now.
    private func markBlockInProgress(_ snapshot: M3DataSnapshot, now: Date) {
        guard let block = blockInProgress() else { return }
        // A block entered and left at the same instant has no interval, only
        // its retired point: it was entered all the same.
        let retired = (try? M3NativeReceiptAuthority.audit(snapshot))?.retiredPoints.values.map(\.original) ?? []
        let recorded = snapshot.actualIntervals + retired
        if endedEarly(block.occurrenceID, in: snapshot, recorded: recorded) {
            resumeSkips = block
            skippedByResume = block
            return
        }
        // Entered once means entered: a Focus left for Away (the screen
        // locked) continues as before, never asked again.
        guard !recorded.contains(where: { $0.plannedOccurrenceID == block.occurrenceID }),
              snapshot.plannedOccurrences.contains(where: { $0.occurrenceID == block.occurrenceID && $0.startsAt <= now }) else { return }
        reentersByPolicy = block.occurrenceID
    }

    /// Focus Now ended this Rest: a Focus outside the plan began inside it.
    private func endedEarly(_ id: UUID, in snapshot: M3DataSnapshot, recorded: [M3ActualInterval]) -> Bool {
        guard let rest = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }), rest.kind == .rest,
              recorded.contains(where: { $0.plannedOccurrenceID == id }) else { return false }
        return recorded.contains {
            $0.kind == .focus && $0.plannedOccurrenceID == nil && $0.startedAt >= rest.startsAt && $0.startedAt < rest.endsAt
        }
    }

    /// While the block Resume today skipped is still in progress in the
    /// changed plan, the idle run goes on and the change waits for that
    /// block's (changed) end: the block stays skipped, never entered.
    private func deferredInResumeSkip(now: Date) -> Bool {
        guard let skipped = skippedByResume else { return false }
        guard let block = blockInProgress(), block.occurrenceID == skipped.occurrenceID, now < block.endsAt else {
            skippedByResume = nil
            return false
        }
        skippedByResume = block
        schedule("safePoint", at: block.endsAt) { [weak self] in self?.evaluateSafePoint() }
        return true
    }

    /// The changed workday ends inside the Rest: the run closes there, never
    /// at the Rest's own, later end.
    private func closeAtWorkdayEnd(_ producer: M3NativeAskProducer, _ workdayEnd: Date, now: Date) {
        if workdayEnd > now {
            // From that end on the run's owner refuses every fresh command
            // but the clean exit and its wakes are held, so a close that is
            // observed late is not overtaken by the old plan's next block or
            // by a click on the Rest. Both follow the end when it is moved
            // again, earlier too. The close is scheduled first: handing off
            // reconciles, which comes straight back here.
            schedule("safePoint", at: workdayEnd, closingRest: true) { [weak self] in self?.resegmentNow() }
            producer.handOff(at: workdayEnd, following: true)
        } else {
            handOffDue(producer, at: workdayEnd)
        }
    }

    /// The end of the Rest in progress, with its extension.
    private func restEnd(_ snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority) -> Date? {
        guard let current = M3NativeAskEpisode.current(snapshot), current.kind == .rest else { return nil }
        return audit.context.active(snapshot)?.effectiveEndAt
            ?? current.plannedOccurrenceID.flatMap { occurrences[$0]?.endsAt }
    }

    /// The switch is scheduled before the run is handed off: handing off
    /// reconciles, which can come straight back here. At the Rest's end its
    /// screen goes first; the clean exit then records that same end.
    private func handOff(_ producer: M3NativeAskProducer, at end: Date) {
        handoverAt = end
        schedule("safePoint", at: end, closingRest: true) { [weak self] in self?.switchAtRestEnd() }
        producer.handOff(at: end)
    }

    /// The changed workday's end has already come inside the Rest: the close
    /// is due, whoever saw it first (a reconcile, a calendar change). The run
    /// is handed off at that end before anything else can run, so the old
    /// plan acts on nothing while the close waits for its wake: its own wake
    /// at the Rest's end, queued behind a busy main thread, would otherwise
    /// enter the old plan's next block. The close's wake counts as in flight
    /// from here (see `evaluateSafePoint`): the reconcile that handing off
    /// causes neither plans it again nor runs it in place, so the Rest's
    /// screen still leaves first and the close runs once.
    private func handOffDue(_ producer: M3NativeAskProducer, at end: Date) {
        handoverAt = end
        schedule("safePoint", at: end, closingRest: true) { [weak self] in self?.switchAtRestEnd() }
        closesInFlight["safePoint"] = wakes["safePoint"]?.id
        producer.handOff(at: end, following: true)
    }

    /// The open run's owner is at or past the instant it was handed off at:
    /// a close planned at the changed workday's end that is due but has not
    /// run yet (the executor's own `handoverAt` is set only once that close
    /// is seen due). As after a hand-over, nothing re-qualifies the run from
    /// here: a qualification that reads past the Rest's end revokes the
    /// proof the clean exit needs.
    private var handoffReached: Bool {
        lease?.owner.handoffAt.map { clock().wallTime >= $0 } ?? false
    }

    private func changedWorkdayEnd(at now: Date) -> Date? { workday(at: now)?.endAt }

    private func workday(at now: Date) -> WorkWindowMatch? {
        guard let configuration = store?.configuration,
              let anchor = configuration.workdayCalendar?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: anchor) else { return nil }
        return try? configuration.workWindow(on: WorkdayCalendar.date(at: now, in: zone), fallbackTimeZone: zone)
    }

    private func switchAtRestEnd() {
        guard resegmentPending, pauseClosesAt == nil, handoverAt != nil else { return }
        resegmentNow()
    }

    private func resegmentNow() {
        guard lease != nil else { resegmentPending = false; return }
        resegmentPending = false
        closeRunCleanly()
        closeDay(keepingHeadsUp: true)
        phase = .idle
        attemptStart()
        if let headsUp = headsUpPrompt,
           occurrences[headsUp.block.occurrenceID]?.startsAt != headsUp.block.startsAt {
            dismissPrompt(id: headsUp.id)
            headsUpPrompt = nil
            cancelWake("headsUp")
        }
    }

    private func schedulePoll() {
        guard let pollInterval, started, !shuttingDown else { return }
        pollStamp = currentStamp()
        schedule("poll", after: pollInterval) { [weak self] in
            guard let self else { return }
            let stamp = currentStamp()
            if stamp != pollStamp {
                calendarMayHaveChanged()
                // Today and the panel show a plan the CLI saved now, rather
                // than when their own copy is a minute old.
                store?.schedulePanelPlanRead()
            }
            if phase == .paused { recordPause() }
            schedulePoll()
        }
    }

    /// The calendar store's files, as their size and modification time.
    private func currentStamp() -> [String] {
        let base = scope.calendarDataRoot.appending(path: M3DataBootstrap.storeFilename).path
        return [base, base + "-wal"].map { path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return "" }
            return "\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        }
    }

    // MARK: Pause today

    private func pauseDidChange() {
        guard started, !shuttingDown, phase != .suspended else { publishStatus(); return }
        settleResponse()
        if remindersPause.isPausedToday { beginPause() } else { endPause() }
        publishStatus()
    }

    /// The block in progress continues to its planned end; then the run
    /// closes and nothing is shown or started for the rest of today.
    private func beginPause() {
        cancelWake("start")
        if case .deferred = phase { phase = .paused }
        guard let lease, let producer else { enterPaused(); return }
        let now = clock().wallTime
        var closesAt = now
        if let at = handoverAt ?? (handoffReached ? lease.owner.handoffAt : nil) {
            // Handed off: the run already acts on nothing from the Rest's end
            // (moved there when the Rest was extended), and its clean exit
            // closes the Rest exactly at that end. No proof qualification:
            // one read past that end revokes the proof the clean exit needs.
            // The same holds once a close planned at the changed workday's
            // end is due: the run closes now.
            closesAt = max(now, at)
        } else if producer.state == .ready, let snapshot = try? lease.owner.currentPublication().snapshot,
           (try? M3NativeAskEpisode.pending(snapshot))?.status != .awaitingDecision,
           let current = M3NativeAskEpisode.current(snapshot), current.kind != .idle,
           let audit = try? M3NativeReceiptAuthority.audit(snapshot) {
            let end = current.kind == .rest
                ? audit.context.active(snapshot)?.effectiveEndAt ?? current.plannedOccurrenceID.flatMap { occurrences[$0]?.endsAt }
                : current.plannedOccurrenceID.flatMap { occurrences[$0]?.endsAt }
            // At the block's exact end. The run's own wakes are held from now,
            // so it never reaches the next block; the clean exit closes the
            // block there even when this wake is observed late.
            if let end { closesAt = max(now, end) }
        }
        pauseClosesAt = closesAt
        dismissPrompts()
        pending = nil
        producer.holdWakes(from: now)
        if closesAt <= now { finishPause() } else {
            schedule("pause", at: closesAt, closingRest: true) { [weak self] in self?.finishPause() }
        }
    }

    private func finishPause() {
        guard let closesAt = pauseClosesAt else { return }
        closeRunCleanly()
        closeDay()
        pauseClosesAt = nil
        resegmentPending = false
        // The run closed its block there, however late this wake is.
        pauseBeganAt = min(closesAt, clock().wallTime)
        enterPaused()
        pauseBeganAt = nil
    }

    private func enterPaused() {
        handoverAt = nil
        following?.stop()
        following = nil
        cancelWake("start")
        phase = .paused
        scheduleMidnight()
        publishStatus()
    }

    /// Keeps the log of the paused time: Idle, or Away while the Mac is
    /// locked or asleep. No run is open meanwhile to record it. A change of
    /// presence counts from its own reading, however late it is delivered.
    private func recordPause(at instant: Date? = nil, reasons: [M3AwayReason]? = nil) {
        let now = instant ?? pauseBeganAt ?? clock().wallTime
        guard phase == .paused, let workday = workday(at: now), workday.startAt < workday.endAt else {
            remindersPause.log.end(at: now, quitting: shuttingDown)
            return
        }
        remindersPause.log.hold((reasons ?? presence.activeAwayReasons).isEmpty ? .idle : .away,
                                dayKey: workday.localDayKey,
                                workday: DateInterval(start: workday.startAt, end: workday.endAt), at: now)
    }

    /// Clear History keeps its cutoff in the calendar.
    private func removeClearedPauses() {
        guard !remindersPause.log.entries.isEmpty,
              let cutoff = (try? store?.scheduledExecutionRepository?.loadSnapshot())?
                .retentionState?.historyClearedBefore else { return }
        remindersPause.log.removeEnded(by: cutoff)
    }

    /// The pause lapses at the next local midnight of the plan's day zone.
    private func scheduleMidnight() {
        let now = clock().wallTime
        let dayZone = remindersPause.dayTimeZone()
        guard let next = try? WorkdayCalendar.day(after: WorkdayCalendar.date(at: now, in: dayZone)),
              let midnight = try? SelectedDayPlanTime.instant(on: next, minute: 0, in: dayZone) else { return }
        schedule("midnight", at: midnight) { [weak self] in
            guard let self, phase == .paused else { return }
            if remindersPause.isPausedToday { scheduleMidnight(); return }
            phase = .idle
            attemptStart()
        }
    }

    /// Resumed: the block in progress, if any, is skipped and execution
    /// resumes from the next block that has not started.
    private func endPause() {
        cancelWake("midnight")
        if pauseClosesAt != nil, let producer {
            // The run never closed: it simply continues.
            cancelWake("pause")
            pauseClosesAt = nil
            producer.holdWakes(from: nil)
            if resegmentPending { evaluateSafePoint() }
            return
        }
        guard phase == .paused || lease == nil else { return }
        resumeSkips = blockInProgress()
        skippedByResume = resumeSkips
        phase = .idle
        attemptStart()
    }

    /// The planned block in progress now, if any.
    private func blockInProgress() -> (occurrenceID: UUID, endsAt: Date)? {
        guard let snapshot = try? store?.scheduledExecutionRepository?.loadSnapshot() else { return nil }
        let now = clock().wallTime
        return snapshot.plannedOccurrences.first { $0.startsAt <= now && now < $0.endsAt }
            .map { ($0.occurrenceID, $0.endsAt) }
    }

    // MARK: Status

    private func performRecovery(_ action: ScheduleExecutionRecoveryAction) {
        settleResponse()
        switch action {
        case .resumeReminders:
            remindersPause.resumeToday()
        case .retry:
            if maintenanceHold {
                // Maintenance is still under way: only a closed run's failed
                // detach is retried. The next run opens when it resumes us.
                finishClosing()
                phase = .suspended
                publishStatus()
                return
            }
            if closingLease != nil {
                if finishClosing() {
                    phase = .idle
                    attemptStart()
                }
            } else if let producer, producer.state == .blocked {
                producer.retry()
                if producer.state == .blocked, let lease, let source = store?.scheduledExecutionRepository {
                    // The run cannot continue: keep its records, stop it, and open the day's next run.
                    let day = lease.day, generation = lease.generation
                    closeDay()
                    guard closingLease == nil else { publishStatus(); return }
                    try? M3IsolatedLegacyHandover.abandon(executor: executor, source: source, day: day,
                                                          generation: generation, at: clock().wallTime)
                    phase = .idle
                    attemptStart()
                }
            } else if let following {
                following.refresh()
            } else {
                closeDay()
                phase = .idle
                attemptStart()
            }
            publishStatus()
        case .finishSetup, .openSchedule:
            openDestination?(action)
        }
    }

    func publishStatus() {
        // The status reads the run's store, which the click's record holds
        // until it is written: it is published once the record is.
        if lease?.owner.writeInFlight == true { statusDeferred = true; return }
        statusDeferred = false
        statusSource.status = currentStatus()
        // A plain journal read: it never qualifies the run (see `alignStartPolicy`).
        let snapshot = executingRun.flatMap { _ in try? lease?.repository.loadSnapshot() }
        let block = snapshot.flatMap { blockInProgressForDisplay($0) }
        if store?.scheduledBlockInProgress != block { store?.scheduledBlockInProgress = block }
        let now = snapshot.map { runNow($0) }
        if store?.scheduledRunNow != now { store?.scheduledRunNow = now }
    }

    /// What the open run is in and asks, for Today. Only an Ask whose prompt
    /// can be answered now is included.
    private func runNow(_ snapshot: M3DataSnapshot) -> ScheduledRunNow {
        var asked: M3PendingPayload?
        if let pending, let payload = try? M3NativeAskEpisode.pending(snapshot),
           payload.generationID == pending.generationID, payload.status == .awaitingDecision {
            asked = payload
        }
        return .init(current: M3NativeAskEpisode.current(snapshot), pending: asked)
    }

    /// An action of Today's current status: the same commands as the prompt's
    /// buttons, the menu bar's presentation switch and the break screen's
    /// Focus button. One made for an earlier state does nothing.
    func perform(_ action: M3TodayCurrentAction) {
        guard response == nil, !closingRun, !shuttingDown else { return }
        switch action.intent {
        case .startPending, .skipPending:
            guard let pending, let asked = action.token.pending, asked.generationID == pending.generationID,
                  asked.occurrenceID == pending.occurrenceID, asked.revision == pending.revision else { return }
            // Answered here, the card leaves now, not once the record is written.
            if let askPromptID { dismissPrompt(id: askPromptID) }
            respond(action.intent == .startPending ? .start(pending) : .skip(pending))
        case .onScreenRest, .offScreenRest:
            let target: ScheduledRestPresentationMode = action.intent == .onScreenRest ? .onScreen : .offScreen
            guard let mode = restPresentation.restPresentationMode, mode != target else { return }
            restPresentation.toggleRestPresentation()
        case .focusNow:
            guard handoverAt == nil, !handoffReached, let producer,
                  let controls = try? producer.askRestControls(),
                  controls.token.executionID == action.token.executionID else { return }
            // A refusal is shown by the status, as after the break screen's button.
            try? producer.restAction(.focusNow(token: controls.token))
            publishStatus()
        case .restNow, .endTemporary, .hidePending:
            break
        }
    }

    /// The Focus or Rest the open run is in, for the menu bar and Today.
    /// Nothing once the run is closing, handed over or no longer acting.
    private func blockInProgressForDisplay(_ snapshot: M3DataSnapshot) -> ScheduledBlockInProgress? {
        guard let current = M3NativeAskEpisode.current(snapshot),
              current.kind == .focus || current.kind == .rest,
              let audit = try? M3NativeReceiptAuthority.audit(snapshot),
              let boundary = (try? M3NativeAskEpisode.executionBoundary(snapshot, context: audit.context)) ?? nil
        else { return nil }
        let start = min(current.plannedOccurrenceID.flatMap { occurrences[$0]?.startsAt } ?? current.startedAt,
                        current.startedAt)
        func kind(_ plan: M3PlanKind) -> ScheduledBlockInProgress.Kind { plan == .focus ? .focus : .rest }
        let currentKind = current.kind == .focus ? ScheduledBlockInProgress.Kind.focus : .rest
        var end = boundary
        if let pauseEnd = pauseClosesAt { end = min(end, max(start, pauseEnd)) }
        if let at = handoverAt { end = min(end, max(start, at)) }
        // The next block is asked and waits for an answer: this block keeps
        // running until then (a plan edit waits for the answer too), and its
        // boundary is only the fallback for no answer at all. Show it at its
        // own end with the asked block next while that block can still start.
        // Unanswered after that (the Ask stays in the journal), the block runs
        // on to the next planned Focus of this workday, where the executor
        // closes it; Rests in between are missed. A plan edit then applies
        // there, so only the old plan's next block is not announced.
        if pauseClosesAt == nil, handoverAt == nil,
           let asked = (try? M3NativeAskEpisode.pending(snapshot)).flatMap({ $0 }),
           asked.status == .awaitingDecision, let details = asked.askFirst {
            let workdayEnd = current.workdaySnapshot?.endsAt
            let nextFocus = occurrences.values
                .filter { o in o.kind == .focus && o.startsAt >= details.occurrenceEndsAt && workdayEnd.map { o.startsAt < $0 } ?? true }
                .min { $0.startsAt < $1.startsAt }
            let afterAsk = ScheduledBlockInProgress.AfterAsk(
                until: details.occurrenceEndsAt,
                endsAt: max(start, nextFocus?.startsAt ?? workdayEnd ?? end),
                next: resegmentPending ? nil : nextFocus.map { .init(kind: .focus, duration: $0.endsAt.timeIntervalSince($0.startsAt)) })
            guard clock().wallTime < details.occurrenceEndsAt else {
                return .init(kind: currentKind, startsAt: start, endsAt: afterAsk.endsAt, next: afterAsk.next)
            }
            return .init(kind: currentKind, startsAt: start, endsAt: max(start, min(end, details.occurrenceStartsAt)),
                         next: .init(kind: kind(details.targetKind),
                                     duration: details.occurrenceEndsAt.timeIntervalSince(details.occurrenceStartsAt)),
                         afterAsk: afterAsk)
        }
        // Pausing or a changed plan closes this run at its end: what the old
        // plan has next is not what happens then.
        guard pauseClosesAt == nil, handoverAt == nil, !resegmentPending else {
            return .init(kind: currentKind, startsAt: start, endsAt: end)
        }
        // The planned block in progress at the end (an extended Rest can end
        // inside the next block).
        let next = occurrences.values
            .filter { $0.occurrenceID != current.plannedOccurrenceID && $0.startsAt <= end.addingTimeInterval(1) && end < $0.endsAt }
            .min { $0.startsAt < $1.startsAt }
            .map { ScheduledBlockInProgress.Next(kind: kind($0.kind), duration: $0.endsAt.timeIntervalSince(max(end, $0.startsAt))) }
        return .init(kind: currentKind, startsAt: start, endsAt: end, next: next)
    }

    private func currentStatus() -> ScheduleExecutionStatus {
        guard let store else { return .couldNotRun(reason: "The calendar is not open.") }
        guard store.onboardingProgress.isCompleted else { return .setupNotFinished }
        if closingLease != nil { return .blocked(reason: failure) }
        if remindersPause.isPausedToday || phase == .paused || pauseClosesAt != nil { return .remindersPausedToday }
        switch phase {
        case .idle, .suspended:
            return .running
        case .paused:
            return .remindersPausedToday
        case .stopped:
            return .couldNotRun(reason: "Gentle Loop is quitting.")
        case let .failed(reason):
            return .couldNotRun(reason: reason)
        case .deferred:
            return presence.observationPresence == .active ? .running : .waitingForActiveDisplay
        case .waitingForNextDay:
            if let failure, following?.lastError != nil { return .blocked(reason: failure) }
            return .waitingForNextWorkday(startsAt: nextWorkdayStart())
        case .running:
            switch producer?.state {
            case .ready?:
                return todayHasBlocks() ? .running : .noPlanToday
            case .noninteractive?: return .waitingForActiveDisplay
            case .needsCoverage?: return .waitingForNextWorkday(startsAt: nextWorkdayStart())
            case .blocked?: return .blocked(reason: nil)
            case .stopped?, nil: return .couldNotRun(reason: failure ?? "Today's reminders stopped.")
            }
        }
    }

    private func todayHasBlocks() -> Bool {
        let now = clock().wallTime
        let key = WorkdayCalendar.date(at: now, in: zone).storageKey
        return occurrences.values.contains { $0.dateKey == key }
    }

    private func nextWorkdayStart() -> Date? {
        guard let configuration = store?.configuration,
              let anchor = configuration.workdayCalendar?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: anchor) else { return nil }
        let now = clock().wallTime
        var date = WorkdayCalendar.date(at: now, in: zone)
        for _ in 0..<14 {
            if let window = try? configuration.workWindow(on: date, fallbackTimeZone: zone), window.startAt > now {
                return window.startAt
            }
            guard let next = try? WorkdayCalendar.day(after: date) else { return nil }
            date = next
        }
        return nil
    }

    // MARK: History

    /// The run being carried on now, for History: open, not closing, not past
    /// a handoff, and its producer still acting on it. A blocked producer has
    /// cancelled its wakes and a run waiting for its detach to be retried has
    /// none, so neither is carried on. In memory only.
    /// Whether a run of the calendar is open, or closed but its store not yet detached.
    var holdsCalendarRun: Bool { lease != nil || closingLease != nil }

    var executingRun: M3ScheduledExecutingRun? {
        guard phase == .running, closingLease == nil, let lease, let producer else { return nil }
        switch producer.state {
        case .ready, .noninteractive: break
        case .needsCoverage, .blocked, .stopped: return nil
        }
        if let handoverAt, clock().wallTime >= handoverAt { return nil }
        let ends = [pauseClosesAt, handoverAt].compactMap { $0 }.min()
        return .init(run: .init(key: lease.day, generation: lease.generation), endsBy: ends)
    }

    // MARK: Wakes

    /// A wake at a planned instant (a block's end, a Rest's end, a deferred
    /// start) is a boundary wake: it must not be late.
    ///
    /// A wake that closes the run at the end of the Rest on screen dismisses
    /// that screen first and lets the run loop turn once, so the cover leaves
    /// on time and the record follows. The wake stays registered through
    /// that turn: cancelled or replaced meanwhile (a shutdown, maintenance, a
    /// closed run, a pause that ended), it does not act. A reconcile during
    /// the turn does not replace it (see `evaluateSafePoint`), and the Rest's
    /// screen stays down until the close is settled either way.
    private func schedule(_ name: String, at deadline: Date, closingRest: Bool = false,
                          _ action: @escaping @MainActor () -> Void) {
        schedule(name, after: max(0, deadline.timeIntervalSince(clock().wallTime)), boundary: true,
                 closingRest: closingRest, action)
    }

    private func schedule(_ name: String, after delay: TimeInterval, boundary: Bool = false,
                          closingRest: Bool = false, _ action: @escaping @MainActor () -> Void) {
        cancelWake(name)
        let id = UUID()
        let fire: @MainActor () async -> Void = { [weak self] in
            guard let self, wakes[name]?.id == id else { return }
            // The poll only compares file stamps, a heads-up only leaves the
            // screen and a calendar change looks again later (see
            // `applyCalendarChange`); every other wake acts on the run.
            if !["poll", "headsUp", "change"].contains(name) { settleResponse() }
            guard closingRest, let closing = producer else {
                wakes[name] = nil
                action()
                return
            }
            closesInFlight[name] = id
            await closing.dismissBreakBeforeClose()
            if closesInFlight[name] == id { closesInFlight[name] = nil }
            // Whether the close ran, did nothing, or was cancelled: a Rest
            // the run still has in progress gets its screen back.
            defer { closing.closeSettled() }
            guard wakes[name]?.id == id else { return }
            wakes[name] = nil
            action()
        }
        let handle = boundary ? scheduler.scheduleBoundary(after: delay, action: fire)
            : scheduler.schedule(after: delay, action: fire)
        wakes[name] = (id, handle)
    }

    /// Wakes whose close is due, by wake id: the Rest's screen is leaving,
    /// or the wake was queued for a close that was already due.
    private var closesInFlight: [String: UUID] = [:]

    private func cancelWake(_ name: String) {
        wakes.removeValue(forKey: name)?.handle.cancel()
    }

    private func cancelAllWakes() {
        for wake in wakes.values { wake.handle.cancel() }
        wakes = [:]
    }

    #if DEBUG
    var phaseForTesting: Phase { phase }
    var leaseForTesting: M3IsolatedLegacyHandover? { lease }
    var producerForTesting: M3NativeAskProducer? { producer }
    var closingLeaseForTesting: M3IsolatedLegacyHandover? { closingLease }
    var pendingWakeNamesForTesting: Set<String> { Set(wakes.keys) }
    #endif
}
