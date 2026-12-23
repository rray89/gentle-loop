import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Selfprod reminders: today's pause, default start policy, status", .serialized)
@MainActor
struct SelfprodRemindersSettingsTests {
    // MARK: Pause reminders for today

    @Test("A pause is active only on its own local day and lapses at midnight")
    func pauseRollsOverAtLocalMidnight() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var now = try instant("2026-12-06T23:30:00-08:00")
        let store = RemindersPausedTodayStore.volatile(now: { now }, dayTimeZone: { zone })
        #expect(!store.isPausedToday)

        store.pauseToday()
        #expect(store.isPausedToday)
        #expect(store.pause == RemindersPausedForDay(dayKey: "2026-12-06"))
        #expect(store.isPaused(onDayKey: "2026-12-06"))

        now = try instant("2026-12-06T23:59:59-08:00")
        #expect(store.isPausedToday)

        now = try instant("2026-12-07T00:00:00-08:00")
        #expect(!store.isPausedToday)
        #expect(!store.isPaused(onDayKey: "2026-12-07"))
        // The earlier day still reads as paused; only today's key matters.
        #expect(store.isPaused(on: try instant("2026-12-06T09:00:00-08:00")))
    }

    @Test("The bound zone, not the device zone, defines today")
    func dayFollowsBoundZone() throws {
        // 07:30 UTC is still Dec 6 in Los Angeles but Dec 7 in Tokyo.
        let now = try instant("2026-12-07T07:30:00Z")
        var zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let store = RemindersPausedTodayStore.volatile(now: { now }, dayTimeZone: { zone })
        store.pauseToday()
        #expect(store.pause?.dayKey == "2026-12-06")
        zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(!store.isPausedToday)
    }

    @Test("Pause and resume survive reloading the backing storage")
    func pausePersistsAcrossReload() throws {
        let zone = try #require(TimeZone(identifier: "Europe/London"))
        let now = try instant("2026-12-06T10:00:00Z")
        var stored: Data?
        func make() -> RemindersPausedTodayStore {
            RemindersPausedTodayStore(
                load: { stored }, save: { stored = $0 }, remove: { stored = nil },
                now: { now }, dayTimeZone: { zone }
            )
        }
        make().pauseToday()
        #expect(stored != nil)
        let reopened = make()
        #expect(reopened.isPausedToday)
        reopened.resumeToday()
        #expect(stored == nil)
        #expect(!make().isPausedToday)
    }

    @Test("A real defaults suite round-trips and ignores corrupt values")
    func userDefaultsRoundTrip() throws {
        let suite = "gentle-loop-tests.reminders-pause.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = try instant("2026-12-06T10:00:00Z")

        let first = RemindersPausedTodayStore.userDefaults(defaults, now: { now })
        first.dayTimeZone = { TimeZone(secondsFromGMT: 0)! }
        first.pauseToday()
        let reopened = RemindersPausedTodayStore.userDefaults(defaults, now: { now })
        reopened.dayTimeZone = { TimeZone(secondsFromGMT: 0)! }
        #expect(reopened.isPausedToday)
        #expect(reopened.pause?.dayKey == "2026-12-06")

        defaults.set(Data("{\"version\":2,\"dayKey\":\"2026-12-06\"}".utf8),
                     forKey: RemindersPausedTodayStore.defaultsKey)
        #expect(RemindersPausedTodayStore.userDefaults(defaults).pause == nil)
        defaults.set(Data("{\"version\":1,\"dayKey\":\"tomorrow\"}".utf8),
                     forKey: RemindersPausedTodayStore.defaultsKey)
        #expect(RemindersPausedTodayStore.userDefaults(defaults).pause == nil)
    }

    @Test("Toggling notifies once per real change and is idempotent")
    func toggleRoundTripNotifies() throws {
        let now = try instant("2026-12-06T10:00:00Z")
        let store = RemindersPausedTodayStore.volatile(
            now: { now }, dayTimeZone: { TimeZone(secondsFromGMT: 0)! }
        )
        var changes: [RemindersPausedForDay?] = []
        let token = store.addChangeHandler { changes.append($0) }
        store.setPausedToday(true)
        store.setPausedToday(true)
        #expect(store.isPausedToday)
        store.setPausedToday(false)
        store.setPausedToday(false)
        #expect(!store.isPausedToday)
        #expect(changes == [RemindersPausedForDay(dayKey: "2026-12-06"), nil])
        store.removeChangeHandler(token)
        store.pauseToday()
        #expect(changes.count == 2)
    }

    @Test("A stale earlier-day pause is inactive and is cleared by resume or re-pause")
    func staleDayIsInactive() throws {
        let now = try instant("2026-12-08T10:00:00Z")
        let store = RemindersPausedTodayStore.volatile(
            RemindersPausedForDay(dayKey: "2026-12-06"),
            now: { now }, dayTimeZone: { TimeZone(secondsFromGMT: 0)! }
        )
        #expect(!store.isPausedToday)
        store.pauseToday()
        #expect(store.pause?.dayKey == "2026-12-08")
        store.resumeToday()
        #expect(store.pause == nil)
    }

    @Test("A Debug acceptance launch never writes the real defaults")
    func productionCheckIsVolatile() throws {
        let suite = "gentle-loop-tests.reminders-pause-live.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemindersPausedTodayStore.live(
            arguments: ["GentleLoop", "--gl-history-production-check-root", "/private/tmp/x"],
            defaults: defaults
        )
        store.pauseToday()
        #if DEBUG
        #expect(defaults.data(forKey: RemindersPausedTodayStore.defaultsKey) == nil)
        #endif
        store.resetToDefault()
        #expect(store.pause == nil)
    }

    @Test("The app store binds today's pause to the selected plan zone")
    func appStoreBindsPlanZone() throws {
        let zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let now = try instant("2026-12-06T20:00:00Z")
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 1))
        let store = GentleLoopAppStore(
            sessionState: SessionState(activeIntent: nil, automation: .running, completedIntents: [],
                                       routineCompletedFocusCount: 0, commandResultsByID: [:]),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: zone),
            timeZone: zone, clock: { reading }, configuration: .fresh(makeID: UUID.init),
            makeID: UUID.init
        )
        store.remindersPause.pauseToday()
        #expect(store.remindersPause.pause?.dayKey == "2026-12-07")
        #expect(store.remindersPause.isPausedToday)
    }

    // MARK: Default start policy

    @Test("A configuration that never chose a default reads as Ask First")
    func defaultPolicyFallsBackToAskFirst() throws {
        let fresh = GentleLoopConfiguration.fresh(makeID: UUID.init)
        #expect(fresh.executionPolicy == nil)
        #expect(fresh.defaultStartPolicy == .askFirst)
        let draft = GentleLoopConfigurationDraft(fresh)
        #expect(draft.defaultStartPolicy == .askFirst)
        // Untouched, the saved value stays absent rather than becoming explicit.
        #expect(try draft.configuration() == fresh)

        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "")
        let overridden = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 600, endMinute: 610,
                                              note: "", startPolicyOverride: .automatic)
        #expect(fresh.startPolicy(for: block) == .askFirst)
        #expect(fresh.startPolicy(for: overridden) == .automatic)
    }

    @Test("Changing the default makes a valid successor and keeps block overrides")
    func defaultPolicyDraftRoundTrip() throws {
        let fresh = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var draft = GentleLoopConfigurationDraft(fresh)
        draft.defaultStartPolicy = .automatic
        let automatic = try draft.configuration()
        #expect(automatic.executionPolicy == GentleLoopExecutionPolicy(mode: .automatic))
        #expect(automatic.defaultStartPolicy == .automatic)
        #expect(automatic.revision == fresh.revision + 1)
        #expect(automatic.isValidSuccessor(of: fresh))
        #expect(automatic.workdayRules == fresh.workdayRules)

        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600,
                                         note: "", startPolicyOverride: .askFirst)
        #expect(automatic.startPolicy(for: block) == .askFirst)

        var back = GentleLoopConfigurationDraft(automatic)
        back.defaultStartPolicy = .askFirst
        let askFirst = try back.configuration()
        #expect(askFirst.executionPolicy == GentleLoopExecutionPolicy(mode: .askFirst))
        #expect(askFirst.isValidSuccessor(of: automatic))
    }

    @Test("The default persists through the file and M3 configuration stores")
    func defaultPolicyPersists() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-default-start-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fresh = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var draft = GentleLoopConfigurationDraft(fresh)
        draft.defaultStartPolicy = .automatic
        let candidate = try draft.configuration()

        let url = root.appending(path: "configuration-v1.json")
        try FileGentleLoopConfigurationStore(url: url).save(fresh)
        try FileGentleLoopConfigurationStore(url: url).save(candidate)
        let reopened = try #require(try FileGentleLoopConfigurationStore(url: url).load())
        #expect(reopened.defaultStartPolicy == .automatic)
        #expect(reopened == candidate)

        let storeURL = root.appending(path: "policy.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [],
            runtime: M3RuntimeState(deviceID: UUID(), configuration: try JSONEncoder().encode(fresh),
                                    session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: []
        ))
        try M3GentleLoopConfigurationStore(repository: repository).save(candidate)
        try repository.shutdown()
        let reopenedRepository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        defer { try? reopenedRepository.shutdown() }
        let loaded = try #require(try M3GentleLoopConfigurationStore(repository: reopenedRepository).load())
        #expect(loaded.defaultStartPolicy == .automatic)
    }

    @Test("The default saves through Settings autosave and rebases over other edits")
    func defaultPolicyAutosaves() async throws {
        let base = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var external = GentleLoopConfigurationDraft(base)
        external.appearance = .dark
        let externalSaved = try external.configuration()
        var current = base
        var attempts = 0
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { current },
            persist: { candidate in
                attempts += 1
                if attempts == 1 {
                    current = externalSaved
                    throw GentleLoopConfigurationApplicationError.conflict
                }
                #expect(candidate.isValidSuccessor(of: current))
                current = candidate
            }
        )
        var draft = GentleLoopConfigurationDraft(base)
        draft.defaultStartPolicy = .automatic
        autosave.submit(draft: draft, domain: .executionPolicy)
        await autosave.flushAndWait()
        #expect(autosave.status == .saved)
        #expect(current.defaultStartPolicy == .automatic)
        #expect(current.appearance == .dark)

        // An unrelated domain save never rewrites the chosen default.
        var appearanceDraft = GentleLoopConfigurationDraft(current)
        appearanceDraft.appearance = .light
        appearanceDraft.defaultStartPolicy = .askFirst
        autosave.submit(draft: appearanceDraft, domain: .appearance)
        await autosave.flushAndWait()
        #expect(current.appearance == .light)
        #expect(current.defaultStartPolicy == .automatic)
    }

    @Test("Rebasing a Settings draft keeps an unsaved default choice")
    func rebasingKeepsDefault() throws {
        let base = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var draft = GentleLoopConfigurationDraft(base)
        draft.defaultStartPolicy = .automatic
        var other = GentleLoopConfigurationDraft(base)
        other.cadence.focusMinutes = 45
        let updated = try other.configuration()
        let rebased = try draft.rebasingCadenceEdits(from: base, onto: updated).configuration()
        #expect(rebased.defaultStartPolicy == .automatic)
        #expect(rebased.routineCadence == updated.routineCadence)
        #expect(rebased.isValidSuccessor(of: updated))
    }

    // MARK: Execution status

    @Test("Every status has a title; recovery entries match the case")
    func statusPresentation() throws {
        let all: [ScheduleExecutionStatus] = [
            .running, .remindersPausedToday, .setupNotFinished, .noPlanToday,
            .waitingForActiveDisplay, .waitingForNextWorkday(startsAt: nil),
            .blocked(reason: nil), .couldNotRun(reason: "The plan could not be read."),
        ]
        #expect(Set(all.map(\.title)).count == all.count)
        #expect(all.allSatisfy { !$0.title.isEmpty })
        #expect(ScheduleExecutionStatus.running.recoveryAction == nil)
        #expect(ScheduleExecutionStatus.remindersPausedToday.recoveryAction == .resumeReminders)
        #expect(ScheduleExecutionStatus.setupNotFinished.recoveryAction == .finishSetup)
        #expect(ScheduleExecutionStatus.blocked(reason: nil).recoveryAction == .retry)
        #expect(ScheduleExecutionStatus.blocked(reason: nil).tone == .attention)
        #expect(ScheduleExecutionStatus.couldNotRun(reason: "X").explanation() == "X")
        #expect(ScheduleExecutionStatus.running.explanation() == nil)

        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let next = try instant("2026-12-07T09:00:00-08:00")
        let line = try #require(ScheduleExecutionStatus.waitingForNextWorkday(startsAt: next)
            .explanation(timeZone: zone, locale: Locale(identifier: "en_US")))
        #expect(line.contains("Monday"))
        #expect(line.contains("9:00"))
    }

    @Test("Today's pause replaces normal states but never hides a problem")
    func pauseOverlay() {
        #expect(ScheduleExecutionStatus.running.applyingRemindersPause(true) == .remindersPausedToday)
        #expect(ScheduleExecutionStatus.waitingForActiveDisplay.applyingRemindersPause(true) == .remindersPausedToday)
        #expect(ScheduleExecutionStatus.running.applyingRemindersPause(false) == .running)
        #expect(ScheduleExecutionStatus.blocked(reason: nil).applyingRemindersPause(true) == .blocked(reason: nil))
        #expect(ScheduleExecutionStatus.setupNotFinished.applyingRemindersPause(true) == .setupNotFinished)
        #expect(ScheduleExecutionStatusSection.displayedStatus(source: nil, pausedToday: true) == nil)
    }

    // MARK: Production view structure

    @Test("Settings Schedule page binds the default and the pause to their owners")
    func settingsStructure() throws {
        let source = try source(at: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/GentleLoopSettingsView.swift")
        #expect(source.contains("selection: $draft.defaultStartPolicy"))
        #expect(source.contains(".onChange(of: draft.defaultStartPolicy)"))
        #expect(source.contains("scheduleDraftPersistence(domain: .executionPolicy)"))
        #expect(source.contains("RemindersPausedTodayToggle(store: store.remindersPause)"))
        let schedule = try #require(source.range(of: "private var scheduleForm: some View"))
        let cadence = try #require(source.range(of: "private var cadenceForm: some View"))
        #expect(source[schedule.lowerBound ..< cadence.lowerBound].contains("remindersSection"))
    }

    @Test("Schedule page shows the status above the grid, with no separate scheduled-breaks bar")
    func schedulePageStructure() throws {
        let source = try source(at: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/TodayWindowView.swift")
        #expect(!source.contains("ScheduledBreaksPlannerBar"))
        let status = try #require(source.range(of: "ScheduleExecutionStatusSection("))
        let grid = try #require(source.range(of: "CurrentWeekScheduleView("))
        #expect(status.lowerBound < grid.lowerBound)
        #expect(source.contains("onScheduleChanged?()"))
    }

    private func instant(_ text: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: text))
    }

    private func source(at relativePath: String) throws -> String {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: repositoryRoot.appending(path: relativePath), encoding: .utf8)
    }
}
