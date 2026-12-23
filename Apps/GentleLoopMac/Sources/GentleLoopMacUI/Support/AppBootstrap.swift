import Foundation

import GentleLoopCore
import GentleLoopDesign

@MainActor
public struct AppBootstrap {
    public let store: GentleLoopAppStore
    public let host: UIFixtureHost?
    public let appearance: FixtureAppearance
    public let accessibility: FixtureAccessibilityOptions
    public let reminderOccurrenceStore:
        (any SelectedDayPlanReminderOccurrenceStoring)?
    public let migrationReport: M3DataMigrationReport?

    public init(
        store: GentleLoopAppStore,
        host: UIFixtureHost?,
        appearance: FixtureAppearance,
        accessibility: FixtureAccessibilityOptions,
        reminderOccurrenceStore:
            (any SelectedDayPlanReminderOccurrenceStoring)? = nil,
        migrationReport: M3DataMigrationReport? = nil
    ) {
        self.store = store
        self.host = host
        self.appearance = appearance
        self.accessibility = accessibility
        self.reminderOccurrenceStore = reminderOccurrenceStore
        self.migrationReport = migrationReport
    }

    public static func make(
        configuration: AppLaunchConfiguration,
        liveClock: @escaping () -> ClockReading,
        liveTimeZone: TimeZone,
        liveDataStoreURL: URL? = nil,
        liveDeadlinePresence: @escaping () -> IntentDeadlinePresence = {
            .active
        },
        liveObservationPresence: @escaping () -> ObservationPresence = {
            .active
        },
        liveSystemIdleDuration: @escaping () -> TimeInterval? = {
            0
        },
        liveProtectionInputs:
            @escaping () -> InterruptionProtectionInputs = {
                InterruptionProtectionInputs(
                    frontmostBundleIdentifier: nil,
                    conditionalContext: nil
                )
            },
        liveProtectionApplications:
            @escaping () -> [ProtectionApplicationDescriptor] = {
                []
            },
        liveScheduleNotificationScheduler:
            (any ScheduleNotificationScheduling)? = nil,
        liveRuntimeScheduler: (any RuntimeWakeScheduling)? = nil,
        liveLaunchAtLoginManager:
            any LaunchAtLoginManaging =
                SystemLaunchAtLoginManager(),
        liveIconPreference: GentleLoopIconPreference? = nil,
        liveRemindersPause: RemindersPausedTodayStore? = nil,
        makeID: @escaping () -> UUID
    ) throws -> AppBootstrap {
        switch configuration {
        case .live:
            return try makeLive(
                iconPreference: liveIconPreference,
                clock: liveClock,
                timeZone: liveTimeZone,
                dataStoreURL: liveDataStoreURL,
                deadlinePresence: liveDeadlinePresence,
                observationPresence: liveObservationPresence,
                systemIdleDuration: liveSystemIdleDuration,
                protectionInputs: liveProtectionInputs,
                protectionApplications: liveProtectionApplications,
                scheduleNotificationScheduler:
                    liveScheduleNotificationScheduler,
                runtimeScheduler: liveRuntimeScheduler,
                launchAtLoginManager: LaunchAtLogin.live(liveLaunchAtLoginManager),
                remindersPause: liveRemindersPause,
                makeID: makeID
            )
        case let .uiTest(configuration):
            #if DEBUG
            let fixture = try FoundationFixtureFactory.make(configuration)
            let dataStoreURL = try FixtureStoreRoot.prepare(
                configuration.temporaryStoreURL
            )
            guard let timeZone = TimeZone(
                identifier: configuration.timeZoneIdentifier
            ) else {
                throw UITestConfigurationError.invalidValue(
                    configuration.timeZoneIdentifier
                )
            }
            var fixtureSessionState = fixture.sessionState
            if
                let intent = fixtureSessionState.activeIntent,
                intent.authoritativeRemainingDuration(
                    at: configuration.clockReading
                ) == 0
            {
                fixtureSessionState = SessionReducer.reduce(
                    fixtureSessionState,
                    command: SessionCommand(
                        id: makeID(),
                        clock: configuration.clockReading,
                        action: .reconcileDeadline(
                            presence:
                                configuration.lifecycle.deadlinePresence
                        )
                    )
                ).state
            }
            let selectedDayPlanRootURL = dataStoreURL.appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            )
            let configurationStore = FileGentleLoopConfigurationStore(
                url: dataStoreURL.appending(
                    path: "configuration-v1.json",
                    directoryHint: .notDirectory
                ),
                planAuthorityRootURL: selectedDayPlanRootURL
            )
            let appConfiguration: GentleLoopConfiguration
            if let saved = try configurationStore.load() {
                appConfiguration = saved
            } else {
                let fresh = fixtureConfiguration(for: configuration.host)
                try configurationStore.save(fresh)
                appConfiguration = fresh
            }
            let launchAtLoginManager =
                VolatileLaunchAtLoginManager()
            let onboardingProgress =
                configuration.host == .onboarding
                    ? OnboardingProgress.fresh(
                        configuration: appConfiguration,
                        launchAtLoginEnabled: false
                    )
                    : OnboardingProgress.completed(
                        configuration: appConfiguration,
                        launchAtLoginEnabled: false
                    )
            let fixturePlanSeeder = PlanCommandService(
                store: FileSelectedDayPlanStore(
                    rootURL: selectedDayPlanRootURL
                ),
                workdayProvider:
                    ConfigurationSelectedDayPlanWorkdayProvider(
                        configurationStore: configurationStore
                    )
            )
            if configuration.host == .schedule {
                try seedScheduleFixtureIfNeeded(
                    service: fixturePlanSeeder,
                    rootURL: selectedDayPlanRootURL,
                    at: configuration.clockReading.wallTime,
                    timeZone: timeZone,
                    fixture: configuration.fixture
                )
            }
            let planCommandService = PlanCommandService(
                store: FileSelectedDayPlanStore(
                    rootURL: selectedDayPlanRootURL
                ),
                workdayProvider:
                    ConfigurationSelectedDayPlanWorkdayProvider(
                        configurationStore: configurationStore
                    ),
                editPolicy: SelectedDayPlanEditPolicy(
                    now: { configuration.clockReading.wallTime },
                    timeZone: timeZone
                )
            )
            let store = GentleLoopAppStore(
                sessionState: fixtureSessionState,
                timeline: fixture.timeline,
                timeZone: timeZone,
                isPreview: true,
                dataStoreURL: dataStoreURL,
                clock: { configuration.clockReading },
                deadlinePresence: {
                    configuration.lifecycle.deadlinePresence
                },
                observationPresence: {
                    configuration.lifecycle.observationPresence
                },
                configuration: appConfiguration,
                configurationStore: configurationStore,
                planCommandService: planCommandService,
                onboardingProgress: onboardingProgress,
                launchAtLoginManager: launchAtLoginManager,
                breakPresentationIntentID:
                    configuration.host == .breakPresentation
                        ? fixtureSessionState.activeIntent?.id
                        : nil,
                // Fixtures never read or write the real icon preference.
                iconPreference: .volatile(),
                makeID: makeID
            )
            return AppBootstrap(
                store: store,
                host: configuration.host,
                appearance: configuration.appearance,
                accessibility: configuration.accessibility
            )
            #else
            throw UITestConfigurationError.fixturesUnavailable
            #endif
        }
    }

    private static func makeLive(
        iconPreference: GentleLoopIconPreference?,
        clock: @escaping () -> ClockReading,
        timeZone: TimeZone,
        dataStoreURL: URL?,
        deadlinePresence: @escaping () -> IntentDeadlinePresence,
        observationPresence: @escaping () -> ObservationPresence,
        systemIdleDuration: @escaping () -> TimeInterval?,
        protectionInputs:
            @escaping () -> InterruptionProtectionInputs,
        protectionApplications:
            @escaping () -> [ProtectionApplicationDescriptor],
        scheduleNotificationScheduler:
            (any ScheduleNotificationScheduling)?,
        runtimeScheduler: (any RuntimeWakeScheduling)?,
        launchAtLoginManager: any LaunchAtLoginManaging,
        remindersPause: RemindersPausedTodayStore?,
        makeID: @escaping () -> UUID
    ) throws -> AppBootstrap {
        var admission = try dataStoreURL.flatMap { try StorageRootAdmission.join(at: $0, role: .application) }
        var openingRepository: CoreDataM3DataRepository?
        var published = false
        defer {
            if !published {
                try? openingRepository?.shutdown()
                try? admission?.close()
            }
        }
        if let creating = admission, creating.isCreating {
            try M3RetentionCopyRegistry.createProductionFresh(admission: creating)
        }
        if let pending = admission, pending.pendingOperationID != nil {
            // History recovery precedes reset cleanup, session recovery and
            // every usable adapter. CLI remains an ordinary pending-refused peer.
            let recovered: CoreDataM3DataRepository
            if pending.pendingHistory != nil {
                guard try pending.historyCatalogIdentity() != nil else { throw StorageRootAdmissionError.pending }
                recovered = try M3HistoryRetention.openManaged(
                    ownership: M3ProductionHistoryOwnership(admission: pending), admission: pending)
            } else {
                recovered = try CoreDataM3DataRepository.resumeManagedRootProtocol(
                    storeURL: pending.rootURL.appending(path: M3DataBootstrap.storeFilename), admission: pending)
            }
            admission = recovered.rootAdmission
            try recovered.shutdown()
        }
        let launchReading = clock()
        if !ResetRecoveryCoordinator.isPending(in: dataStoreURL) {
            // A process can stop after committing the reset marker but before
            // purging a previously staged plan directory. The stage is never
            // read as live plan data, so retry its cleanup on later launches.
            try ResetRecoveryCoordinator.discardResetSelectedDayPlans(
                in: dataStoreURL, admission: admission
            )
        }
        let resetRecoveryPending =
            try ResetRecoveryCoordinator.resumeIfNeeded(
                in: dataStoreURL,
                at: launchReading,
                timeZoneIdentifier: timeZone.identifier,
                launchAtLoginManager: launchAtLoginManager,
                admission: admission
            )
        let now = launchReading.wallTime
        let timeline = try TodayTimelineSeedFactory.empty(
            at: now,
            timeZone: timeZone
        )
        let initialState = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let m3Repository: CoreDataM3DataRepository?
        let migrationReport: M3DataMigrationReport?
        if let dataStoreURL {
            let opened = try M3DataBootstrap.open(
                dataRootURL: dataStoreURL,
                now: launchReading.wallTime,
                fallbackTimeZone: timeZone,
                makeID: makeID, admission: admission
            )
            openingRepository = opened.repository
            m3Repository = opened.repository
            migrationReport = opened.migration
        } else {
            m3Repository = nil
            migrationReport = nil
        }
        let configurationStore:
            (any GentleLoopConfigurationStoring)?
        let appConfiguration: GentleLoopConfiguration
        if let m3Repository {
            let store = M3GentleLoopConfigurationStore(
                repository: m3Repository, observationClock: { clock().wallTime }, timeZone: timeZone
            )
            if let saved = try store.load() {
                appConfiguration = saved
            } else {
                let fresh = GentleLoopConfiguration.fresh(
                    makeID: UUID.init
                )
                let progress = OnboardingProgress.fresh(
                    configuration: fresh,
                    launchAtLoginEnabled: launchAtLoginManager.isEnabled
                )
                let snapshot = try m3Repository.loadSnapshot()
                let deviceID = makeID()
                try m3Repository.install(M3DataSnapshot(
                    plannedOccurrences: snapshot.plannedOccurrences,
                    actualIntervals: snapshot.actualIntervals,
                    runtime: M3RuntimeState(
                        deviceID: deviceID,
                        configuration: try JSONEncoder().encode(fresh),
                        session: nil,
                        onboarding: try JSONEncoder().encode(progress),
                        activeExecutionID: nil
                    ),
                    quarantine: snapshot.quarantine,
                    planDocuments: snapshot.planDocuments,
                    reminderDocuments: snapshot.reminderDocuments,
                    actionReceipts: snapshot.actionReceipts,
                    lifecycleIntervals: snapshot.lifecycleIntervals,
                    actionEvents: snapshot.actionEvents,
                    deviceIdentities: snapshot.deviceIdentities + [
                        M3DeviceIdentity(
                            deviceID: deviceID,
                            createdAt: launchReading.wallTime
                        )
                    ],
                    retentionState: snapshot.retentionState,
                    planProposals: snapshot.planProposals
                ))
                appConfiguration = fresh
            }
            configurationStore = store
        } else {
            configurationStore = nil
            appConfiguration = GentleLoopConfiguration.fresh(
                makeID: UUID.init
            )
        }
        let onboardingProgressStore:
            (any OnboardingProgressStoring)?
        let onboardingProgress: OnboardingProgress
        if let m3Repository {
            let store = M3OnboardingProgressStore(
                repository: m3Repository
            )
            if let saved = try store.load() {
                onboardingProgress = saved
            } else {
                let fresh = OnboardingProgress.fresh(
                    configuration: appConfiguration,
                    launchAtLoginEnabled:
                        launchAtLoginManager.isEnabled
                )
                try store.save(fresh)
                onboardingProgress = fresh
            }
            onboardingProgressStore = store
        } else {
            onboardingProgressStore = nil
            onboardingProgress = OnboardingProgress.fresh(
                configuration: appConfiguration,
                launchAtLoginEnabled: launchAtLoginManager.isEnabled
            )
        }
        let persistence: SessionPersistenceCoordinator?
        if let m3Repository {
            persistence = try SessionPersistenceCoordinator.open(
                fileStore: try M3SessionSnapshotStore(
                    repository: m3Repository
                ),
                initialState: initialState,
                launchReading: launchReading,
                timeZoneIdentifier: timeZone.identifier,
                makeID: makeID
            )
        } else {
            persistence = nil
        }
        #if DEBUG
        let diagnostics: LocalDiagnostics? = nil
        #else
        let diagnostics = dataStoreURL.map {
            LocalDiagnostics(
                storage: FileLocalDiagnosticsStorage(
                    url: $0.appending(
                        path: "diagnostics-v1.json",
                        directoryHint: .notDirectory
                    ), admission: admission
                ),
                now: Date.init
            )
        }
        #endif
        let planCommandServiceFactory:
            (@MainActor (PlanTimeZoneResolution) -> PlanCommandService)?
        let launchPlanCommandService: PlanCommandService?
        let launchPlanTimeZones: PlanTimeZoneResolution?
        if let m3Repository, let configurationStore {
            let factory = Self.livePlanCommandServiceFactory(repository: m3Repository,
                configurationStore: configurationStore, clock: clock, fallbackTimeZone: timeZone)
            planCommandServiceFactory = factory
            launchPlanTimeZones = try? FutureWorkdayService(
                repository: m3Repository, clock: { clock().wallTime }, timeZone: timeZone
            ).planTimeZones()
            launchPlanCommandService = launchPlanTimeZones.map(factory)
        } else {
            planCommandServiceFactory = nil
            launchPlanTimeZones = nil
            launchPlanCommandService = nil
        }
        let store = GentleLoopAppStore(
            sessionState: persistence?.launchState ?? initialState,
            sessionPersistence: persistence,
            timeline: timeline,
            timeZone: timeZone,
            isPreview: false,
            dataStoreURL: dataStoreURL,
            clock: clock,
            deadlinePresence: deadlinePresence,
            observationPresence: observationPresence,
            systemIdleDuration: systemIdleDuration,
            protectionInputs: protectionInputs,
            protectionApplications: protectionApplications,
            configuration: appConfiguration,
            configurationStore: configurationStore,
            planCommandService: launchPlanCommandService,
            planTimeZoneResolution: launchPlanTimeZones,
            planCommandServiceFactory: planCommandServiceFactory,
            onboardingProgress: onboardingProgress,
            onboardingProgressStore: onboardingProgressStore,
            launchAtLoginManager: launchAtLoginManager,
            scheduleNotificationScheduler:
                scheduleNotificationScheduler,
            runtimeScheduler: runtimeScheduler,
            resetRecoveryPending: resetRecoveryPending,
            diagnostics: diagnostics,
            m3Repository: m3Repository,
            iconPreference: iconPreference,
            // Ordinary live launches keep the device-local choice; a Debug
            // acceptance root gets a volatile one, and tests inject their own.
            remindersPause: remindersPause ?? .live(now: { clock().wallTime }),
            makeID: makeID
        )
        published = true
        return AppBootstrap(
            store: store,
            host: nil,
            appearance: .system,
            accessibility: .standard,
            reminderOccurrenceStore: m3Repository.map {
                M3SelectedDayPlanReminderOccurrenceStore(repository: $0)
            },
            migrationReport: migrationReport
        )
    }

    static func livePlanCommandServiceFactory(
        repository: CoreDataM3DataRepository,
        configurationStore: any GentleLoopConfigurationStoring,
        clock: @escaping () -> ClockReading,
        fallbackTimeZone: TimeZone
    ) -> @MainActor (PlanTimeZoneResolution) -> PlanCommandService {
        { zones in
            livePlanCommandService(repository: repository, configurationStore: configurationStore,
                                   clock: clock, zones: zones, fallbackTimeZone: fallbackTimeZone)
        }
    }

    /// Plan authority for one zone resolution. Mixed historical anchors stay
    /// readable in the display zone; the read-only policy and the store guard
    /// refuse every write. Launch passes the stored resolution; the app store
    /// passes the one a successful Reset committed.
    static func livePlanCommandService(
        repository: CoreDataM3DataRepository,
        configurationStore: any GentleLoopConfigurationStoring,
        clock: @escaping () -> ClockReading,
        zones: PlanTimeZoneResolution,
        fallbackTimeZone: TimeZone
    ) -> PlanCommandService {
        let zone = zones.writeTimeZone ?? zones.displayTimeZone
        return PlanCommandService(
            store: M3SelectedDayPlanStore(
                repository: repository,
                timeZone: zone,
                observationClock: { clock().wallTime },
                fallbackTimeZone: fallbackTimeZone
            ),
            workdayProvider:
                ConfigurationSelectedDayPlanWorkdayProvider(
                    configurationStore: configurationStore
                ),
            editPolicy: zones.writeTimeZone == nil
                ? .readOnly(now: { clock().wallTime }, timeZoneIdentifier: zone.identifier)
                : .unstarted(now: { clock().wallTime }, timeZoneIdentifier: zone.identifier)
        )
    }

    private static func fixtureConfiguration(for host: UIFixtureHost)
        -> GentleLoopConfiguration
    {
        var nextIdentifier = 1
        var configuration = GentleLoopConfiguration.fresh {
            defer {
                nextIdentifier += 1
            }
            return UUID(
                uuidString: String(
                    format:
                        "00000000-0000-0000-0000-%012d",
                    nextIdentifier
                )
            )!
        }
        guard host == .schedule else {
            return configuration
        }
        configuration.workdayRules = configuration.workdayRules.map { rule in
            WorkdayRule(
                id: rule.id,
                revision: rule.revision + 1,
                weekday: rule.weekday,
                enabled: rule.weekday != .saturday,
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 20, minute: 0)
            )
        }
        return configuration
    }

    private static func seedScheduleFixtureIfNeeded(
        service: PlanCommandService,
        rootURL: URL,
        at date: Date,
        timeZone: TimeZone,
        fixture: UIFixtureName
    ) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let selectedDay = SelectedDayPlanDate(
            year: components.year!,
            month: components.month!,
            day: components.day!
        )
        let primaryURL = rootURL.appending(
            path: "selected-day-\(selectedDay.storageKey).json",
            directoryHint: .notDirectory
        )
        let backupURL = rootURL.appending(
            path: "selected-day-\(selectedDay.storageKey).backup.json",
            directoryHint: .notDirectory
        )
        guard !FileManager.default.fileExists(atPath: primaryURL.path),
              !FileManager.default.fileExists(atPath: backupURL.path)
        else {
            return
        }
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let blocks: [SelectedDayPlanBlock]
        switch fixture {
        case .focusAfternoon:
            blocks = [
                SelectedDayPlanBlock(
                    id: UUID(), kind: .focus,
                    startMinute: 10 * 60, endMinute: 10 * 60 + 15,
                    note: "Fixture focus"
                ),
                SelectedDayPlanBlock(
                    id: UUID(), kind: .rest,
                    startMinute: 13 * 60, endMinute: 13 * 60 + 3,
                    note: "Dense rest"
                ),
                SelectedDayPlanBlock(
                    id: UUID(), kind: .focus,
                    startMinute: 13 * 60 + 3, endMinute: 13 * 60 + 6,
                    note: "Dense focus"
                ),
                SelectedDayPlanBlock(
                    id: UUID(), kind: .rest,
                    startMinute: 13 * 60 + 6, endMinute: 13 * 60 + 9,
                    note: "Dense rest two"
                ),
            ]
        case .restAfternoon:
            // A deterministic empty Schedule canvas is useful for exercising
            // creation without the ordinary/dense fixture's occupied blocks.
            blocks = []
        case .reminderTransition:
            // The fixture clock is 13:55 UTC. This creates a real selected-day
            // Focus→Rest transition whose heads-up is visible immediately and
            // whose action prompt/final reminder can be driven deterministically.
            blocks = [
                SelectedDayPlanBlock(
                    id: UUID(), kind: .focus,
                    startMinute: 13 * 60, endMinute: 14 * 60,
                    note: "Reminder fixture Focus"
                ),
                SelectedDayPlanBlock(
                    id: UUID(), kind: .rest,
                    startMinute: 14 * 60, endMinute: 14 * 60 + 15,
                    note: "Reminder fixture Rest"
                ),
                SelectedDayPlanBlock(
                    id: UUID(), kind: .focus,
                    startMinute: 14 * 60 + 15, endMinute: 15 * 60,
                    note: "Protected Focus anchor"
                ),
            ]
        }
        guard !blocks.isEmpty else { return }
        _ = try service.save(
            blocks: blocks,
            for: selectedDay,
            expectedRevision: 0,
            within: workday
        )
    }
}
