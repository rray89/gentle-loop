import Foundation
import Dispatch
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Selected-day plan bootstrap")
struct SelectedDayPlanBootstrapTests {
    @Test("Live bootstrap owns one Application Support selected-day plan store")
    @MainActor
    func liveBootstrapRestoresSelectedDayPlan() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-selected-day-bootstrap-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let configurationStore = FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        )
        var savedConfiguration = configuration(with: workday)
        savedConfiguration.workdayCalendar = .init(anchorTimeZoneIdentifier: TimeZone.gmt.identifier,
                                                   baselineRules: savedConfiguration.workdayRules)
        try configurationStore.save(savedConfiguration)
        let first = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "UTC")!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )
        let firstService = try #require(first.store.planCommandService)
        let saved = try firstService.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .focus,
                startMinute: 9 * 60,
                endMinute: 10 * 60,
                note: "Plan"
            )],
            for: day,
            expectedRevision: 0,
            within: workday
        )
        let authoritativeConfigurationStore =
            M3GentleLoopConfigurationStore(
                repository: try CoreDataM3DataRepository.open(
                    storeURL: directory.appending(
                        path: M3DataBootstrap.storeFilename,
                        directoryHint: .notDirectory
                    )
                ), observationClock: { reading.wallTime }, timeZone: TimeZone(identifier: "UTC")!
            )
        let loadedConfiguration = try authoritativeConfigurationStore.load()
        let retainedConfiguration = try #require(loadedConfiguration)
        var invalidatingDraft = GentleLoopConfigurationDraft(
            retainedConfiguration
        )
        let invalidatingMonday = try #require(
            invalidatingDraft.workdays.firstIndex { $0.weekday == .monday }
        )
        invalidatingDraft.workdays[invalidatingMonday].startMinute = 10 * 60
        do {
            try authoritativeConfigurationStore.save(
                invalidatingDraft.configuration()
            )
            Issue.record("An invalidating Workday change must be rejected.")
        } catch let error as GentleLoopConfigurationStoreError {
            #expect(error == .workdayConflicts([.init(date: day, blocks: saved.blocks)]))
        }
        let retainedMonday = try #require(
            retainedConfiguration.workdayRules.first(where: {
                $0.weekday == .monday
            })
        )
        #expect(retainedMonday.enabled)
        #expect(retainedMonday.localStartTime == LocalTime(hour: 9, minute: 0))
        #expect(retainedMonday.localEndTime == LocalTime(hour: 20, minute: 0))
        #expect(try firstService.load(for: day) == saved)
        let revised = try firstService.save(
            blocks: [SelectedDayPlanBlock(
                id: saved.blocks[0].id,
                kind: .focus,
                startMinute: 9 * 60,
                endMinute: 10 * 60,
                note: "Plan revised"
            )],
            for: day,
            expectedRevision: saved.revision,
            within: workday
        )

        let relaunched = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "UTC")!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )
        let relaunchedService = try #require(
            relaunched.store.planCommandService
        )

        #expect(revised.revision == 2)
        #expect(try relaunchedService.load(for: day) == revised)
        #expect(FileManager.default.fileExists(atPath: directory.appending(
            path: M3DataBootstrap.storeFilename,
            directoryHint: .notDirectory
        ).path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(
            path: "selected-day-plans-v1/selected-day-2026-08-10.json",
            directoryHint: .notDirectory
        ).path))
    }

    @Test("UI-test bootstrap keeps plan data in its disposable root", .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires the Debug-only fixture bootstrap"))
    @MainActor
    func fixtureBootstrapUsesOnlyItsTemporaryStore() throws {
        let directory = URL(
            fileURLWithPath:
                "/private/tmp/gentle-loop-selected-day-fixture-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = UIFixtureConfiguration(
            host: .schedule,
            fixture: .focusAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_100_680),
            timeZoneIdentifier: "America/Vancouver",
            appearance: .light,
            temporaryStoreURL: directory
        )
        let first = try AppBootstrap.make(
            configuration: .uiTest(configuration),
            liveClock: { configuration.clockReading },
            liveTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: UUID.init
        )
        let service = try #require(first.store.planCommandService)
        #expect(
            first.store.configuration.workdayRules.allSatisfy {
                $0.enabled == ($0.weekday != .saturday)
                    && $0.localStartTime == LocalTime(hour: 9, minute: 0)
                    && $0.localEndTime == LocalTime(hour: 20, minute: 0)
            },
            "The Schedule fixture keeps Saturday visibly disabled while every weekday retains deterministic Workday hours."
        )
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let saved = try service.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .rest,
                startMinute: 12 * 60,
                endMinute: 12 * 60 + 30,
                note: "Fixture only"
            )],
            for: day,
            expectedRevision: 0,
            within: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        let relaunched = try AppBootstrap.make(
            configuration: .uiTest(configuration),
            liveClock: { configuration.clockReading },
            liveTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: UUID.init
        )

        #expect(try relaunched.store.planCommandService?.load(for: day) == saved)
        #expect(FileManager.default.fileExists(
            atPath: directory.appending(
                path: "selected-day-plans-v1/selected-day-2026-08-10.json",
                directoryHint: .notDirectory
            ).path
        ))
    }

    @Test("Schedule fixture seeds its injected current day and survives relaunch", .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires the Debug-only fixture bootstrap"))
    @MainActor
    func scheduleFixtureSeedsDeterministicDensePlan() throws {
        let directory = URL(
            fileURLWithPath:
                "/private/tmp/gentle-loop-schedule-seed-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UIFixtureConfiguration(
            host: .schedule,
            fixture: .focusAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_100_680),
            timeZoneIdentifier: "America/Vancouver",
            appearance: .light,
            temporaryStoreURL: directory
        )
        let timeZone = try #require(TimeZone(identifier: fixture.timeZoneIdentifier))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents(
            [.year, .month, .day], from: fixture.clockReading.wallTime
        )
        let selectedDay = SelectedDayPlanDate(
            year: components.year!, month: components.month!, day: components.day!
        )
        let first = try AppBootstrap.make(
            configuration: .uiTest(fixture),
            liveClock: { fixture.clockReading },
            liveTimeZone: timeZone,
            makeID: UUID.init
        )
        #expect(first.store.scheduleInitialDate() == fixture.clockReading.wallTime)
        let loadedSeeded = try first.store.planCommandService?.load(for: selectedDay)
        let seeded = try #require(loadedSeeded)
        #expect(seeded.blocks.count == 4)
        #expect(seeded.blocks.contains { $0.endMinute - $0.startMinute == 3 })

        let relaunched = try AppBootstrap.make(
            configuration: .uiTest(fixture),
            liveClock: { fixture.clockReading },
            liveTimeZone: timeZone,
            makeID: UUID.init
        )
        #expect(try relaunched.store.planCommandService?.load(for: selectedDay) == seeded)
    }

    @Test("Schedule's empty fixture keeps the production canvas creatable", .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires the Debug-only fixture bootstrap"))
    @MainActor
    func scheduleEmptyFixtureUsesAnEmptySelectedDayPlan() throws {
        let directory = URL(
            fileURLWithPath:
                "/private/tmp/gentle-loop-schedule-empty-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = UIFixtureConfiguration(
            host: .schedule,
            fixture: .restAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_100_680),
            timeZoneIdentifier: "America/Vancouver",
            appearance: .light,
            temporaryStoreURL: directory
        )
        let timeZone = try #require(TimeZone(identifier: fixture.timeZoneIdentifier))
        let bootstrap = try AppBootstrap.make(
            configuration: .uiTest(fixture),
            liveClock: { fixture.clockReading },
            liveTimeZone: timeZone,
            makeID: UUID.init
        )
        let selectedDay = SelectedDayPlanDate(
            year: 2026, month: 7, day: 26
        )

        #expect(bootstrap.store.scheduleInitialDate() == fixture.clockReading.wallTime)
        #expect(
            try bootstrap.store.planCommandService?.load(for: selectedDay)
                == .empty(for: selectedDay)
        )
    }

    @Test("Live launch retries cleanup of an orphaned reset stage")
    @MainActor
    func liveBootstrapDiscardsOrphanedResetStage() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-selected-day-stage-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let root = directory.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        try FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        ).save(configuration(with: SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )))
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: SelectedDayPlanWorkday(
                    isEnabled: true,
                    startMinute: 9 * 60,
                    endMinute: 20 * 60
                )
            )
        )
        _ = try service.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .focus,
                startMinute: 9 * 60,
                endMinute: 10 * 60,
                note: "Stage"
            )],
            for: day,
            expectedRevision: 0,
            within: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        #expect(try FileSelectedDayPlanStore.stageForReset(at: root))

        _ = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "UTC")!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )

        #expect(try service.load(for: day) == .empty(for: day))
        #expect(!FileManager.default.fileExists(
            atPath: directory.appending(
                path: ".selected-day-plans-v1.reset-stage",
                directoryHint: .isDirectory
            ).path
        ))
    }

    @Test("Live bootstrap fails if orphaned plan-stage cleanup cannot finish")
    @MainActor
    func liveBootstrapDoesNotExposeBlockedPlanStore() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-selected-day-stage-failure-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
        }
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 1_000
            )
        )
        let root = directory.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        try FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        ).save(configuration(with: SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )))
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: SelectedDayPlanWorkday(
                    isEnabled: true,
                    startMinute: 9 * 60,
                    endMinute: 20 * 60
                )
            )
        )
        _ = try service.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .focus,
                startMinute: 9 * 60,
                endMinute: 10 * 60,
                note: "Stage"
            )],
            for: day,
            expectedRevision: 0,
            within: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        #expect(try FileSelectedDayPlanStore.stageForReset(at: root))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: directory.path
        )

        do {
            _ = try AppBootstrap.make(
                configuration: .live,
                liveClock: { reading },
                liveTimeZone: TimeZone(identifier: "UTC")!,
                liveDataStoreURL: directory,
                makeID: UUID.init
            )
            Issue.record("Bootstrap must propagate a failed stage cleanup.")
        } catch {
            let cocoaError = try #require(error as? CocoaError)
            #expect(cocoaError.code == .fileWriteNoPermission)
        }
    }

    @Test("Workday configuration writes wait for the plan commit authority")
    func configurationSaveSerializesWithPlanAuthority() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-plan-authority-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        var safeToClean = true
        defer { if safeToClean { try? FileManager.default.removeItem(at: directory) } }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let root = directory.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        let configurationStore = FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            ),
            planAuthorityRootURL: root
        )
        let worker = RetentionTestWorker { try configurationStore.save(.fresh(makeID: UUID.init)) }
        defer {
            safeToClean = worker.join(timeout: .now() + 1)
            #expect(safeToClean, "Unfinished worker: retaining owned root \(directory.path)")
            if safeToClean { #expect(worker.error == nil) }
        }

        try FileSelectedDayPlanStore.withAuthorityLock(at: root) {
            try worker.start()
            try #require(worker.started.wait(timeout: .now() + 1) == .success)
            #expect(worker.wait(timeout: .now() + 0.1) == .timedOut)
        }

        try #require(worker.wait(timeout: .now() + 1) == .success)
        #expect(worker.error == nil)
        #expect(try configurationStore.load() != nil)
    }

    @Test("Workday rejection validates a recoverable backup plan")
    func configurationRejectsInvalidatingBackupOnlyPlan() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-plan-backup-authority-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let configurationStore = FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            ),
            planAuthorityRootURL: root
        )
        try configurationStore.save(configuration(with: workday))
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let saved = try service.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .focus,
                startMinute: 9 * 60,
                endMinute: 10 * 60,
                note: "Recoverable"
            )],
            for: day,
            expectedRevision: 0,
            within: workday
        )
        let primaryURL = root.appending(
            path: "selected-day-2026-08-10.json",
            directoryHint: .notDirectory
        )
        let backupURL = root.appending(
            path: "selected-day-2026-08-10.backup.json",
            directoryHint: .notDirectory
        )
        // An unchanged save is deliberately revision/write-inert. Seed the
        // supported primary-missing recovery state directly instead of using
        // a no-op command merely to manufacture a backup.
        try Data(contentsOf: primaryURL).write(to: backupURL, options: .atomic)
        try FileManager.default.removeItem(at: primaryURL)

        let loadedCurrentConfiguration = try configurationStore.load()
        let currentConfiguration = try #require(loadedCurrentConfiguration)
        var invalidatingDraft = GentleLoopConfigurationDraft(
            currentConfiguration
        )
        let monday = try #require(
            invalidatingDraft.workdays.firstIndex { $0.weekday == .monday }
        )
        invalidatingDraft.workdays[monday].startMinute = 10 * 60
        do {
            try configurationStore.save(invalidatingDraft.configuration())
            Issue.record("The recovered backup plan must constrain Workday Save.")
        } catch let error as GentleLoopConfigurationStoreError {
            #expect(error == .workdayWouldInvalidatePlan(day))
        }
        #expect(try service.load(for: day) == saved)
        let loaded = try configurationStore.load()
        let retained = try #require(loaded)
        #expect(retained.workdayRules.first { $0.weekday == .monday }?.localStartTime == LocalTime(hour: 9, minute: 0))
    }

    @Test("Workday authority rejects a stale persisted configuration revision")
    func configurationRejectsLostUpdate() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-configuration-revision-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        let store = FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            ),
            planAuthorityRootURL: root
        )
        let initial = configuration(with: SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        ))
        try store.save(initial)
        var firstDraft = GentleLoopConfigurationDraft(initial)
        var secondDraft = GentleLoopConfigurationDraft(initial)
        let monday = try #require(firstDraft.workdays.firstIndex {
            $0.weekday == .monday
        })
        firstDraft.workdays[monday].endMinute = 19 * 60
        secondDraft.workdays[monday].endMinute = 18 * 60
        try store.save(firstDraft.configuration())

        #expect(throws: GentleLoopConfigurationStoreError.self) {
            try store.save(secondDraft.configuration())
        }
        #expect(try store.load() == firstDraft.configuration())
    }

    @Test("Gate B Workday authority rejects enabled overnight boundaries")
    func configurationRejectsOvernightWorkday() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-overnight-authority-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            ),
            planAuthorityRootURL: directory.appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            )
        )
        let initial = configuration(with: SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        ))
        try store.save(initial)
        var draft = GentleLoopConfigurationDraft(initial)
        let monday = try #require(draft.workdays.firstIndex {
            $0.weekday == .monday
        })
        draft.workdays[monday].startMinute = 20 * 60
        draft.workdays[monday].endMinute = 9 * 60

        #expect(throws: GentleLoopConfigurationStoreError.self) {
            try store.save(draft.configuration())
        }
        #expect(try store.load() == initial)
    }

    @Test("A stale Workday editor reloads before retrying its saved change")
    @MainActor
    func staleWorkdayEditorReloadsCanonicalConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-workday-reload-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(), seconds: 1_000
            )
        )
        let initial = configuration(with: SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        ))
        try FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        ).save(initial)

        let first = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "UTC")!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )
        let stale = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "UTC")!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )
        var firstDraft = GentleLoopConfigurationDraft(initial)
        let monday = try #require(firstDraft.workdays.firstIndex {
            $0.weekday == .monday
        })
        firstDraft.workdays[monday].endMinute = 19 * 60
        let savedByFirst = try firstDraft.configuration()
        try await first.store.updateConfiguration(savedByFirst)

        var staleDraft = GentleLoopConfigurationDraft(initial)
        staleDraft.workdays[monday].startMinute = 10 * 60
        await #expect(throws: GentleLoopConfigurationStoreError.staleRevision) {
            try await stale.store.updateConfiguration(
                try staleDraft.configuration()
            )
        }

        try await stale.store.reloadConfigurationFromPersistence()
        #expect(stale.store.configuration == first.store.configuration)
        #expect(stale.store.configuration.workdayRules == savedByFirst.workdayRules)
        #expect(stale.store.configuration.workdayCalendar?.recurringRevisions.first?.effectiveFrom == SelectedDayPlanDate(year: 1970, month: 1, day: 2))

        var retryDraft = GentleLoopConfigurationDraft(stale.store.configuration)
        let tuesday = try #require(retryDraft.workdays.firstIndex {
            $0.weekday == .tuesday
        })
        retryDraft.workdays[tuesday].enabled = true
        let savedAfterReload = try retryDraft.configuration()
        try await stale.store.updateConfiguration(savedAfterReload)
        #expect(stale.store.configuration.workdayRules == savedAfterReload.workdayRules)
        #expect(stale.store.configuration.revision == savedAfterReload.revision)
        #expect(stale.store.configuration.workdayCalendar?.baselineRules == initial.workdayRules)
    }

    private func configuration(
        with selectedDayWorkday: SelectedDayPlanWorkday
    ) -> GentleLoopConfiguration {
        GentleLoopConfiguration(
            workdayRules: Weekday.allCases.map { weekday in
                WorkdayRule(
                    id: UUID(),
                    revision: 0,
                    weekday: weekday,
                    enabled: weekday == .monday
                        && selectedDayWorkday.isEnabled,
                    localStartTime: LocalTime(
                        hour: selectedDayWorkday.startMinute / 60,
                        minute: selectedDayWorkday.startMinute % 60
                    ),
                    localEndTime: LocalTime(
                        hour: selectedDayWorkday.endMinute / 60,
                        minute: selectedDayWorkday.endMinute % 60
                    )
                )
            },
            routineCadence: .recommended,
            scheduleRules: []
        )
    }
}

struct TestSelectedDayPlanWorkdayProvider:
    SelectedDayPlanWorkdayProviding
{
    let workday: SelectedDayPlanWorkday

    func workday(for date: SelectedDayPlanDate) throws
        -> SelectedDayPlanWorkday
    {
        workday
    }
}
