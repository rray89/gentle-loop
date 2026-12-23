import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Gentle Loop configuration")
struct GentleLoopConfigurationTests {
    @Test("Normal launch offers onboarding before opening Schedule")
    func appLaunchDestinationSeparatesOrdinaryAndFixtureRoutes() {
        #expect(AppPresentationPolicy.normalOnboardingAvailable)
        #expect(
            AppPresentationPolicy.mainWindowLaunchBehavior(
                isOnboardingComplete: false,
                fixtureHost: nil
            ) == .suppressed
        )
        #expect(
            AppPresentationPolicy.mainWindowLaunchBehavior(
                isOnboardingComplete: true,
                fixtureHost: nil
            ) == .presented
        )
        #expect(
            AppPresentationPolicy.mainWindowInitialDestination(
                fixtureHost: nil
            ) == .schedule
        )
        #expect(
            AppPresentationPolicy.window(for: .openOnboarding) == .onboarding
        )
    }

    @Test("Explicit fixture hosts keep their presentation behavior")
    func fixtureLaunchBehaviorRemainsAvailable() {
        #expect(
            AppPresentationPolicy.mainWindowLaunchBehavior(
                isOnboardingComplete: false,
                fixtureHost: .schedule
            ) == .presented
        )
        #expect(
            AppPresentationPolicy.mainWindowInitialDestination(
                fixtureHost: .schedule
            ) == .schedule
        )
        #expect(
            AppPresentationPolicy.mainWindowLaunchBehavior(
                isOnboardingComplete: false,
                fixtureHost: .onboarding
            ) == .suppressed
        )
        #expect(
            AppPresentationPolicy.mainWindowInitialDestination(
                fixtureHost: .onboarding
            ) == .today
        )
    }

    @Test("Schedule edits survive navigation away and back")
    @MainActor
    func scheduleEditsSurviveNavigation() {
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        var navigation = TodayWindowNavigationState(
            configuration: configuration,
            initialDestination: .schedule
        )
        navigation.scheduleDraft.workdays[1].enabled = true
        navigation.scheduleIsSaving = true

        navigation.select(.today)
        #expect(navigation.selection == .schedule)
        #expect(navigation.scheduleIsSaving)

        navigation.scheduleIsSaving = false
        navigation.select(.today)
        navigation.select(.schedule)

        #expect(navigation.selection == .schedule)
        #expect(navigation.scheduleDraft.workdays[1].enabled)
    }

    @Test("Schedule time choices preserve a valid off-grid minute")
    func scheduleTimeChoicesPreserveOffGridMinute() {
        let offGridMinute = 9 * 60 + 7

        #expect(
            ScheduleTimeOption.options(including: offGridMinute)
                .contains(offGridMinute)
        )
        #expect(
            ScheduleTimeOption.options(including: offGridMinute)
                .contains(9 * 60)
        )
    }

    @Test("A fresh configuration is editable without enabling automation")
    func freshConfigurationIsSafe() throws {
        let identifiers = (1...7).map { value in
            UUID(
                uuidString: String(
                    format:
                        "00000000-0000-0000-0000-%012d",
                    value
                )
            )!
        }
        var nextIdentifierIndex = 0

        let configuration = GentleLoopConfiguration.fresh {
            defer {
                nextIdentifierIndex += 1
            }
            return identifiers[nextIdentifierIndex]
        }

        #expect(
            configuration.workdayRules.map(\.weekday)
                == Weekday.allCases
        )
        #expect(
            configuration.workdayRules.allSatisfy {
                !$0.enabled
                    && $0.revision == 0
                    && $0.localStartTime == LocalTime(
                        hour: 9,
                        minute: 0
                    )
                    && $0.localEndTime == LocalTime(
                        hour: 17,
                        minute: 0
                    )
            }
        )
        #expect(configuration.routineCadence == .recommended)
        #expect(configuration.scheduleRules.isEmpty)
        #expect(
            configuration.interruptionProtection == .recommended
        )
        #expect(configuration.breakExperience == .recommended)
    }

    @Test("A schedule cannot be enabled outside an active workday")
    func scheduleRequiresActiveWorkday() {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let scheduleID = UUID()
        configuration.scheduleRules = [
            ScheduleRule(
                id: scheduleID,
                revision: 0,
                kind: .focus,
                weekdays: [.monday],
                localStartTime: LocalTime(hour: 10, minute: 0),
                duration: 50 * 60,
                enabled: true,
                startPolicy: .notify,
                gracePeriod: 10 * 60,
                timeZoneMode: .floatingLocal
            ),
        ]

        #expect(
            throws:
                ScheduleValidationError.outsideWorkWindow(
                    scheduleID,
                    .monday
                )
        ) {
            try configuration.validate()
        }
    }

    @Test("A nonpositive cadence cannot be saved")
    func cadenceMustRemainValid() {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        configuration.routineCadence = RoutineCadence(
            focusDuration: 0,
            shortRestDuration: 10 * 60,
            longRestDuration: 20 * 60,
            longRestAfterFocusCount: 3,
            headsUpDuration: 30
        )

        #expect(
            throws:
                GentleLoopConfigurationValidationError.invalidCadence
        ) {
            try configuration.validate()
        }
    }

    @Test("A validated configuration round-trips in the current schema")
    func configurationRoundTrips() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-configuration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let location = directory.appending(
            path: "configuration-v1.json",
            directoryHint: .notDirectory
        )
        let fileStore = FileGentleLoopConfigurationStore(url: location)
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let monday = try #require(
            configuration.workdayRules.first {
                $0.weekday == .monday
            }
        )
        configuration.workdayRules[
            configuration.workdayRules.firstIndex {
                $0.id == monday.id
            }!
        ] = WorkdayRule(
            id: monday.id,
            revision: 1,
            weekday: .monday,
            enabled: true,
            localStartTime: LocalTime(hour: 8, minute: 30),
            localEndTime: LocalTime(hour: 16, minute: 30)
        )

        try fileStore.save(configuration)

        #expect(
            configuration.schemaVersion
                == GentleLoopConfiguration.currentSchemaVersion
        )
        #expect(try fileStore.load() == configuration)
    }

    @Test("Schema one migrates with safe protection defaults")
    func schemaOneMigratesProtectionDefaults() throws {
        let fixture = try configurationStoreFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try fixture.store.save(fixture.original)
        try mutateJSON(at: fixture.location) { json in
            json["schemaVersion"] = 1
            json.removeValue(forKey: "interruptionProtection")
        }

        let loaded = try fixture.store.load()
        let migrated = try #require(loaded)

        #expect(
            migrated.schemaVersion
                == GentleLoopConfiguration.currentSchemaVersion
        )
        #expect(
            migrated.interruptionProtection == .recommended
        )
        #expect(migrated.breakExperience == .recommended)
    }

    @Test("Schema two migrates with safe break experience defaults")
    func schemaTwoMigratesBreakExperienceDefaults() throws {
        let fixture = try configurationStoreFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try fixture.store.save(fixture.original)
        try mutateJSON(at: fixture.location) { json in
            json["schemaVersion"] = 2
            json.removeValue(forKey: "breakExperience")
        }

        let loaded = try fixture.store.load()
        let migrated = try #require(loaded)

        #expect(
            migrated.schemaVersion
                == GentleLoopConfiguration.currentSchemaVersion
        )
        #expect(migrated.breakExperience == .recommended)
    }

    @Test("A corrupt primary falls back to the last valid configuration")
    func corruptPrimaryUsesBackup() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-configuration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let location = directory.appending(
            path: "configuration-v1.json",
            directoryHint: .notDirectory
        )
        let fileStore = FileGentleLoopConfigurationStore(url: location)
        let original = GentleLoopConfiguration.fresh {
            UUID()
        }
        var replacement = original
        replacement.routineCadence = RoutineCadence(
            focusDuration: 45 * 60,
            shortRestDuration: 8 * 60,
            longRestDuration: 18 * 60,
            longRestAfterFocusCount: 4,
            headsUpDuration: 30
        )
        try fileStore.save(original)
        try fileStore.save(replacement)
        try Data("{not-json".utf8).write(to: location, options: .atomic)

        #expect(try fileStore.load() == original)
    }

    @Test("Live bootstrap persists one shared fresh configuration")
    @MainActor
    func liveBootstrapPersistsFreshConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-configuration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let scopeID = UUID()
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        )

        let bootstrap = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "UTC")!,
            liveDataStoreURL: directory,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(),
            makeID: UUID.init
        )
        do {
            let admission = try #require(try StorageRootAdmission.join(at: directory, role: .command))
            defer { try? admission.close() }
            let peer = try CoreDataM3DataRepository.open(
                storeURL: directory.appending(path: M3DataBootstrap.storeFilename), admission: admission)
            defer { try? peer.shutdown() }
            let persisted = try M3GentleLoopConfigurationStore(repository: peer).load()

            #expect(bootstrap.store.configuration == persisted)
            #expect(
                bootstrap.store.configuration.workdayRules
                    .allSatisfy { !$0.enabled }
            )
            #expect(bootstrap.store.configuration.scheduleRules.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            ).path))
        } catch {
            bootstrap.store.beginOrderlySubmissionDrain()
            await bootstrap.store.prepareForOrderlyShutdown()
            throw error
        }
        bootstrap.store.beginOrderlySubmissionDrain()
        await bootstrap.store.prepareForOrderlyShutdown()
    }

    @Test("Applying a workday starts runtime from the persisted configuration")
    @MainActor
    func applyingWorkdayStartsRuntime() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-configuration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let location = directory.appending(
            path: "configuration-v1.json",
            directoryHint: .notDirectory
        )
        let fileStore = FileGentleLoopConfigurationStore(url: location)
        let timeZone = TimeZone(identifier: "America/Vancouver")!
        let now = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let scopeID = UUID()
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        )
        let initial = GentleLoopConfiguration.fresh {
            UUID()
        }
        try fileStore.save(initial)
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { reading },
            configuration: initial,
            configurationStore: fileStore,
            makeID: UUID.init
        )
        let enabled = try enabling(
            .monday,
            in: initial,
            start: LocalTime(hour: 9, minute: 0),
            end: LocalTime(hour: 17, minute: 0)
        )

        try await store.updateConfiguration(enabled)

        #expect(store.configuration == enabled)
        #expect(try fileStore.load() == enabled)
        #expect(store.sessionState.activeIntent?.source == .routine)
        #expect(store.status().phase == .focus)
    }

    @Test("Fresh disabled workdays keep automatic routine status off")
    @MainActor
    func freshDisabledWorkdaysKeepRoutineOff() async throws {
        let timeZone = TimeZone(identifier: "America/Vancouver")!
        let now = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { reading },
            configuration: configuration,
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(store.sessionState.activeIntent == nil)
        #expect(store.status().phase == .ready)
        #expect(!store.status().isOutsideWorkWindow)
    }

    @Test("Disabling a workday leaves its active instance immutable")
    @MainActor
    func disablingActiveWorkdayIsFutureEffective() async throws {
        let timeZone = TimeZone(identifier: "America/Vancouver")!
        let now = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let disabled = GentleLoopConfiguration.fresh {
            UUID()
        }
        let enabled = try enabling(
            .monday,
            in: disabled,
            start: LocalTime(hour: 9, minute: 0),
            end: LocalTime(hour: 17, minute: 0)
        )
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { reading },
            configuration: disabled,
            makeID: UUID.init
        )
        try await store.updateConfiguration(enabled)
        #expect(store.sessionState.activeIntent?.source == .routine)

        var disablingDraft = GentleLoopConfigurationDraft(enabled)
        let mondayIndex = try #require(
            disablingDraft.workdays.firstIndex {
                $0.weekday == .monday
            }
        )
        disablingDraft.workdays[mondayIndex].enabled = false
        let futureEffective = try disablingDraft.configuration()
        try await store.updateConfiguration(futureEffective)

        #expect(store.configuration == futureEffective)
        #expect(store.sessionState.activeIntent?.source == .routine)
        #expect(store.sessionState.currentWorkdayInstanceID != nil)
        #expect(store.status().phase == .focus)
    }

    @Test("Saving an untouched editor draft preserves every rule revision")
    func untouchedDraftPreservesIdentity() throws {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        configuration = try enabling(
            .monday,
            in: configuration,
            start: LocalTime(hour: 8, minute: 30),
            end: LocalTime(hour: 16, minute: 30)
        )
        configuration.scheduleRules = [
            ScheduleRule(
                id: UUID(),
                revision: 4,
                kind: .focus,
                weekdays: [.monday],
                localStartTime: LocalTime(hour: 10, minute: 0),
                duration: 45 * 60,
                enabled: true,
                startPolicy: .notify,
                gracePeriod: 10 * 60,
                timeZoneMode: .floatingLocal
            ),
        ]
        let draft = GentleLoopConfigurationDraft(configuration)

        #expect(try draft.configuration() == configuration)
    }

    @Test("Editing one workday increments only that rule revision")
    func editedWorkdayHasLocalizedRevision() throws {
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        var draft = GentleLoopConfigurationDraft(configuration)
        let mondayIndex = try #require(
            draft.workdays.firstIndex {
                $0.weekday == .monday
            }
        )
        draft.workdays[mondayIndex].enabled = true
        draft.workdays[mondayIndex].startMinute = 8 * 60 + 15
        draft.workdays[mondayIndex].endMinute = 16 * 60 + 45

        let edited = try draft.configuration()
        let monday = try #require(
            edited.workdayRules.first {
                $0.weekday == .monday
            }
        )

        #expect(monday.revision == 1)
        #expect(monday.enabled)
        #expect(
            monday.localStartTime == LocalTime(
                hour: 8,
                minute: 15
            )
        )
        #expect(
            monday.localEndTime == LocalTime(
                hour: 16,
                minute: 45
            )
        )
        #expect(
            edited.workdayRules.filter {
                $0.weekday != .monday
            } == configuration.workdayRules.filter {
                $0.weekday != .monday
            }
        )
    }

    @Test("Cadence draft minutes map exactly to reducer durations")
    func cadenceDraftBuildsReducerValues() throws {
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        var draft = GentleLoopConfigurationDraft(configuration)
        draft.cadence.focusMinutes = 45
        draft.cadence.shortRestMinutes = 8
        draft.cadence.longRestMinutes = 18
        draft.cadence.longRestAfterFocusCount = 4
        draft.cadence.headsUpSeconds = 45

        let cadence = try draft.configuration().routineCadence

        #expect(cadence.focusDuration == 45 * 60)
        #expect(cadence.shortRestDuration == 8 * 60)
        #expect(cadence.longRestDuration == 18 * 60)
        #expect(cadence.longRestAfterFocusCount == 4)
        #expect(cadence.headsUpDuration == 45)
    }

    @Test("Break experience edits are durable configuration successors")
    func breakExperienceDraftPersists() throws {
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        var draft = GentleLoopConfigurationDraft(configuration)
        draft.breakExperience = BreakExperienceConfiguration(
            enforcementStyle: .immersive,
            soundEnabled: true,
            displaySelection: .mainDisplay
        )

        let updated = try draft.configuration()

        #expect(updated.revision == configuration.revision + 1)
        #expect(updated.breakExperience == draft.breakExperience)
        #expect(updated.isValidSuccessor(of: configuration))
    }

    @Test("Protection draft persists idle threshold and exclusions")
    func protectionDraftBuildsConfiguration() throws {
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        var draft = GentleLoopConfigurationDraft(configuration)
        draft.interruptionProtection.idleThresholdMinutes = 9
        draft.interruptionProtection.exclude(
            bundleIdentifier: "com.example.meeting"
        )

        let protection = try draft.configuration()
            .interruptionProtection

        #expect(protection.idleThreshold == 9 * 60)
        #expect(
            protection.excludedBundleIdentifiers
                == ["com.example.meeting"]
        )
    }

    @Test("Invalid protection settings cannot be saved")
    func invalidProtectionConfigurationIsRejected() {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        configuration.interruptionProtection =
            InterruptionProtectionConfiguration(
                idleThreshold: 16 * 60,
                excludedBundleIdentifiers: []
            )

        #expect(
            throws:
                GentleLoopConfigurationValidationError
                    .invalidProtectionConfiguration
        ) {
            try configuration.validate()
        }
    }

    @Test("Adding focus creates a disabled stable draft inside the workday")
    func addFocusScheduleDraft() throws {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        configuration = try enabling(
            .monday,
            in: configuration,
            start: LocalTime(hour: 9, minute: 0),
            end: LocalTime(hour: 17, minute: 0)
        )
        let scheduleID = UUID()
        var draft = GentleLoopConfigurationDraft(configuration)

        draft.addSchedule(kind: .focus, id: scheduleID)

        #expect(draft.schedules.count == 1)
        #expect(draft.schedules[0].id == scheduleID)
        #expect(draft.schedules[0].weekdays == [.monday])
        #expect(draft.schedules[0].startMinute == 10 * 60)
        #expect(draft.schedules[0].durationMinutes == 50)
        #expect(!draft.schedules[0].enabled)
        draft.schedules[0].enabled = true

        let schedule = try #require(
            draft.configuration().scheduleRules.first
        )
        #expect(schedule.id == scheduleID)
        #expect(schedule.revision == 0)
        #expect(schedule.kind == .focus)
        #expect(schedule.localStartTime == LocalTime(
            hour: 10,
            minute: 0
        ))
        #expect(schedule.duration == 50 * 60)
        #expect(schedule.enabled)
        #expect(schedule.startPolicy == .notify)
        #expect(schedule.gracePeriod == 10 * 60)
    }

    @Test("Configuration failures map to specific localized explanations")
    func validationMessagesAreSpecific() {
        #expect(
            GentleLoopConfigurationPresentation.messageKey(
                for: ScheduleValidationError.outsideWorkWindow(
                    UUID(),
                    .monday
                )
            ) == "settings.error.outside_work_window"
        )
        #expect(
            GentleLoopConfigurationPresentation.messageKey(
                for: ScheduleValidationError.overlappingRules(
                    UUID(),
                    UUID()
                )
            ) == "settings.error.schedule_overlap"
        )
        #expect(
            GentleLoopConfigurationPresentation.messageKey(
                for:
                    GentleLoopConfigurationValidationError.invalidCadence
            ) == "settings.error.invalid_cadence"
        )
        #expect(
            GentleLoopConfigurationPresentation.messageKey(
                for:
                    GentleLoopConfigurationValidationError
                        .invalidProtectionConfiguration
            ) == "settings.error.invalid_protection"
        )
    }

    @Test("A stale editor cannot overwrite a newer configuration")
    @MainActor
    func staleEditorConflicts() async throws {
        let timeZone = TimeZone(identifier: "America/Vancouver")!
        let now = try localDate(
            "2026-07-27T08:00:00",
            timeZone: timeZone
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let initial = GentleLoopConfiguration.fresh {
            UUID()
        }
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { reading },
            configuration: initial,
            makeID: UUID.init
        )
        var firstDraft = GentleLoopConfigurationDraft(initial)
        var staleDraft = GentleLoopConfigurationDraft(initial)
        firstDraft.cadence.focusMinutes = 45
        staleDraft.cadence.focusMinutes = 40
        let first = try firstDraft.configuration()
        let stale = try staleDraft.configuration()

        try await store.updateConfiguration(first)

        await #expect(
            throws: GentleLoopConfigurationApplicationError.conflict
        ) {
            try await store.updateConfiguration(stale)
        }
        #expect(store.configuration == first)
    }

    @Test("A failed apply retries the saved configuration promptly")
    @MainActor
    func failedApplyRetriesPromptly() async throws {
        let timeZone = TimeZone(identifier: "America/Vancouver")!
        let now = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let initialState = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let snapshotStore = OneShotFailingSessionSnapshotStore(
            failureSaveNumber: 3
        )
        let persistence = try SessionPersistenceCoordinator.open(
            fileStore: snapshotStore,
            initialState: initialState,
            launchReading: reading,
            timeZoneIdentifier: timeZone.identifier,
            makeID: UUID.init
        )
        let runtimeScheduler = ConfigurationRetryRuntimeScheduler()
        let disabled = GentleLoopConfiguration.fresh {
            UUID()
        }
        let enabled = try enabling(
            .monday,
            in: disabled,
            start: LocalTime(hour: 9, minute: 0),
            end: LocalTime(hour: 17, minute: 0)
        )
        let store = GentleLoopAppStore(
            sessionState: persistence.launchState,
            sessionPersistence: persistence,
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { reading },
            configuration: disabled,
            runtimeScheduler: runtimeScheduler,
            makeID: UUID.init
        )
        await store.startRuntime()

        try await store.updateConfiguration(enabled)

        #expect(store.configuration == enabled)
        #expect(store.sessionState.activeIntent == nil)
        #expect(runtimeScheduler.scheduledDelay == 1)

        await runtimeScheduler.fire()

        #expect(store.sessionState.activeIntent?.source == .routine)
        #expect(store.status().phase == .focus)
    }

    @Test("Disjoint editor changes rebase without losing either domain")
    func disjointEditorChangesRebase() throws {
        let initial = GentleLoopConfiguration.fresh {
            UUID()
        }
        var scheduleDraft = GentleLoopConfigurationDraft(initial)
        let mondayIndex = try #require(
            scheduleDraft.workdays.firstIndex {
                $0.weekday == .monday
            }
        )
        scheduleDraft.workdays[mondayIndex].enabled = true

        var cadenceDraft = GentleLoopConfigurationDraft(initial)
        cadenceDraft.cadence.focusMinutes = 45
        let cadenceSaved = try cadenceDraft.configuration()

        let rebasedSchedule = scheduleDraft.rebasingScheduleEdits(
            from: initial,
            onto: cadenceSaved
        )
        let combined = try rebasedSchedule.configuration()

        #expect(combined.revision == cadenceSaved.revision + 1)
        #expect(combined.routineCadence.focusDuration == 45 * 60)
        #expect(
            combined.workdayRules.first {
                $0.weekday == .monday
            }?.enabled == true
        )

        var secondCadenceDraft =
            GentleLoopConfigurationDraft(cadenceSaved)
        secondCadenceDraft.cadence.headsUpSeconds = 45
        let rebasedCadence =
            secondCadenceDraft.rebasingCadenceEdits(
                from: cadenceSaved,
                onto: combined
            )
        let combinedAgain = try rebasedCadence.configuration()

        #expect(combinedAgain.revision == combined.revision + 1)
        #expect(combinedAgain.routineCadence.headsUpDuration == 45)
        #expect(
            combinedAgain.workdayRules.first {
                $0.weekday == .monday
            }?.enabled == true
        )
    }

    @Test("Configuration rejects values that cannot be edited safely")
    func configurationRejectsUnsafeNumericBounds() throws {
        var hugeCadence = GentleLoopConfiguration.fresh {
            UUID()
        }
        hugeCadence.routineCadence = RoutineCadence(
            focusDuration: Double.greatestFiniteMagnitude,
            shortRestDuration: 10 * 60,
            longRestDuration: 20 * 60,
            longRestAfterFocusCount: 3,
            headsUpDuration: 30
        )
        #expect(
            throws:
                GentleLoopConfigurationValidationError.invalidCadence
        ) {
            try hugeCadence.validate()
        }

        var maximumRevision = GentleLoopConfiguration.fresh {
            UUID()
        }
        let first = try #require(
            maximumRevision.workdayRules.first
        )
        maximumRevision.workdayRules[0] = WorkdayRule(
            id: first.id,
            revision: .max,
            weekday: first.weekday,
            enabled: first.enabled,
            localStartTime: first.localStartTime,
            localEndTime: first.localEndTime
        )
        #expect(
            throws:
                GentleLoopConfigurationValidationError.invalidRevision
        ) {
            try maximumRevision.validate()
        }

        var offGrid = GentleLoopConfiguration.fresh {
            UUID()
        }
        offGrid.routineCadence = RoutineCadence(
            focusDuration: 301,
            shortRestDuration: 10 * 60,
            longRestDuration: 20 * 60,
            longRestAfterFocusCount: 3,
            headsUpDuration: 30
        )
        #expect(
            throws:
                GentleLoopConfigurationValidationError.invalidCadence
        ) {
            try offGrid.validate()
        }
    }

    @Test("Configuration requires one editable row for every weekday")
    func configurationRequiresCompleteWeekdayShape() throws {
        var malformed = GentleLoopConfiguration.fresh {
            UUID()
        }
        let tuesdayIndex = try #require(
            malformed.workdayRules.firstIndex {
                $0.weekday == .tuesday
            }
        )
        let tuesday = malformed.workdayRules[tuesdayIndex]
        malformed.workdayRules[tuesdayIndex] = WorkdayRule(
            id: tuesday.id,
            revision: tuesday.revision,
            weekday: .monday,
            enabled: false,
            localStartTime: tuesday.localStartTime,
            localEndTime: tuesday.localEndTime
        )

        #expect(
            throws:
                GentleLoopConfigurationValidationError
                    .invalidWorkdayShape
        ) {
            try malformed.validate()
        }
    }

    @Test("A newer primary schema never downgrades to the current backup")
    func futurePrimaryDoesNotDowngrade() throws {
        let fixture = try configurationStoreFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try fixture.store.save(fixture.original)
        var replacementDraft = GentleLoopConfigurationDraft(
            fixture.original
        )
        replacementDraft.cadence.focusMinutes = 45
        try fixture.store.save(replacementDraft.configuration())
        try mutateJSON(at: fixture.location) {
            $0["schemaVersion"] =
                GentleLoopConfiguration.currentSchemaVersion + 1
        }

        #expect(
            throws:
                GentleLoopConfigurationStoreError
                    .unsupportedSchemaVersion(
                        GentleLoopConfiguration
                            .currentSchemaVersion + 1
                    )
        ) {
            try fixture.store.load()
        }
    }

    @Test("Normal save preserves a newer primary byte for byte")
    func normalSavePreservesFuturePrimary() throws {
        let fixture = try configurationStoreFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try fixture.store.save(fixture.original)
        try mutateJSON(at: fixture.location) {
            $0["schemaVersion"] =
                GentleLoopConfiguration.currentSchemaVersion + 1
        }
        let futureData = try Data(contentsOf: fixture.location)

        #expect(
            throws:
                GentleLoopConfigurationStoreError
                    .unsupportedSchemaVersion(
                        GentleLoopConfiguration
                            .currentSchemaVersion + 1
                    )
        ) {
            try fixture.store.save(fixture.original)
        }
        #expect(try Data(contentsOf: fixture.location) == futureData)
    }

    @Test("Semantic corruption falls back to the valid configuration backup")
    func semanticCorruptionUsesBackup() throws {
        let fixture = try configurationStoreFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try fixture.store.save(fixture.original)
        var replacementDraft = GentleLoopConfigurationDraft(
            fixture.original
        )
        replacementDraft.cadence.focusMinutes = 45
        try fixture.store.save(replacementDraft.configuration())
        try mutateJSON(at: fixture.location) { json in
            var cadence = try #require(
                json["routineCadence"] as? [String: Any]
            )
            cadence["focusDuration"] = 0
            json["routineCadence"] = cadence
        }

        #expect(try fixture.store.load() == fixture.original)
    }

    @Test("Backup rotation failure cannot publish a new primary")
    func backupRotationFailurePreservesPrimary() throws {
        let fixture = try configurationStoreFixture()
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try fixture.store.save(fixture.original)
        let originalData = try Data(contentsOf: fixture.location)
        let backupLocation = fixture.location
            .deletingPathExtension()
            .appendingPathExtension("backup.json")
        try FileManager.default.createDirectory(
            at: backupLocation,
            withIntermediateDirectories: true
        )
        var replacementDraft = GentleLoopConfigurationDraft(
            fixture.original
        )
        replacementDraft.cadence.focusMinutes = 45
        let replacement = try replacementDraft.configuration()

        #expect(throws: (any Error).self) {
            try fixture.store.save(replacement)
        }
        #expect(try Data(contentsOf: fixture.location) == originalData)
    }

    private func enabling(
        _ weekday: Weekday,
        in configuration: GentleLoopConfiguration,
        start: LocalTime,
        end: LocalTime
    ) throws -> GentleLoopConfiguration {
        var draft = GentleLoopConfigurationDraft(configuration)
        let index = try #require(
            draft.workdays.firstIndex {
                $0.weekday == weekday
            }
        )
        draft.workdays[index].enabled = true
        draft.workdays[index].startMinute =
            start.hour * 60 + start.minute
        draft.workdays[index].endMinute =
            end.hour * 60 + end.minute
        return try draft.configuration()
    }

    private func localDate(
        _ value: String,
        timeZone: TimeZone
    ) throws -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return try #require(formatter.date(from: value))
    }

    private func configurationStoreFixture() throws -> (
        directory: URL,
        location: URL,
        store: FileGentleLoopConfigurationStore,
        original: GentleLoopConfiguration
    ) {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-configuration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let location = directory.appending(
            path: "configuration-v1.json",
            directoryHint: .notDirectory
        )
        return (
            directory,
            location,
            FileGentleLoopConfigurationStore(url: location),
            GentleLoopConfiguration.fresh { UUID() }
        )
    }

    private func mutateJSON(
        at location: URL,
        mutation: (inout [String: Any]) throws -> Void
    ) throws {
        var json = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: location)
            ) as? [String: Any]
        )
        try mutation(&json)
        let data = try JSONSerialization.data(
            withJSONObject: json,
            options: [.sortedKeys]
        )
        try data.write(to: location, options: .atomic)
    }
}

private final class OneShotFailingSessionSnapshotStore:
    SessionSnapshotStoring,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let failureSaveNumber: Int
    private var saveCount = 0
    private var snapshot: SessionSnapshot?

    init(failureSaveNumber: Int) {
        self.failureSaveNumber = failureSaveNumber
    }

    func load() throws -> SessionSnapshot? {
        lock.withLock {
            snapshot
        }
    }

    func save(_ snapshot: SessionSnapshot) throws {
        try lock.withLock {
            saveCount += 1
            if saveCount == failureSaveNumber {
                throw TestPersistenceError.expectedFailure
            }
            self.snapshot = snapshot
        }
    }

    private enum TestPersistenceError: Error {
        case expectedFailure
    }
}

@MainActor
private final class ConfigurationRetryRuntimeScheduler:
    RuntimeWakeScheduling
{
    private var action: (@MainActor () async -> Void)?
    private var cancellation: ConfigurationRetryCancellation?

    private(set) var scheduledDelay: TimeInterval?

    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        let cancellation = ConfigurationRetryCancellation()
        self.cancellation = cancellation
        scheduledDelay = delay
        self.action = action
        return cancellation
    }

    func fire() async {
        guard cancellation?.isCancelled == false else {
            return
        }
        let pending = action
        action = nil
        await pending?()
    }
}

@MainActor
private final class ConfigurationRetryCancellation:
    RuntimeWakeCancellation
{
    private(set) var isCancelled = false

    func cancel() {
        isCancelled = true
    }
}

extension GentleLoopConfigurationTests {
    /// One wake callback can read the clock just before a workday start and
    /// again just after it. The crossed start must still open the workday
    /// once, promptly and without user action.
    @Test("A wake whose reads cross the workday start still opens it once", arguments: [false, true])
    @MainActor
    func workdayStartCrossedWithinOneWake(earlyFirstRead: Bool) async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let boundary = try localDate("2026-07-27T09:00:00", timeZone: zone)
        let scope = UUID()
        final class SteppedClock {
            var offset: Double = -30
            var nextOffset: Double?
            func sample() -> Double {
                let result = offset
                if let nextOffset { offset = nextOffset; self.nextOffset = nil }
                return result
            }
        }
        let time = SteppedClock()
        let config = try enabling(.monday, in: .fresh { UUID() },
                                  start: .init(hour: 9, minute: 0), end: .init(hour: 17, minute: 0))
        let scheduler = ConfigurationRetryRuntimeScheduler()
        let store = GentleLoopAppStore(
            sessionState: SessionState(activeIntent: nil, automation: .running, completedIntents: [],
                                       routineCompletedFocusCount: 0, commandResultsByID: [:]),
            timeline: try TodayTimelineSeedFactory.empty(at: boundary, timeZone: zone),
            timeZone: zone,
            clock: {
                let offset = time.sample()
                return ClockReading(wallTime: boundary.addingTimeInterval(offset),
                                    continuousTime: .init(scopeID: scope, seconds: 1000 + offset))
            },
            configuration: config, runtimeScheduler: scheduler, makeID: UUID.init)
        await store.startRuntime()
        try #require(scheduler.scheduledDelay == 30)
        // The first read in the callback is 11 ms early; every later read is
        // 1 ms after the start.
        time.offset = earlyFirstRead ? -0.011 : 0.001
        time.nextOffset = 0.001
        await scheduler.fire()
        if earlyFirstRead {
            #expect(store.sessionState.currentWorkdayInstanceID == nil)
            let catchUp = try #require(scheduler.scheduledDelay)
            #expect(catchUp <= 0.05, "catch-up wake \(catchUp) s")
            time.offset += catchUp
            await scheduler.fire()
        }
        let workday = try #require(store.sessionState.currentWorkdayInstanceID)
        let focus = try #require(store.sessionState.activeIntent)
        #expect(focus.kind == .focus)
        #expect(store.sessionState.workdayInstances.count == 1)
        // Later callbacks keep the same workday and Focus.
        let next = try #require(scheduler.scheduledDelay)
        #expect(next > 1)
        time.offset += next
        await scheduler.fire()
        #expect(store.sessionState.currentWorkdayInstanceID == workday)
        #expect(store.sessionState.workdayInstances.count == 1)
        #expect(store.sessionState.activeIntent?.id == focus.id)
    }
}

#if DEBUG
extension GentleLoopConfigurationTests {
    @Test("A zero or past wake delay dispatches once", arguments: [0.0, -0.01])
    @MainActor
    func elapsedWakeDelayDispatchesOnce(_ delay: Double) async throws {
        var count = 0
        let scheduler = ContinuousRuntimeWakeScheduler()
        let handle = scheduler.schedule(after: delay) { count += 1 }
        // Only bounds a failure; a busy parallel suite can hold the main
        // actor for seconds.
        let cutoff = ContinuousClock.now.advanced(by: .seconds(30))
        while count == 0 && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(count == 1)
        handle.cancel()
    }
}
#endif
