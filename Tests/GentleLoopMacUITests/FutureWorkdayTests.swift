import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A23 future Workday", .serialized) @MainActor
struct FutureWorkdayTests {
    @Test("one-date save is canonical, survives reopen, and preserves plans, today, past and recurrence")
    func exactDateRoundTrip() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        let snapshot = try f.service.load(for: f.tomorrow)
        try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_440), replacing: snapshot)
        let saved = try f.configuration()
        #expect(saved.revision == snapshot.configurationRevision + 1)
        #expect(saved.workdayRules == f.initial.workdayRules)
        #expect(try saved.workday(for: f.today) == f.regular)
        #expect(try saved.workday(for: .init(year: 2026, month: 9, day: 15)) == f.regular)
        #expect(try saved.workday(for: .init(year: 2026, month: 9, day: 18)) == f.regular)
        #expect(try f.repository.loadSnapshot().planDocuments == before.planDocuments)
        #expect(try f.repository.loadSnapshot().plannedOccurrences == before.plannedOccurrences)
        try f.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        let service = FutureWorkdayService(repository: reopened, clock: { f.clock.now }, timeZone: .gmt)
        let reread = try service.load(for: f.tomorrow)
        #expect(reread.workday.endMinute == 1_440)
        #expect(reread.timeZone.identifier == "America/Vancouver")
        #expect(try reopened.loadStoreMetadata().schemaVersion == 2)
    }

    @Test("past dates and a rollover into the past reject without mutation")
    func dateGuards() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        for now in ["2026-09-16T13:00:00Z", "2026-09-16T20:00:00Z"] {
            f.clock.now = instant(now)
            let snapshot = try f.service.load(for: .init(year: 2026, month: 9, day: 15)), before = try f.repository.loadSnapshot()
            #expect(throws: FutureWorkdayError.readOnlyDate) {
                try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: snapshot)
            }
            #expect(try f.repository.loadSnapshot() == before)
        }
        let snapshot = try f.service.load(for: f.tomorrow)
        f.clock.now = instant("2026-09-18T07:00:00Z")
        #expect(throws: FutureWorkdayError.readOnlyDate) {
            try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: snapshot)
        }
    }

    @Test("today's started Workday keeps its start; its end moves earlier or later, never to now or before")
    func todayWhileRunning() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        f.clock.now = instant("2026-09-16T17:00:00Z") // 10:00 in Vancouver, inside 9:00-18:00
        let before = try f.repository.loadSnapshot()
        for changed in [SelectedDayPlanWorkday(isEnabled: true, startMinute: 600, endMinute: 1_080),
                        .init(isEnabled: true, startMinute: 480, endMinute: 1_080),
                        .init(isEnabled: false, startMinute: 540, endMinute: 1_080)] {
            #expect(throws: FutureWorkdayError.startFixed) { try f.service.save(changed, replacing: f.service.load(for: f.today)) }
        }
        #expect(throws: FutureWorkdayError.endInPast) {
            try f.service.save(.init(isEnabled: true, startMinute: 540, endMinute: 600), replacing: f.service.load(for: f.today))
        }
        #expect(try f.repository.loadSnapshot() == before)
        try f.service.save(.init(isEnabled: true, startMinute: 540, endMinute: 900), replacing: f.service.load(for: f.today))
        #expect(try f.configuration().workday(for: f.today).endMinute == 900)
        try f.service.save(.init(isEnabled: true, startMinute: 540, endMinute: 1_200), replacing: f.service.load(for: f.today))
        #expect(try f.configuration().workday(for: f.today).endMinute == 1_200)
        #expect(try f.configuration().workday(for: f.tomorrow) == f.regular)
        // The block from 9:30 to 10:00 must stay inside the Workday.
        f.clock.now = instant("2026-09-16T16:00:00Z") // 9:00
        #expect(throws: FutureWorkdayError.conflicts(try f.plans.load(for: f.today).blocks.map(\.id))) {
            try f.service.save(.init(isEnabled: true, startMinute: 540, endMinute: 590), replacing: f.service.load(for: f.today))
        }
        // The editor presents the same rules.
        f.clock.now = instant("2026-09-16T17:00:00Z")
        let editor = FutureWorkdayEditor(service: f.service, snapshot: try f.service.load(for: f.today), now: f.clock.now)
        #expect(!editor.isReadOnly); #expect(editor.isToday); #expect(editor.startIsFixed)
        editor.draft.start = .init(minute: 600)
        #expect(editor.validationMessage != nil); #expect(!editor.canSave)
        editor.draft.start = .init(minute: 540); editor.draft.end = .init(minute: 600)
        #expect(editor.validationMessage == "End must be later than now.")
        editor.draft.end = .init(minute: 960)
        #expect(editor.canSave); #expect(editor.save())
        #expect(try f.configuration().workday(for: f.today).endMinute == 960)
    }

    @Test("before today's Workday begins its start may move, but not into the past")
    func todayBeforeStart() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        f.clock.now = instant("2026-09-16T13:00:00Z") // 6:00 in Vancouver
        let editor = FutureWorkdayEditor(service: f.service, snapshot: try f.service.load(for: f.today), now: f.clock.now)
        #expect(!editor.startIsFixed)
        #expect(throws: FutureWorkdayError.startFixed) {
            try f.service.save(.init(isEnabled: true, startMinute: 300, endMinute: 1_080), replacing: f.service.load(for: f.today))
        }
        try f.service.save(.init(isEnabled: true, startMinute: 480, endMinute: 1_080), replacing: f.service.load(for: f.today))
        #expect(try f.configuration().workday(for: f.today).startMinute == 480)
    }

    @Test("conflicts preserve every block; stale plan or configuration requires reload")
    func conflictsAndStaleness() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let snapshot = try f.service.load(for: f.tomorrow), before = try f.repository.loadSnapshot()
        #expect(throws: FutureWorkdayError.conflicts(snapshot.plan.blocks.map(\.id))) {
            try f.service.save(.init(isEnabled: true, startMinute: 610, endMinute: 1_080), replacing: snapshot)
        }
        #expect(try f.repository.loadSnapshot() == before)
        let added = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 900, endMinute: 930, note: "New block")
        try f.plans.save(blocks: snapshot.plan.blocks + [added], for: f.tomorrow, expectedRevision: snapshot.plan.revision, within: snapshot.workday)
        #expect(throws: FutureWorkdayError.staleSnapshot) {
            try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 800), replacing: snapshot)
        }
        let current = try f.service.load(for: f.tomorrow)
        var draft = GentleLoopConfigurationDraft(try f.configuration()); draft.cadence.focusMinutes += 1
        try f.store.save(draft.configuration())
        #expect(throws: FutureWorkdayError.staleSnapshot) {
            try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: current)
        }
        #expect(try f.plans.load(for: f.tomorrow).blocks.contains(added))
    }

    @Test("recurring edits start tomorrow, including enabled-day toggles and historic plans")
    func recurringCutoff() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        var draft = GentleLoopConfigurationDraft(try f.configuration())
        let wednesday = try #require(draft.workdays.firstIndex { $0.weekday == .wednesday })
        draft.workdays[wednesday].enabled = false
        draft.workdays[wednesday].startMinute = 700
        try f.store.save(draft.configuration())
        let changed = try f.configuration()
        #expect(try changed.workday(for: f.today) == f.regular)
        #expect(try changed.workday(for: .init(year: 2026, month: 9, day: 9)) == f.regular)
        #expect(try !changed.workday(for: .init(year: 2026, month: 9, day: 23)).isEnabled)
        #expect(try changed.workWindow(on: f.today, fallbackTimeZone: .gmt)?.startAt == instant("2026-09-16T16:00:00Z"))
        var conflicting = GentleLoopConfigurationDraft(changed)
        let thursday = try #require(conflicting.workdays.firstIndex { $0.weekday == .thursday })
        conflicting.workdays[thursday].enabled = false
        let before = try f.repository.loadSnapshot()
        #expect(throws: GentleLoopConfigurationStoreError.workdayConflicts([.init(date: f.tomorrow, blocks: try f.plans.load(for: f.tomorrow).blocks)])) { try f.store.save(conflicting.configuration()) }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("tracked and untracked per-date overrides survive later recurring edits")
    func overrideAndUntracked() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_100), replacing: f.service.load(for: f.tomorrow))
        var draft = GentleLoopConfigurationDraft(try f.configuration())
        let thursday = try #require(draft.workdays.firstIndex { $0.weekday == .thursday })
        draft.workdays[thursday].startMinute = 540; draft.workdays[thursday].endMinute = 900
        try f.store.save(draft.configuration())
        #expect(try f.service.load(for: f.tomorrow).workday.endMinute == 1_100)
        let saturday = SelectedDayPlanDate(year: 2026, month: 9, day: 19)
        try f.service.save(.init(isEnabled: true, startMinute: 540, endMinute: 1_080), replacing: f.service.load(for: saturday))
        #expect(try f.configuration().workday(for: saturday).isEnabled)
        #expect(try !f.configuration().workday(for: .init(year: 2026, month: 9, day: 26)).isEnabled)
        let friday = SelectedDayPlanDate(year: 2026, month: 9, day: 18)
        try f.service.save(.init(isEnabled: false, startMinute: 540, endMinute: 1_080), replacing: f.service.load(for: friday))
        let overrides = try #require(f.configuration().workdayCalendar?.dateSnapshots)
        var recurring = GentleLoopConfigurationDraft(try f.configuration())
        for index in recurring.workdays.indices { recurring.workdays[index].enabled = true }
        try f.store.save(recurring.configuration())
        #expect(try f.configuration().workdayCalendar?.dateSnapshots == overrides)
        #expect(try !f.configuration().workday(for: friday).isEnabled)
        #expect(try f.configuration().workWindow(on: friday, fallbackTimeZone: .gmt) == nil)
        #expect(try f.configuration().workday(for: saturday).isEnabled)
    }

    @Test("single-date toggles reject concrete conflicts, preserve disabled times, and survive reload")
    func toggleConflictsAndReload() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        let snapshot = try f.service.load(for: f.tomorrow)
        let conflicting = FutureWorkdayEditor(service: f.service, snapshot: snapshot, now: f.clock.now)
        conflicting.draft.isEnabled = false
        #expect(!conflicting.isReadOnly)
        #expect(conflicting.conflicts == snapshot.plan.blocks)
        #expect(conflicting.validationMessage?.contains("Turning off tracking") == true)
        #expect(!conflicting.canSave)
        #expect(throws: FutureWorkdayError.conflicts(snapshot.plan.blocks.map(\.id))) {
            try f.service.save(.init(isEnabled: false, startMinute: 540, endMinute: 1_080), replacing: snapshot)
        }
        #expect(try f.repository.loadSnapshot() == before)
        let friday = SelectedDayPlanDate(year: 2026, month: 9, day: 18)
        let editor = FutureWorkdayEditor(service: f.service, snapshot: try f.service.load(for: friday), now: f.clock.now)
        editor.draft.start.text = "invalid"
        editor.draft.isEnabled = false
        #expect(editor.canSave, "disabled dates retain their saved times instead of trapping invalid hidden text")
        #expect(editor.save())
        let disabled = try f.service.load(for: friday)
        #expect(!disabled.workday.isEnabled)
        #expect(disabled.workday.startMinute == 540)
        #expect(disabled.workday.endMinute == 1_080)
        #expect(try f.configuration().workday(for: f.today) == f.regular)
        try f.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        let service = FutureWorkdayService(repository: reopened, clock: { f.clock.now }, timeZone: .gmt)
        #expect(try service.load(for: friday) == disabled)
        let enabled = FutureWorkdayEditor(service: service, snapshot: try service.load(for: friday), now: f.clock.now)
        enabled.draft.isEnabled = true
        #expect(enabled.canSave)
        #expect(enabled.save())
        #expect(try service.load(for: friday).workday == f.regular)
        #expect(try service.load(for: f.today).workday == f.regular)
        #expect(try reopened.loadSnapshot().planDocuments == before.planDocuments)
    }

    @Test("shared endpoint resolves DST day length and refuses typed midnight or nonexistent time")
    func endpointsAndDST() throws {
        for (date, hours) in [(SelectedDayPlanDate(year: 2027, month: 3, day: 14), 23.0), (.init(year: 2026, month: 11, day: 1), 25.0)] {
            let f = try WorkdayFixture(zone: TimeZone(identifier: "America/Los_Angeles")!); defer { f.remove() }
            let snapshot = try f.service.load(for: date)
            let editor = FutureWorkdayEditor(service: f.service, snapshot: snapshot, now: f.clock.now)
            editor.draft.start = .init(minute: 0); editor.draft.endsAtDayBoundary = true
            #expect(editor.canSave); #expect(editor.save())
            let saved = try #require(f.configuration().workdayCalendar?.dateSnapshots.first)
            #expect(saved.endsAt.timeIntervalSince(saved.startsAt) == hours * 3_600)
            editor.draft.endsAtDayBoundary = false; editor.draft.end = .init(minute: 0)
            #expect(editor.validationMessage == "End must be later than Start.")
            editor.draft.end = .init(minute: 900); editor.draft.endsAtDayBoundary = true
            editor.draft.endsAtDayBoundary = false
            #expect(editor.draft.end.minute == 900)
            if hours == 23 {
                editor.draft.start = .init(minute: 150)
                #expect(editor.validationMessage?.contains("does not exist") == true)
            }
        }
    }

    @Test("dirty departure, Esc, discard and rollover share the production session boundary")
    func dirtyAndRollover() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let editor = FutureWorkdayEditor(service: f.service, snapshot: try f.service.load(for: f.tomorrow), now: f.clock.now)
        #expect(!editor.canSave); #expect(editor.requestClose())
        editor.draft.start = .init(minute: 500)
        let session = ScheduleInspectorSession(); session.workdayEditor = editor
        var departed = false
        session.requestDeparture { departed = true }
        #expect(editor.showsDiscard); #expect(!departed)
        #expect(!session.requestClose()); #expect(!editor.showsDiscard)
        session.requestDeparture { departed = true }; session.keepEditing()
        #expect(!departed); #expect(editor.draft.start.minute == 500)
        session.requestDeparture { departed = true }; session.discard()
        #expect(departed); #expect(session.workdayEditor == nil)
        editor.refresh(at: instant("2026-09-18T07:00:00Z"))
        #expect(editor.isReadOnly); #expect(!editor.canSave)
        editor.refresh(at: instant("2026-09-16T17:00:00Z"))
        #expect(editor.isReadOnly, "a backwards clock observation cannot reopen an expired editor")
    }

    @Test("failure retains draft and retries; stale reload keeps typed values and adds new conflicts")
    func failureAndReload() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let flaky = FailingWorkdayService(f.service)
        let editor = FutureWorkdayEditor(service: flaky, snapshot: try f.service.load(for: f.tomorrow), now: f.clock.now)
        editor.draft.start = .init(minute: 500)
        #expect(!editor.save()); #expect(editor.draft.start.minute == 500); #expect(editor.persistenceError != nil)
        #expect(editor.save())
        let stale = FutureWorkdayEditor(service: f.service, snapshot: try f.service.load(for: f.tomorrow), now: f.clock.now)
        stale.draft.end = .init(minute: 800)
        let plan = try f.plans.load(for: f.tomorrow)
        try f.plans.save(blocks: plan.blocks + [.init(id: UUID(), kind: .focus, startMinute: 850, endMinute: 900, note: "Conflict added")], for: f.tomorrow, expectedRevision: plan.revision, within: stale.snapshot.workday)
        #expect(!stale.save()); #expect(stale.requiresReload); #expect(!stale.canSave)
        stale.reload()
        #expect(stale.draft.end.minute == 800); #expect(stale.conflicts.count == 1); #expect(!stale.canSave)
    }

    @Test("reload after recurring disable retains the entered enable draft for explicit review")
    func staleUntrackedReload() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let friday = SelectedDayPlanDate(year: 2026, month: 9, day: 18)
        let editor = FutureWorkdayEditor(service: f.service, snapshot: try f.service.load(for: friday), now: f.clock.now)
        editor.draft.start = .init(minute: 500)
        var recurring = GentleLoopConfigurationDraft(try f.configuration())
        let index = try #require(recurring.workdays.firstIndex { $0.weekday == .friday })
        recurring.workdays[index].enabled = false
        try f.store.save(recurring.configuration())
        #expect(!editor.save()); #expect(editor.requiresReload)
        editor.reload()
        #expect(!editor.isReadOnly); #expect(editor.canSave)
        #expect(editor.validationMessage == nil)
        #expect(editor.draft.isEnabled)
        #expect(editor.draft.start.minute == 500)
        #expect(!editor.requestClose()); #expect(editor.showsDiscard)
        #expect(try !f.configuration().workday(for: friday).isEnabled)
        editor.showsDiscard = false
        #expect(editor.save())
        #expect(try f.configuration().workday(for: friday).isEnabled)
    }

    @Test("old payloads decode and unrelated changes never establish a calendar")
    func compatibilityAndUnrelatedChanges() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        let encoded = try JSONEncoder().encode(f.initial)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["workdayCalendar"] == nil)
        #expect(try JSONDecoder().decode(GentleLoopConfiguration.self, from: encoded).workdayCalendar == nil)
        let originalBytes = try #require(f.repository.loadSnapshot().runtime?.configuration)
        let scope = UUID()
        let bootstrap = try AppBootstrap.make(configuration: .live,
            liveClock: { .init(wallTime: f.clock.now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
            liveTimeZone: f.zone, liveDataStoreURL: f.root, makeID: UUID.init)
        #expect(bootstrap.store.configuration.workdayCalendar == nil)
        #expect(try f.repository.loadSnapshot().runtime?.configuration == originalBytes,
                "ordinary startup leaves existing configuration bytes untouched")
        var draft = GentleLoopConfigurationDraft(try f.configuration()); draft.cadence.focusMinutes += 1
        try f.store.save(draft.configuration())
        #expect(try f.configuration().workdayCalendar == nil)
        try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: f.service.load(for: f.tomorrow))
        let calendar = try #require(f.configuration().workdayCalendar)
        var next = GentleLoopConfigurationDraft(try f.configuration()); next.cadence.focusMinutes += 1
        try f.store.save(next.configuration())
        #expect(try f.configuration().workdayCalendar == calendar)
        var forgedDraft = GentleLoopConfigurationDraft(try f.configuration()); forgedDraft.cadence.focusMinutes += 1
        var forged = try forgedDraft.configuration(); forged.workdayCalendar = nil
        #expect(throws: GentleLoopConfigurationStoreError.staleRevision) { try f.store.save(forged) }
    }

    @Test("anchor date, not device date, controls writes and persisted anchor survives travel")
    func anchorCutoff() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        f.clock.now = instant("2026-09-17T06:59:00Z")
        let traveled = FutureWorkdayService(repository: f.repository, clock: { f.clock.now }, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        let before = try traveled.load(for: f.tomorrow)
        #expect(before.timeZone == f.zone, "existing plan anchor wins over device travel")
        try traveled.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: before)
        // Late on the anchor date (already the next day in Tokyo) the date is
        // still today and its end may move; at the anchor midnight it is past.
        f.clock.now = instant("2026-09-18T06:59:00Z")
        try traveled.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_440), replacing: traveled.load(for: f.tomorrow))
        f.clock.now = instant("2026-09-18T07:00:00Z")
        #expect(throws: FutureWorkdayError.readOnlyDate) {
            try traveled.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: traveled.load(for: f.tomorrow))
        }
    }

    @Test("CLI default authorization and reminder wiring share the persisted anchor across the date line")
    func travelingPlanConsumers() throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: f.service.load(for: f.tomorrow))
        f.clock.now = instant("2026-09-16T16:57:00Z")
        let plan = try f.plans.load(for: f.today)
        try f.plans.save(blocks: plan.blocks + [.init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 630, note: "Travel reminder")],
                         for: f.today, expectedRevision: plan.revision, within: f.regular)
        let deviceZone = TimeZone(identifier: "Asia/Tokyo")!
        #expect(WorkdayCalendar.date(at: f.clock.now, in: deviceZone) == f.tomorrow)
        let environment = try LocalPlanCommandEnvironment(dataStoreURL: f.root, now: { f.clock.now }, timeZone: deviceZone)
        defer { try? environment.close() }
        #expect(environment.selectedDate == f.today)
        #expect(try environment.proposalService.inspect(date: f.today).workday == f.regular)
        let tomorrow = try environment.proposalService.inspect(date: f.tomorrow)
        #expect(tomorrow.workday == .init(isEnabled: true, startMinute: 500, endMinute: 1_080))
        let scope = UUID()
        let bootstrap = try AppBootstrap.make(configuration: .live,
            liveClock: { .init(wallTime: f.clock.now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
            liveTimeZone: deviceZone, liveDataStoreURL: f.root, makeID: UUID.init)
        #expect(bootstrap.store.selectedPlanTimeZone == f.zone)
        #expect(bootstrap.store.planCommandService?.currentLocalDate() == f.today)
        let reminder = SelectedDayPlanReminderCoordinator(planService: try #require(bootstrap.store.planCommandService),
            timeZone: bootstrap.store.selectedPlanTimeZone, clock: { f.clock.now })
        try reminder.refresh()
        #expect(reminder.presentation == .headsUp)
        #expect(reminder.transitionIdentifier?.hasPrefix("2026-9-16:") == true)

        // A date-specific Workday starts at 08:20, earlier than the recurring rule.
        let request = PlanChangeRequest(date: f.tomorrow, operation: .create,
            block: .init(id: UUID(), kind: .focus, startMinute: 500, endMinute: 520, note: "Date override"))
        let proposal = try environment.proposalService.propose(request)
        #expect(proposal.summary.workday.startMinute == 500)
        f.clock.now = instant("2026-09-17T14:00:00Z") // Thursday, before the block starts.
        #expect(throws: PlanProposalServiceError.unsupportedDate(f.today)) {
            try environment.proposalService.inspect(date: f.today)
        }
        let result = try environment.proposalService.apply(
            proposalID: try #require(proposal.id), hash: try #require(proposal.hash), confirmationAcknowledged: true
        )
        #expect(result.plan.revision == tomorrow.plan.revision + 1)
        #expect(result.plan.blocks == tomorrow.plan.blocks + [request.block])
    }

    @Test("trusted wall watermark rejects rollback and malformed clock authority")
    func watermark() throws {
        let future = instant("2026-09-20T00:00:00Z")
        let data = try JSONEncoder().encode(["greatestTrustedWallTime": future])
        #expect(try WorkdayMutationPolicy.trustedNow(instant("2026-09-16T00:00:00Z"), session: data) == future)
        #expect(throws: (any Error).self) { try WorkdayMutationPolicy.trustedNow(future, session: Data()) }
    }

    @Test("all recurring days off still schedules and starts today's fixed window or a future override")
    func runtimeKeepsAuthoritativeWindows() async throws {
        for useFutureOverride in [false, true] {
            let f = try WorkdayFixture(empty: true); defer { f.remove() }
            f.clock.now = instant("2026-09-16T15:00:00Z")
            if useFutureOverride {
                let friday = SelectedDayPlanDate(year: 2026, month: 9, day: 18)
                try f.service.save(.init(isEnabled: true, startMinute: 480, endMinute: 1_020), replacing: f.service.load(for: friday))
            }
            let initial = try f.configuration()
            let scheduler = WorkdayWakeRecorder()
            let scope = UUID()
            let app = GentleLoopAppStore(
                sessionState: .init(activeIntent: nil, automation: .running, completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:]),
                timeline: try TodayTimelineSeedFactory.empty(at: f.clock.now, timeZone: f.zone), timeZone: f.zone,
                clock: { .init(wallTime: f.clock.now, continuousTime: .init(scopeID: scope, seconds: f.clock.now.timeIntervalSince1970)) },
                configuration: initial, configurationStore: f.store, runtimeScheduler: scheduler, makeID: UUID.init)
            await app.startRuntime()
            defer { app.stopRuntime() }
            var draft = GentleLoopConfigurationDraft(initial)
            for index in draft.workdays.indices { draft.workdays[index].enabled = false }
            try await app.updateConfiguration(draft.configuration())
            #expect(app.configuration.workdayRules.allSatisfy { !$0.enabled })
            if useFutureOverride {
                f.clock.now = instant("2026-09-18T14:00:00Z")
                await app.synchronizeRuntime()
            }
            #expect(app.sessionState.currentWorkdayInstanceID == nil)
            #expect(scheduler.delays.last == 3_600, "the preserved start must still have a runtime wake")
            f.clock.now = instant(useFutureOverride ? "2026-09-18T15:00:00Z" : "2026-09-16T16:00:00Z")
            await app.synchronizeRuntime()
            #expect(app.sessionState.activeIntent?.source == .routine)
            let id = try #require(app.sessionState.currentWorkdayInstanceID)
            let window = try #require(app.sessionState.workdayInstances.first { $0.id == id })
            #expect(window.startAt == f.clock.now)
            #expect(window.endAt == instant(useFutureOverride ? "2026-09-19T00:00:00Z" : "2026-09-17T01:00:00Z"))
        }
    }

    @Test("establishing authority preserves an already materialized current window")
    func establishedCurrentWindow() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        let rule = try f.initial.workdayRule(for: f.today)
        let instance = WorkdayInstance(id: UUID(), logicalWorkdayID: UUID(), ruleID: rule.id, ruleRevision: 0,
                                       lineageSegment: 0, localDayKey: f.today.storageKey,
                                       startAt: instant("2026-09-16T16:00:00Z"), endAt: instant("2026-09-17T00:00:00Z"),
                                       timeZoneIdentifier: f.zone.identifier, utcOffsetAtStart: -25_200)
        var state = SessionState(activeIntent: nil, automation: .running, completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:])
        state.workdayInstances = [instance]; state.currentWorkdayInstanceID = instance.id
        state.routineLogicalWorkdayID = instance.logicalWorkdayID
        let reading = ClockReading(wallTime: f.clock.now, continuousTime: .init(scopeID: UUID(), seconds: 1_000))
        let session = SessionSnapshot(state: state, lastDurableObservation: reading, greatestTrustedWallTime: f.clock.now,
                                      processLifecycle: .running, timeZoneIdentifier: f.zone.identifier)
        let before = try f.repository.loadSnapshot()
        let sessionData = try JSONEncoder().encode(session)
        try f.repository.install(.init(plannedOccurrences: before.plannedOccurrences, actualIntervals: [],
            runtime: .init(deviceID: f.identity, configuration: try JSONEncoder().encode(f.initial), session: sessionData, onboarding: nil, activeExecutionID: nil),
            quarantine: [], planDocuments: before.planDocuments, deviceIdentities: before.deviceIdentities))
        try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: f.service.load(for: f.tomorrow))
        #expect(try f.configuration().workday(for: f.today).endMinute == 1_020)
        #expect(try f.repository.loadSnapshot().runtime?.session == sessionData)
        #expect(try f.configuration().workdayCalendar?.dateSnapshots.count == 2)
        #expect(try f.configuration().workWindow(on: f.today, fallbackTimeZone: .gmt)?.endAt == instance.endAt)
    }

    @Test("competing repository writers commit only one revision")
    func competingWrites() async throws {
        let f = try WorkdayFixture(); defer { f.remove() }
        let peer = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? peer.shutdown() }
        let snapshot = try f.service.load(for: f.tomorrow)
        let services = [f.service, FutureWorkdayService(repository: peer, clock: { f.clock.now }, timeZone: f.zone)]
        let results = await withTaskGroup(of: Bool.self) { group in
            for (offset, service) in services.enumerated() {
                group.addTask {
                    do {
                        try service.save(.init(isEnabled: true, startMinute: 500 + offset, endMinute: 1_080), replacing: snapshot)
                        return true
                    } catch { return false }
                }
            }
            var values: [Bool] = []
            for await value in group { values.append(value) }
            return values
        }
        #expect(results.filter { $0 }.count == 1)
        #expect(try f.configuration().revision == snapshot.configurationRevision + 1)
        #expect(try f.configuration().workdayCalendar?.dateSnapshots.count == 1)
        #expect(try f.plans.load(for: f.tomorrow) == snapshot.plan)
    }

    @Test("only evidence-free initial onboarding may establish today; retries and absent evidence cannot")
    func initialEstablishment() throws {
        let f = try WorkdayFixture(empty: true); defer { f.remove() }
        let fresh = GentleLoopConfiguration.fresh { UUID() }
        let progress = OnboardingProgress.fresh(configuration: fresh, launchAtLoginEnabled: false)
        func install(_ configuration: GentleLoopConfiguration, onboarding: Data?) throws {
            try f.repository.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: .init(deviceID: f.identity, configuration: try JSONEncoder().encode(configuration), session: nil, onboarding: onboarding, activeExecutionID: nil), quarantine: [], deviceIdentities: [.init(deviceID: f.identity, createdAt: f.clock.now)]))
        }
        try install(fresh, onboarding: JSONEncoder().encode(progress))
        var first = GentleLoopConfigurationDraft(fresh)
        let wednesday = try #require(first.workdays.firstIndex { $0.weekday == .wednesday })
        first.workdays[wednesday].enabled = true
        try f.store.save(first.configuration())
        #expect(try f.configuration().workday(for: f.today).isEnabled)
        var retry = GentleLoopConfigurationDraft(try f.configuration()); retry.workdays[wednesday].startMinute = 600
        try f.store.save(retry.configuration())
        #expect(try f.configuration().workday(for: f.today).startMinute == 540)
        // An all-disabled legacy configuration with missing onboarding is not proof of first setup.
        let other = try WorkdayFixture(empty: true); defer { other.remove() }
        try other.repository.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: .init(deviceID: other.identity, configuration: try JSONEncoder().encode(fresh), session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [], deviceIdentities: [.init(deviceID: other.identity, createdAt: other.clock.now)]))
        try other.store.save(first.configuration())
        #expect(try !other.configuration().workday(for: other.today).isEnabled)
    }

    @Test("a preview derives the Workday a save would commit from the same evidence, and writes nothing")
    func projectedCommitMatchesSave() throws {
        let fresh = GentleLoopConfiguration.fresh { UUID() }
        let onboarding = try JSONEncoder().encode(
            OnboardingProgress.fresh(configuration: fresh, launchAtLoginEnabled: false))
        var draft = GentleLoopConfigurationDraft(fresh)
        for weekday in [Weekday.wednesday, .thursday] {
            let index = try #require(draft.workdays.firstIndex { $0.weekday == weekday })
            draft.workdays[index].enabled = true
            draft.workdays[index].startMinute = 540
            draft.workdays[index].endMinute = 1_080
        }
        let edit = try draft.configuration()
        // Only unfinished setup with no other evidence makes the edit today's
        // Workday. Missing setup progress, recorded Actual or a saved plan
        // each mean earlier use, so the same edit begins tomorrow.
        enum Evidence: CaseIterable { case setupOnly, noSetupProgress, actual, savedPlan }
        for evidence in Evidence.allCases {
            let f = try WorkdayFixture(empty: true); defer { f.remove() }
            if evidence == .savedPlan {
                // Saved under the fixture's workweek, then the Workday is cleared.
                try f.plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600, note: "Focused work")],
                                 for: f.tomorrow, expectedRevision: 0, within: f.regular)
                try f.store.replaceForReset(fresh)
                try f.repository.updateOnboarding(onboarding)
            } else {
                let actual = evidence == .actual
                    ? [M3ActualInterval(executionID: UUID(), kind: .focus, startedAt: f.clock.now.addingTimeInterval(-7_200),
                                        endedAt: f.clock.now.addingTimeInterval(-3_600), plannedOccurrenceID: nil)]
                    : []
                try f.repository.install(.init(plannedOccurrences: [], actualIntervals: actual, runtime: .init(deviceID: f.identity, configuration: try JSONEncoder().encode(fresh), session: nil, onboarding: evidence == .noSetupProgress ? nil : onboarding, activeExecutionID: nil), quarantine: [], deviceIdentities: [.init(deviceID: f.identity, createdAt: f.clock.now)]))
            }
            let before = try f.repository.loadSnapshot()
            let preview = try f.store.projectedCommit(edit)
            #expect(try f.repository.loadSnapshot() == before, "\(evidence)")
            #expect(try preview.workday(for: f.today).isEnabled == (evidence == .setupOnly), "\(evidence)")
            #expect(try f.store.saveCommitted(edit) == preview, "\(evidence)")
        }
    }
}

@MainActor private final class WorkdayWakeRecorder: RuntimeWakeScheduling {
    var delays: [TimeInterval] = []
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        delays.append(delay); return Token()
    }
    private final class Token: RuntimeWakeCancellation { func cancel() {} }
}
private final class WorkdayClock: @unchecked Sendable { var now = instant("2026-09-16T17:00:00Z") }
private final class FailingWorkdayService: FutureWorkdayEditing {
    let base: FutureWorkdayService; var fails = true
    init(_ base: FutureWorkdayService) { self.base = base }
    func load(for date: SelectedDayPlanDate) throws -> FutureWorkdayEditSnapshot { try base.load(for: date) }
    func save(_ workday: SelectedDayPlanWorkday, replacing snapshot: FutureWorkdayEditSnapshot) throws
        -> GentleLoopConfiguration {
        if fails { fails = false; throw FutureWorkdayError.unavailable }
        return try base.save(workday, replacing: snapshot)
    }
}
private struct WorkdayFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a23-test-\(UUID())")
    let identity = UUID(), clock = WorkdayClock()
    let zone: TimeZone
    let today = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
    let tomorrow = SelectedDayPlanDate(year: 2026, month: 9, day: 17)
    let regular = SelectedDayPlanWorkday(isEnabled: true, startMinute: 540, endMinute: 1_080)
    let repository: CoreDataM3DataRepository
    let initial: GentleLoopConfiguration
    var storeURL: URL { root.appending(path: M3DataBootstrap.storeFilename) }
    var store: M3GentleLoopConfigurationStore { .init(repository: repository, observationClock: { clock.now }, timeZone: zone) }
    var service: FutureWorkdayService { .init(repository: repository, clock: { clock.now }, timeZone: zone) }
    var plans: PlanCommandService {
        .init(store: M3SelectedDayPlanStore(repository: repository, timeZone: zone),
              workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: store))
    }
    init(empty: Bool = false, zone: TimeZone = TimeZone(identifier: "America/Vancouver")!, legacy: Bool = false) throws {
        self.zone = zone
        let rules = Weekday.allCases.map { WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: $0 != .saturday, localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 18, minute: 0)) }
        initial = .init(workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
                        workdayCalendar: legacy ? nil : .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: M3DataBootstrap.storeFilename))
        try repository.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(initial), session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [], deviceIdentities: [.init(deviceID: identity, createdAt: clock.now)]))
        if !empty {
            for date in [today, tomorrow] {
                let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600, note: "Focused work")
                if legacy {
                    // Preserve the pre-calendar, nil-evidence input for compatibility tests.
                    let plan = SelectedDayPlan(date: date, revision: 1, blocks: [block])
                    let before = try repository.loadSnapshot()
                    let row = M3PlannedOccurrence(occurrenceID: block.id, dateKey: date.storageKey, planRevision: 1, kind: .focus,
                        startsAt: try SelectedDayPlanTime.instant(on: date, minute: block.startMinute, in: zone),
                        endsAt: try SelectedDayPlanTime.instant(on: date, minute: block.endMinute, in: zone),
                        anchorTimeZoneIdentifier: zone.identifier)
                    try repository.install(.init(plannedOccurrences: before.plannedOccurrences + [row], actualIntervals: [],
                        runtime: before.runtime, quarantine: [],
                        planDocuments: before.planDocuments + [.init(dateKey: date.storageKey, payload: try JSONEncoder().encode(plan))],
                        deviceIdentities: before.deviceIdentities))
                } else {
                    try plans.save(blocks: [block], for: date, expectedRevision: 0, within: regular)
                }
            }
        }
    }
    func configuration() throws -> GentleLoopConfiguration { try #require(try store.load()) }
    func remove() { try? repository.shutdown(); try? FileManager.default.removeItem(at: root) }
}
private func instant(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

// MARK: - Mixed historical plan anchors

extension FutureWorkdayTests {
    @Test("Mixed Vancouver and Tokyo history stays readable through Schedule and explicit-date CLI without write authority")
    func mixedHistoricalAnchorsStayReadable() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let travel = try f.installTokyoHistory()
        let before = try f.repository.loadSnapshot()
        #expect(Set(before.plannedOccurrences.map(\.anchorTimeZoneIdentifier)) == [f.zone.identifier, f.tokyo.identifier])
        #expect(try f.configuration().workdayCalendar == nil)

        let zones = try f.service.planTimeZones()
        #expect(zones.displayTimeZone == f.zone)
        #expect(zones.writeTimeZone == nil)
        #expect(throws: FutureWorkdayError.unavailable) { try f.service.anchorTimeZone() }

        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let plans = try #require(bootstrap.store.planCommandService, "a mixed store still offers its read path")
        #expect(!plans.permitsAuthoring)
        #expect(bootstrap.store.selectedPlanTimeZone == f.zone)
        #expect(plans.currentLocalDate() == f.today)
        #expect(try plans.load(for: f.travelDate).blocks == travel.blocks)
        #expect(try plans.load(for: f.today).blocks.map(\.note) == ["Focused work"])
        #expect(try plans.editability(for: f.tomorrow) == .pastDay)

        let week = try CurrentWeekScheduleState.load(service: plans, now: f.clock.now, timeZone: bootstrap.store.selectedPlanTimeZone)
        #expect(!week.permitsAuthoring)
        let travelDay = try #require(week.days.first { $0.id == f.travelDate })
        #expect(travelDay.plan.blocks == travel.blocks)
        #expect(ScheduleBlockInspector.create(service: plans, day: travelDay, at: 900, timeZone: week.timeZone, now: f.clock.now) == nil)
        #expect(ScheduleBlockInspector.edit(service: plans, day: travelDay, block: travel.blocks[0], timeZone: week.timeZone, now: f.clock.now) == nil)

        // A FutureWorkday read shows the original plan and Workday in the zone
        // the date was authored in (else the display zone); save still refuses.
        let travelSnapshot = try f.service.load(for: f.travelDate)
        #expect(travelSnapshot.plan.blocks == travel.blocks)
        #expect(travelSnapshot.plan.revision == travel.revision)
        #expect(travelSnapshot.workday == f.regular)
        #expect(travelSnapshot.timeZone == f.tokyo)
        let todaySnapshot = try f.service.load(for: f.today)
        #expect(todaySnapshot.plan.blocks.map(\.note) == ["Focused work"])
        #expect(todaySnapshot.timeZone == f.zone)
        #expect(try f.service.load(for: SelectedDayPlanDate(year: 2026, month: 9, day: 21)).timeZone == f.zone)
        #expect(throws: FutureWorkdayError.unavailable) {
            try f.service.save(.init(isEnabled: true, startMinute: 600, endMinute: 1_080), replacing: travelSnapshot)
        }

        let cli = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: f.travelDate,
                                                  now: { f.clock.now }, timeZone: f.tokyo)
        #expect(cli.selectedDate == f.travelDate)
        #expect(try cli.proposalService.inspect(date: f.travelDate).plan.blocks == travel.blocks)
        #expect(try cli.proposalService.inspect(date: f.travelDate).workday == f.regular)

        let after = try f.repository.loadSnapshot()
        #expect(after.planDocuments == before.planDocuments)
        #expect(after.plannedOccurrences == before.plannedOccurrences)
        #expect(after.runtime?.configuration == before.runtime?.configuration)
    }

    @Test("Mixed history refuses App, CLI proposal, stale-writer, retry and calendar writes and keeps every anchor")
    func mixedHistoricalAnchorsRefuseWrites() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let added = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 780, endMinute: 810, note: "Afternoon reset")
        // A CLI instance resolves while the store still has one anchor.
        let staleCLI = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: f.tomorrow,
                                                       now: { f.clock.now }, timeZone: f.zone)
        let proposal = try staleCLI.proposalService.propose(PlanChangeRequest(date: f.tomorrow, operation: .create, block: added))
        let staleWriter = f.plans
        let travel = try f.installTokyoHistory()
        let before = try f.repository.loadSnapshot()

        let app = try #require(try f.bootstrap(deviceZone: f.zone).store.planCommandService)
        let tomorrow = try app.load(for: f.tomorrow)
        #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
            try app.save(blocks: tomorrow.blocks + [added], for: f.tomorrow, expectedRevision: tomorrow.revision, within: f.regular)
        }
        #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
            try app.delete(travel.blocks[0], for: f.travelDate, expectedRevision: travel.revision, within: f.regular)
        }

        let readOnlyCLI = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: f.tomorrow,
                                                          now: { f.clock.now }, timeZone: f.tokyo)
        #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
            try readOnlyCLI.proposalService.propose(PlanChangeRequest(date: f.tomorrow, operation: .create, block: added))
        }
        let proposalID = try #require(proposal.id), proposalHash = try #require(proposal.hash)
        for cli in [readOnlyCLI, staleCLI] {
            #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
                try cli.proposalService.apply(proposalID: proposalID, hash: proposalHash, confirmationAcknowledged: true)
            }
        }

        // Writers that resolved before the history became mixed, or in another
        // zone, still meet the committed-state check. Retrying cannot pass it.
        let tokyoWriter = PlanCommandService(
            store: M3SelectedDayPlanStore(repository: f.repository, timeZone: f.tokyo),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: f.store))
        for _ in 0..<2 {
            for writer in [staleWriter, tokyoWriter] {
                #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
                    try writer.save(blocks: tomorrow.blocks + [added], for: f.tomorrow,
                                    expectedRevision: tomorrow.revision, within: f.regular)
                }
                #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
                    try writer.save(blocks: [], for: f.travelDate, expectedRevision: travel.revision, within: f.regular)
                }
            }
        }

        var recurring = GentleLoopConfigurationDraft(try f.configuration())
        recurring.workdays[0].startMinute += 10
        #expect(throws: FutureWorkdayError.unavailable) { try f.store.save(recurring.configuration()) }
        let loaded = try f.service.load(for: f.tomorrow)
        #expect(loaded.plan.blocks == tomorrow.blocks)
        #expect(loaded.timeZone == f.zone)
        #expect(throws: FutureWorkdayError.unavailable) {
            try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: loaded)
        }
        let forgedSnapshot = FutureWorkdayEditSnapshot(date: f.tomorrow, configurationRevision: try f.configuration().revision,
                                                       plan: tomorrow, workday: f.regular, timeZone: f.zone)
        #expect(throws: FutureWorkdayError.unavailable) {
            try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: forgedSnapshot)
        }

        let after = try f.repository.loadSnapshot()
        #expect(after.plannedOccurrences == before.plannedOccurrences)
        #expect(after.planDocuments == before.planDocuments)
        #expect(after.runtime?.configuration == before.runtime?.configuration)
        #expect(try f.configuration().workdayCalendar == nil)

        // A write that cannot re-time plans or establish a calendar still saves.
        var appearance = GentleLoopConfigurationDraft(try f.configuration())
        appearance.appearance = .dark
        try f.store.save(appearance.configuration())
        #expect(try f.configuration().appearance == .dark)
        #expect(try f.configuration().workdayCalendar == nil)
        #expect(try f.repository.loadSnapshot().plannedOccurrences == before.plannedOccurrences)
    }

    @Test("A writer in a second zone cannot turn single-anchor history into mixed history")
    func secondAnchorIsRefused() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let before = try f.repository.loadSnapshot()
        let tokyoWriter = PlanCommandService(
            store: M3SelectedDayPlanStore(repository: f.repository, timeZone: f.tokyo),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: f.store))
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 640, endMinute: 670, note: "Travel fixture")
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try tokyoWriter.save(blocks: [block], for: f.travelDate, expectedRevision: 0, within: f.regular)
        }
        #expect(try f.repository.loadSnapshot() == before)
        try f.plans.save(blocks: [block], for: f.travelDate, expectedRevision: 0, within: f.regular)
        #expect(Set(try f.repository.loadSnapshot().plannedOccurrences.map(\.anchorTimeZoneIdentifier)) == [f.zone.identifier])
    }

    @Test("Clients opened before another zone established the Workday calendar cannot write, even by clearing a date")
    func staleClientsMeetEstablishedCalendar() throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-15T15:00:00Z")
        let target = f.travelDate
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 650, endMinute: 680, note: "Friday focus")
        // Both resolve the empty store's Vancouver fallback before any anchor exists.
        let oldCLI = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: target,
                                                     now: { f.clock.now }, timeZone: f.zone)
        let proposal = try oldCLI.proposalService.propose(PlanChangeRequest(date: target, operation: .create, block: block))
        // The App's plan service as bootstrap builds it, without starting a live
        // session: a session would record Vancouver and anchor the store.
        let oldApp = PlanCommandService(
            store: M3SelectedDayPlanStore(repository: f.repository, timeZone: f.zone, observationClock: { f.clock.now }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: f.store),
            editPolicy: .unstarted(now: { f.clock.now }, timeZoneIdentifier: f.zone.identifier))
        #expect(oldApp.permitsAuthoring)
        let unanchored = try f.repository.loadSnapshot()
        #expect(unanchored.plannedOccurrences.isEmpty)
        #expect(unanchored.runtime?.session == nil)
        #expect(try f.configuration().workdayCalendar == nil)

        // A Tokyo instance establishes the calendar by editing Thursday's Workday.
        let author = FutureWorkdayService(repository: f.repository, clock: { f.clock.now }, timeZone: f.tokyo)
        try author.save(.init(isEnabled: true, startMinute: 580, endMinute: 1_040), replacing: author.load(for: f.tomorrow))
        #expect(try f.configuration().workdayCalendar?.anchorTimeZoneIdentifier == f.tokyo.identifier)
        let established = try f.repository.loadSnapshot()

        let proposalID = try #require(proposal.id), proposalHash = try #require(proposal.hash)
        for _ in 0..<2 {
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try oldCLI.proposalService.apply(proposalID: proposalID, hash: proposalHash, confirmationAcknowledged: true)
            }
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try oldApp.save(blocks: [block], for: target, expectedRevision: 0, within: f.regular)
            }
        }
        #expect(try f.repository.loadSnapshot() == established)

        // A client opened now resolves the calendar anchor even on a Vancouver device.
        let fresh = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: target,
                                                    now: { f.clock.now }, timeZone: f.zone)
        let current = try fresh.proposalService.propose(PlanChangeRequest(date: target, operation: .create, block: block))
        let currentID = try #require(current.id), currentHash = try #require(current.hash)
        _ = try fresh.proposalService.apply(proposalID: currentID, hash: currentHash, confirmationAcknowledged: true)
        let friday = try oldApp.load(for: target)
        let written = try f.repository.loadSnapshot()
        let occurrences = written.plannedOccurrences.filter { $0.dateKey == target.storageKey }
        #expect(occurrences.count == 1)
        #expect(occurrences.first?.anchorTimeZoneIdentifier == f.tokyo.identifier)
        let tokyoStart = try SelectedDayPlanTime.instant(on: target, minute: 650, in: f.tokyo)
        #expect(occurrences.first?.startsAt == tokyoStart)

        // Clearing every block writes no occurrence; the stale zone still counts.
        #expect(friday.blocks.count == 1)
        for writer in [oldApp, f.plans] {
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try writer.save(blocks: [], for: target, expectedRevision: friday.revision, within: f.regular)
            }
        }
        #expect(try f.repository.loadSnapshot() == written)
    }

    @Test("The production week keeps authored civil minutes and names each day and block authored in another zone")
    func mixedWeekNamesAuthoredZones() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let travel = try f.installTokyoHistory()
        let sunday = SelectedDayPlanDate(year: 2026, month: 9, day: 20)
        let mixed = try f.installMixedDay(sunday)
        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let plans = try #require(bootstrap.store.planCommandService)
        let workdays = try #require(bootstrap.store.futureWorkdayService)

        // The anchor read is ranged: it returns only the requested dates.
        let travelAnchors = try workdays.authoredTimeZones(from: f.travelDate, through: f.travelDate)
        #expect(Set(travelAnchors.keys) == [f.travelDate])
        #expect(travelAnchors[f.travelDate] == Dictionary(uniqueKeysWithValues: travel.blocks.map { ($0.id, f.tokyo.identifier) }))
        let nearby = try workdays.authoredTimeZones(from: f.today, through: f.tomorrow)
        #expect(Set(nearby.keys) == [f.today, f.tomorrow])
        #expect(nearby.values.allSatisfy { Set($0.values) == [f.zone.identifier] })

        // The same inputs the Today window hands the Schedule view.
        let grid = CurrentWeekScheduleView.gridTimeZoneIdentifier(
            configuration: bootstrap.store.configuration, workdayService: bootstrap.store.futureWorkdayService,
            fallback: "UTC")
        #expect(grid == f.zone.identifier)
        let week = try CurrentWeekScheduleView.loadState(
            service: plans, workdayService: bootstrap.store.futureWorkdayService,
            timeZone: try #require(TimeZone(identifier: grid)), now: f.clock.now)
        #expect(!week.permitsAuthoring)

        // Friday's Tokyo minutes stay 10:40 and say they are Tokyo times.
        let friday = try #require(week.days.first { $0.id == f.travelDate })
        #expect(friday.plan.blocks == travel.blocks)
        #expect(friday.plan.blocks.map(\.startMinute) == [640, 670])
        #expect(week.dayTimeZoneNote(friday) == "Asia/Tokyo time")
        #expect(week.dayAccessibilityLabel(friday).contains(", Asia/Tokyo time, read only"))
        for block in friday.plan.blocks {
            let range = CurrentWeekScheduleState.timeRange(start: block.startMinute, end: block.endMinute)
            #expect(week.blockTimeLabel(block, on: friday) == "\(range) Asia/Tokyo")
            #expect(week.blockAccessibilityLabel(block, on: friday).contains("\(range), Asia/Tokyo time, read only"))
        }

        // A day whose blocks carry two anchors says so, and each block keeps its own.
        let mixedDay = try #require(week.days.first { $0.id == sunday })
        #expect(mixedDay.plan.blocks == mixed.blocks)
        #expect(week.dayTimeZoneNote(mixedDay) == "Mixed time zones")
        #expect(week.dayAccessibilityLabel(mixedDay).contains(", Mixed time zones, "))
        let tokyoBlock = mixed.blocks[0], vancouverBlock = mixed.blocks[1]
        #expect(week.blockTimeLabel(tokyoBlock, on: mixedDay)
            == "\(CurrentWeekScheduleState.timeRange(start: 600, end: 630)) Asia/Tokyo")
        #expect(week.blockAccessibilityLabel(tokyoBlock, on: mixedDay).contains("Asia/Tokyo time"))
        #expect(week.blockTimeLabel(vancouverBlock, on: mixedDay) == CurrentWeekScheduleState.timeRange(start: 840, end: 870))
        #expect(!week.blockAccessibilityLabel(vancouverBlock, on: mixedDay).contains("Asia/Tokyo"))

        // The header names the grid zone first, then every exception.
        let header = week.timeZoneLabel(grid)
        #expect(header.hasPrefix("America/Vancouver · "))
        #expect(header.components(separatedBy: " · ").count == 3)
        #expect(header.contains(": Asia/Tokyo time"))
        #expect(header.contains(": Mixed time zones"))

        // A short foreign block hides its time row, yet its first row and
        // hover text still name the authored zone, whatever its note says.
        let layout = CurrentWeekScheduleLayout(viewport: CGSize(width: 1_000, height: 700))
        #expect(layout.blockFrame(tokyoBlock).height < CurrentWeekScheduleLayout.blockTimeRowMinimumHeight)
        let tokyoRange = CurrentWeekScheduleState.timeRange(start: 600, end: 630)
        let face = week.blockFace(tokyoBlock, on: mixedDay)
        #expect(face == .init(title: "Morning review", timeLabel: "\(tokyoRange) Asia/Tokyo",
                              zoneBadge: "Tokyo", help: "\(tokyoRange), Asia/Tokyo time"))
        #expect(week.blockHelp(tokyoBlock, on: mixedDay, text: .title) == "Focus: Morning review, \(tokyoRange), Asia/Tokyo time")
        #expect(week.blockHelp(tokyoBlock, on: mixedDay, text: .titleAndTime) == "\(tokyoRange), Asia/Tokyo time")
        let untitled = SelectedDayPlanBlock(id: tokyoBlock.id, kind: .focus, startMinute: 600, endMinute: 630, note: "")
        #expect(week.blockFace(untitled, on: mixedDay)
            == .init(title: "Focus", timeLabel: "\(tokyoRange) Asia/Tokyo", zoneBadge: "Tokyo", help: "\(tokyoRange), Asia/Tokyo time"))
        for block in friday.plan.blocks {
            let range = CurrentWeekScheduleState.timeRange(start: block.startMinute, end: block.endMinute)
            #expect(week.blockFace(block, on: friday).zoneBadge == "Tokyo")
            #expect(week.blockFace(block, on: friday).help == "\(range), Asia/Tokyo time")
        }
        let vancouverFace = week.blockFace(vancouverBlock, on: mixedDay)
        #expect(vancouverFace.zoneBadge == nil)
        #expect(vancouverFace.help == nil)
        let shortRest = SelectedDayPlanBlock(id: vancouverBlock.id, kind: .rest, startMinute: 780, endMinute: 785, note: "")
        #expect(week.blockHelp(shortRest, on: mixedDay, text: .none)
            == "Rest, \(CurrentWeekScheduleState.timeRange(start: 780, end: 785))")
        #expect(week.blockHelp(shortRest, on: mixedDay, text: .titleAndTime) == nil)
        #expect(CurrentWeekScheduleState.zoneBadge("America/Argentina/Buenos_Aires") == "Buenos Aires")
        #expect(CurrentWeekScheduleState.zoneBadge("UTC") == "UTC")

        // Vancouver-authored days carry no zone note.
        let today = try #require(week.days.first { $0.id == f.today })
        #expect(week.dayTimeZoneNote(today) == nil)
        for block in today.plan.blocks {
            #expect(week.blockTimeLabel(block, on: today) == CurrentWeekScheduleState.timeRange(start: block.startMinute, end: block.endMinute))
            #expect(!week.blockAccessibilityLabel(block, on: today).contains("Asia/Tokyo"))
        }
    }

    @Test("An ordinary single-zone week reads and labels exactly as without anchors")
    func singleZoneWeekLabelsUnchanged() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let plans = try #require(bootstrap.store.planCommandService)
        let grid = CurrentWeekScheduleView.gridTimeZoneIdentifier(
            configuration: bootstrap.store.configuration, workdayService: bootstrap.store.futureWorkdayService,
            fallback: "UTC")
        let zone = try #require(TimeZone(identifier: grid))
        let anchored = try CurrentWeekScheduleView.loadState(
            service: plans, workdayService: bootstrap.store.futureWorkdayService, timeZone: zone, now: f.clock.now)
        let plain = try CurrentWeekScheduleState.load(service: plans, now: f.clock.now, timeZone: zone)
        #expect(anchored.permitsAuthoring)
        #expect(anchored.timeZoneLabel(grid) == grid)
        #expect(anchored.days.map(\.plan) == plain.days.map(\.plan))
        #expect(anchored.days.contains { !$0.blockTimeZones.isEmpty }, "the production read supplies anchors")
        for (day, plainDay) in zip(anchored.days, plain.days) {
            #expect(anchored.dayTimeZoneNote(day) == nil)
            #expect(anchored.dayAccessibilityLabel(day) == plain.dayAccessibilityLabel(plainDay))
            for block in day.plan.blocks {
                #expect(anchored.blockTimeLabel(block, on: day) == CurrentWeekScheduleState.timeRange(start: block.startMinute, end: block.endMinute))
                #expect(anchored.blockFace(block, on: day).zoneBadge == nil)
                #expect(anchored.blockFace(block, on: day).help == nil)
                #expect(anchored.blockAccessibilityLabel(block, on: day) == plain.blockAccessibilityLabel(block, on: plainDay))
            }
        }
    }

    @Test("Reminders follow persisted occurrence instants and withhold days authored in another zone")
    func mixedHistoricalAnchorsWithholdMismatchedReminders() throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        let today = try f.plans.load(for: f.today)
        try f.plans.save(blocks: today.blocks + [.init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 630, note: "Rest")],
                         for: f.today, expectedRevision: today.revision, within: f.regular)
        _ = try f.installTokyoHistory()
        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let plans = try #require(bootstrap.store.planCommandService)
        let zone = bootstrap.store.selectedPlanTimeZone
        let timing = try #require(bootstrap.store.selectedPlanOccurrenceTiming)
        func coordinator(_ zone: TimeZone, gated: Bool = true) -> SelectedDayPlanReminderCoordinator {
            SelectedDayPlanReminderCoordinator(planService: plans, timeZone: zone, clock: { f.clock.now },
                                               occurrenceTiming: gated ? timing : nil)
        }

        // Vancouver-authored today is still reminded in its own zone.
        f.clock.now = instant("2026-09-16T16:57:00Z")
        let vancouver = coordinator(zone)
        try vancouver.refresh()
        #expect(vancouver.presentation == .headsUp)

        // Tokyo-authored minutes read on the Vancouver date would be the wrong
        // instants: the ungated control would remind, the App coordinator does not.
        f.clock.now = instant("2026-09-18T18:07:00Z")
        let ungated = coordinator(zone, gated: false)
        try ungated.refresh()
        #expect(ungated.presentation == .headsUp, "control: minute projection alone would re-time Tokyo history")
        try vancouver.refresh()
        #expect(vancouver.presentation == .none)
        #expect(vancouver.transitionStatus == .ineligible)
        #expect(vancouver.lastDeliveries.isEmpty)

        // The same persisted instants are honored where they were authored.
        f.clock.now = instant("2026-09-18T02:07:00Z")
        let tokyo = coordinator(f.tokyo)
        try tokyo.refresh()
        #expect(tokyo.presentation == .headsUp)
        #expect(tokyo.transitionIdentifier?.hasPrefix("2026-9-18:") == true)
    }

    @Test("Single-anchor, empty and calendar-governed stores keep their write authority while the device travels")
    func unambiguousStoresKeepWriteAuthority() throws {
        let added = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 780, endMinute: 810, note: "Afternoon reset")
        for kind in ["single", "empty", "calendar"] {
            let f = try WorkdayFixture(empty: kind == "empty", legacy: true); defer { f.remove() }
            f.clock.now = instant("2026-09-16T15:00:00Z")
            if kind == "calendar" {
                try f.service.save(.init(isEnabled: true, startMinute: 500, endMinute: 1_080), replacing: f.service.load(for: f.tomorrow))
                _ = try f.installTokyoHistory()
            }
            let zones = try f.service.planTimeZones()
            #expect(zones.writeTimeZone == f.zone, "\(kind)")
            #expect(zones.displayTimeZone == f.zone, "\(kind)")
            // Existing anchors outrank the device; an empty store keeps using it.
            let expected = kind == "empty" ? f.tokyo : f.zone
            let plans = try #require(try f.bootstrap(deviceZone: f.tokyo).store.planCommandService)
            #expect(plans.permitsAuthoring, "\(kind)")
            let current = try plans.load(for: f.tomorrow)
            try plans.save(blocks: current.blocks + [added], for: f.tomorrow, expectedRevision: current.revision,
                           within: plans.workday(for: f.tomorrow))
            #expect(try plans.load(for: f.tomorrow).blocks.contains(added), "\(kind)")
            let anchors = try f.repository.loadSnapshot().plannedOccurrences
                .filter { $0.dateKey == f.tomorrow.storageKey }.map(\.anchorTimeZoneIdentifier)
            #expect(Set(anchors) == [expected.identifier], "\(kind)")
        }
    }

    @Test("The commit-time anchor rule binds every writer, even an empty one, to the calendar or the one existing anchor")
    func planWriteAuthorityRule() throws {
        let vancouver = TimeZone(identifier: "America/Vancouver")!, tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let utc = TimeZone(identifier: "UTC")!
        func occurrence(_ zone: String) -> M3PlannedOccurrence {
            M3PlannedOccurrence(occurrenceID: UUID(), dateKey: "2026-09-16", planRevision: 1, kind: .focus,
                                startsAt: instant("2026-09-16T16:00:00Z"), endsAt: instant("2026-09-16T16:30:00Z"),
                                anchorTimeZoneIdentifier: zone)
        }
        func check(_ calendar: String?, _ existing: [M3PlannedOccurrence], _ writing: [M3PlannedOccurrence],
                   writer: TimeZone, session: String? = nil, fallback: TimeZone? = nil) throws {
            let configuration = calendar.map { #"{"workdayCalendar":{"anchorTimeZoneIdentifier":"\#($0)"}}"# } ?? "{}"
            let runtime = M3RuntimeState(deviceID: UUID(), configuration: Data(configuration.utf8),
                                         session: session.map { Data(#"{"timeZoneIdentifier":"\#($0)"}"#.utf8) },
                                         onboarding: nil, activeExecutionID: nil)
            try WorkdayMutationPolicy.requirePlanWriteAuthority(runtime: runtime, existing: existing,
                                                                writing: writing, writer: writer, fallback: fallback)
        }
        let mixed = [occurrence("America/Vancouver"), occurrence("Asia/Tokyo")]

        try check(nil, [], [occurrence("Asia/Tokyo")], writer: tokyo)
        try check(nil, [], [], writer: vancouver)
        // A stored raw spelling and the writer's normalized one are one anchor.
        try check(nil, [occurrence("UTC")], [occurrence(utc.identifier)], writer: utc)
        try check(nil, [occurrence("America/Vancouver")], [occurrence("America/Vancouver")], writer: vancouver)
        try check(nil, [occurrence("America/Vancouver")], [], writer: vancouver)
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try check(nil, [occurrence("America/Vancouver")], [occurrence("Asia/Tokyo")], writer: tokyo)
        }
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try check(nil, [occurrence("America/Vancouver")], [], writer: tokyo)
        }
        #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) { try check(nil, mixed, [], writer: vancouver) }

        // With nothing stored on any date, the anchor is the zone planTimeZones
        // resolves now: the session's, else (no session) the writer's own fallback.
        try check(nil, [], [occurrence("America/Vancouver")], writer: vancouver, session: "America/Vancouver")
        try check(nil, [], [], writer: vancouver, session: "America/Vancouver", fallback: tokyo)
        try check(nil, [], [occurrence("Asia/Tokyo")], writer: tokyo, fallback: tokyo)
        try check(nil, [], [], writer: vancouver, fallback: vancouver)
        for writing in [[occurrence("Asia/Tokyo")], []] {
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try check(nil, [], writing, writer: tokyo, session: "America/Vancouver")
            }
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try check(nil, [], writing, writer: tokyo, session: "America/Vancouver", fallback: tokyo)
            }
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try check(nil, [], writing, writer: tokyo, fallback: vancouver)
            }
        }
        // A stored occurrence outranks both, so a traveling device keeps its anchor.
        try check(nil, [occurrence("Asia/Tokyo")], [occurrence("Asia/Tokyo")], writer: tokyo,
                  session: "America/Vancouver", fallback: vancouver)
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try check(nil, [occurrence("Asia/Tokyo")], [], writer: vancouver, session: "America/Vancouver")
        }

        // A calendar settles mixed history but binds each writer to its anchor.
        try check("Asia/Tokyo", mixed, [occurrence("Asia/Tokyo")], writer: tokyo)
        try check("Asia/Tokyo", mixed, [], writer: tokyo)
        for writing in [[occurrence("America/Vancouver")], []] {
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try check("Asia/Tokyo", [], writing, writer: vancouver)
            }
        }
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try check("Asia/Tokyo", [], [occurrence("America/Vancouver")], writer: tokyo)
        }
        try check("Asia/Tokyo", [], [], writer: tokyo, session: "America/Vancouver", fallback: vancouver)
    }
}

private extension WorkdayFixture {
    var tokyo: TimeZone { TimeZone(identifier: "Asia/Tokyo")! }
    var travelDate: SelectedDayPlanDate { SelectedDayPlanDate(year: 2026, month: 9, day: 18) }

    /// Reproduces a pre-calendar build that anchored each save in the device
    /// zone: the plan for Friday September 18 was saved while in Tokyo.
    @discardableResult
    func installTokyoHistory(on day: SelectedDayPlanDate? = nil) throws -> SelectedDayPlan {
        let date = day ?? travelDate
        let plan = SelectedDayPlan(date: date, revision: 1, blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 640, endMinute: 670, note: "Tokyo focus"),
            .init(id: UUID(), kind: .rest, startMinute: 670, endMinute: 700, note: "Tokyo rest"),
        ])
        let zone = tokyo
        try installHistoricalPlan(
            M3PlanDocument(dateKey: date.storageKey, payload: try JSONEncoder().encode(plan)),
            occurrences: try plan.blocks.map { block in
                M3PlannedOccurrence(
                    occurrenceID: block.id, dateKey: date.storageKey, planRevision: plan.revision,
                    kind: block.kind == .focus ? .focus : .rest,
                    startsAt: try SelectedDayPlanTime.instant(on: date, minute: block.startMinute, in: zone),
                    endsAt: try SelectedDayPlanTime.instant(on: date, minute: block.endMinute, in: zone),
                    anchorTimeZoneIdentifier: zone.identifier)
            }
        )
        return plan
    }

    /// A day whose blocks were authored in two zones, written directly as a
    /// pre-calendar build could have left it (no plan-store guard).
    func installMixedDay(_ date: SelectedDayPlanDate) throws -> SelectedDayPlan {
        let authored: [(block: SelectedDayPlanBlock, anchor: TimeZone)] = [
            (.init(id: UUID(), kind: .focus, startMinute: 600, endMinute: 630, note: "Morning review"), tokyo),
            (.init(id: UUID(), kind: .rest, startMinute: 840, endMinute: 870, note: "Afternoon walk"), zone),
        ]
        let plan = SelectedDayPlan(date: date, revision: 1, blocks: authored.map { $0.block })
        try installHistoricalPlan(
            M3PlanDocument(dateKey: date.storageKey, payload: try JSONEncoder().encode(plan)),
            occurrences: try authored.map { entry in
                M3PlannedOccurrence(
                    occurrenceID: entry.block.id, dateKey: date.storageKey, planRevision: plan.revision,
                    kind: entry.block.kind == .focus ? .focus : .rest,
                    startsAt: try SelectedDayPlanTime.instant(on: date, minute: entry.block.startMinute, in: entry.anchor),
                    endsAt: try SelectedDayPlanTime.instant(on: date, minute: entry.block.endMinute, in: entry.anchor),
                    anchorTimeZoneIdentifier: entry.anchor.identifier)
            }
        )
        return plan
    }

    private func installHistoricalPlan(_ document: M3PlanDocument, occurrences: [M3PlannedOccurrence]) throws {
        let prior = try repository.loadSnapshot()
        try repository.install(M3DataSnapshot(
            plannedOccurrences: prior.plannedOccurrences + occurrences, actualIntervals: prior.actualIntervals,
            runtime: prior.runtime, quarantine: prior.quarantine, planDocuments: prior.planDocuments + [document],
            reminderDocuments: prior.reminderDocuments, actionReceipts: prior.actionReceipts,
            lifecycleIntervals: prior.lifecycleIntervals, actionEvents: prior.actionEvents,
            deviceIdentities: prior.deviceIdentities, retentionState: prior.retentionState, planProposals: prior.planProposals
        ))
    }

    /// The live bootstrap over this temporary store, with volatile login
    /// settings unless a test supplies its own.
    @MainActor func bootstrap(deviceZone: TimeZone, launchAtLogin: (any LaunchAtLoginManaging)? = nil) throws -> AppBootstrap {
        let scope = UUID(), clock = self.clock
        return try AppBootstrap.make(configuration: .live,
            liveClock: { .init(wallTime: clock.now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
            liveTimeZone: deviceZone, liveDataStoreURL: root,
            liveLaunchAtLoginManager: launchAtLogin ?? VolatileLaunchAtLoginManager(), makeID: UUID.init)
    }

    /// Finishes ordinary onboarding with every weekday tracked.
    @MainActor func completeOnboarding(_ app: GentleLoopAppStore) async throws {
        var progress = app.onboardingProgress
        for index in progress.workdays.indices { progress.workdays[index].enabled = true }
        progress.currentStep = .ready
        try await app.completeOnboarding(progress)
    }
}

// MARK: - Plan authority after Reset

extension FutureWorkdayTests {
    @Test("A successful Reset of mixed history lets Schedule author in the same process after onboarding")
    func resetRebuildsMixedPlanAuthority() async throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        _ = try f.installTokyoHistory()
        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let app = bootstrap.store
        let launch = try #require(app.planCommandService)
        #expect(!launch.permitsAuthoring)
        // Built from the launch authority exactly as the app builds it.
        let reminder = SelectedDayPlanReminderCoordinator(
            planService: launch, timeZone: app.selectedPlanTimeZone,
            occurrenceStore: bootstrap.reminderOccurrenceStore,
            clock: { f.clock.now }, occurrenceTiming: app.selectedPlanOccurrenceTiming
        )
        reminder.follow(planAuthorityOf: app)

        #expect(await app.send(.resetGentleLoop) == [.openOnboarding])
        #expect(try f.repository.loadSnapshot().plannedOccurrences.isEmpty)
        // Rebuilt from the Reset's committed state, which a fresh read confirms.
        let known = PlanTimeZoneResolution(displayTimeZone: f.zone, writeTimeZone: f.zone)
        #expect(try f.service.planTimeZones() == known)
        let rebuilt = try #require(app.planCommandService)
        #expect(rebuilt.permitsAuthoring)
        #expect(app.selectedPlanTimeZone == f.zone)
        #expect(reminder.planService.permitsAuthoring)
        #expect(reminder.timeZone == f.zone)

        try await f.completeOnboarding(app)
        #expect(app.onboardingProgress.isCompleted)
        let service = try #require(app.planCommandService)
        let week = try CurrentWeekScheduleView.loadState(
            service: service, workdayService: app.futureWorkdayService,
            timeZone: app.selectedPlanTimeZone, now: f.clock.now
        )
        #expect(week.permitsAuthoring)
        let day = try #require(week.days.first { $0.id == f.tomorrow })
        let workday = try service.workday(for: f.tomorrow)
        try #require(workday.isEnabled)
        #expect(ScheduleBlockInspector.create(service: service, day: day, at: Double(workday.startMinute + 60),
                                              timeZone: week.timeZone, now: f.clock.now) != nil)

        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: workday.startMinute,
                                         endMinute: workday.startMinute + 30, note: "After reset")
        _ = try service.save(blocks: [block], for: f.tomorrow, expectedRevision: 0, within: workday)
        let stored = try f.repository.loadSnapshot().plannedOccurrences
        #expect(stored.map(\.occurrenceID) == [block.id])
        #expect(stored.map(\.anchorTimeZoneIdentifier) == [f.zone.identifier])
        #expect(try service.load(for: f.tomorrow).blocks == [block])
    }

    @Test("A successful Reset re-anchors authority from another zone, and a pre-Reset Workday result is never adopted")
    func resetReanchorsTravelPlanAuthority() async throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        _ = try f.installTokyoHistory()
        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let app = bootstrap.store
        let launch = try #require(app.planCommandService)
        #expect(launch.permitsAuthoring)
        #expect(app.selectedPlanTimeZone == f.tokyo)
        let reminder = SelectedDayPlanReminderCoordinator(planService: launch, timeZone: app.selectedPlanTimeZone,
                                                          clock: { f.clock.now })
        reminder.follow(planAuthorityOf: app)
        #expect(reminder.timeZone == f.tokyo)
        let preReset = app.configuration
        let lateWorkday = preReset.withNextRevision(workdayCalendar: WorkdayCalendar(
            anchorTimeZoneIdentifier: f.tokyo.identifier, baselineRules: preReset.workdayRules
        ))

        #expect(await app.send(.resetGentleLoop) == [.openOnboarding])
        #expect(app.selectedPlanTimeZone == f.zone)
        #expect(reminder.timeZone == f.zone)
        #expect(await app.adoptCommittedWorkdayConfiguration(lateWorkday) == false)
        try await f.completeOnboarding(app)
        #expect(await app.adoptCommittedWorkdayConfiguration(lateWorkday) == false)
        #expect(app.configuration.workdayRules.map(\.id) != preReset.workdayRules.map(\.id))

        let service = try #require(app.planCommandService)
        let workday = try service.workday(for: f.tomorrow)
        try #require(workday.isEnabled)
        let block = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: workday.startMinute,
                                         endMinute: workday.startMinute + 15, note: "After reset")
        _ = try service.save(blocks: [block], for: f.tomorrow, expectedRevision: 0, within: workday)
        #expect(try f.repository.loadSnapshot().plannedOccurrences.map(\.anchorTimeZoneIdentifier) == [f.zone.identifier])
    }

    @Test("A failed Reset keeps the launch read-only authority, its reminder binding, and refuses writes")
    func failedResetKeepsPlanProtection() async throws {
        let f = try WorkdayFixture(legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        _ = try f.installTokyoHistory()
        let before = try f.repository.loadSnapshot()
        let login = FailingOnceLaunchAtLoginManager()
        let bootstrap = try f.bootstrap(deviceZone: f.zone, launchAtLogin: login)
        let app = bootstrap.store
        let launch = try #require(app.planCommandService)
        let reminder = SelectedDayPlanReminderCoordinator(planService: launch, timeZone: app.selectedPlanTimeZone,
                                                          clock: { f.clock.now })
        reminder.follow(planAuthorityOf: app)
        let rebuilds = RebuildCounter()
        let follow = try #require(app.onPlanAuthorityRebuilt)
        app.onPlanAuthorityRebuilt = { service, zone in rebuilds.count += 1; follow(service, zone) }

        #expect(await app.send(.resetGentleLoop) == [])
        #expect(login.failures == 1)
        #expect(!app.resetRecoveryPending)
        #expect(rebuilds.count == 0)
        let after = try f.repository.loadSnapshot()
        #expect(Set(after.plannedOccurrences.map(\.occurrenceID)) == Set(before.plannedOccurrences.map(\.occurrenceID)))
        let service = try #require(app.planCommandService)
        #expect(!service.permitsAuthoring)
        #expect(!reminder.planService.permitsAuthoring)
        #expect(reminder.timeZone == f.zone)

        let plan = try service.load(for: f.tomorrow)
        let workday = try service.workday(for: f.tomorrow)
        let added = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 700, endMinute: 715, note: "Refused")
        #expect(throws: SelectedDayPlanAuthorityError.ambiguousTimeZone) {
            try service.save(blocks: plan.blocks + [added], for: f.tomorrow,
                             expectedRevision: plan.revision, within: workday)
        }
        #expect(try f.repository.loadSnapshot().plannedOccurrences.count == before.plannedOccurrences.count)
    }
}

/// Refuses the first change, as a login-item update can, then behaves.
@MainActor
private final class FailingOnceLaunchAtLoginManager: LaunchAtLoginManaging {
    private(set) var isEnabled = false
    private(set) var failures = 0

    func setEnabled(_ enabled: Bool) throws {
        guard failures > 0 else {
            failures += 1
            throw CocoaError(.featureUnsupported)
        }
        isEnabled = enabled
    }
}

@MainActor
private final class RebuildCounter { var count = 0 }

// MARK: - Plan authority after the last occurrence anchored in another zone

extension FutureWorkdayTests {
    @Test("Clearing the last Tokyo plan in Schedule moves the grid, the writer and reminders to the session zone together")
    func clearingLastAnchorMovesScheduleAuthority() throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let legacy = try f.installTokyoHistory()
        let bootstrap = try f.bootstrap(deviceZone: f.zone)
        let app = bootstrap.store
        #expect(app.planTimeZoneResolution == .init(displayTimeZone: f.tokyo, writeTimeZone: f.tokyo))
        // Built and bound exactly as the app builds its reminder.
        let reminder = SelectedDayPlanReminderCoordinator(
            planService: try #require(app.planCommandService), timeZone: app.selectedPlanTimeZone,
            occurrenceStore: bootstrap.reminderOccurrenceStore, clock: { f.clock.now },
            occurrenceTiming: app.selectedPlanOccurrenceTiming)
        reminder.follow(planAuthorityOf: app)
        try reminder.refresh()
        #expect(reminder.timeZone == f.tokyo)

        // Each Tokyo block goes through the Inspector; the Schedule reload that
        // follows resolves authority first, and only the last delete moves it.
        for (index, block) in legacy.blocks.enumerated() {
            let week = try scheduleWeek(app, now: f.clock.now)
            #expect(week.timeZone == f.tokyo)
            let day = try #require(week.days.first { $0.id == f.travelDate })
            let service = try #require(app.planCommandService)
            let edit = try #require(ScheduleBlockInspector.edit(service: service, day: day,
                                                                block: block, timeZone: week.timeZone, now: f.clock.now))
            edit.confirmation = .delete
            try #require(edit.delete())
            #expect(app.refreshPlanAuthority() == (index == legacy.blocks.count - 1))
        }
        let vancouver = PlanTimeZoneResolution(displayTimeZone: f.zone, writeTimeZone: f.zone)
        #expect(app.planTimeZoneResolution == vancouver)
        #expect(try f.service.planTimeZones() == vancouver, "a fresh read agrees")
        #expect(app.selectedPlanTimeZone == f.zone)
        #expect(reminder.timeZone == f.zone)
        #expect(!app.refreshPlanAuthority())

        // Thursday 10:40 on the Vancouver grid is stored at that Vancouver instant.
        #expect(try scheduleWeek(app, now: f.clock.now).timeZone == f.zone)
        let focus = try createThroughInspector(.focus, on: f.tomorrow, at: 640, app, now: f.clock.now)
        let rest = try createThroughInspector(.rest, on: f.tomorrow, at: 670, app, now: f.clock.now)
        let rows = try f.repository.loadSnapshot().plannedOccurrences
        #expect(Set(rows.map(\.anchorTimeZoneIdentifier)) == [f.zone.identifier])
        let stored = try #require(rows.first { $0.occurrenceID == focus })
        #expect(stored.startsAt == instant("2026-09-17T17:40:00Z"))
        #expect(stored.endsAt == instant("2026-09-17T18:10:00Z"))
        #expect(try civilInstant(f.tomorrow, minute: 640, in: f.zone) == stored.startsAt)

        // The reminder delivers that plan in the zone the grid and the store use.
        f.clock.now = instant("2026-09-17T18:07:00Z")
        try reminder.refresh()
        #expect(reminder.timeZone == f.zone)
        #expect(reminder.presentation == .headsUp)
        #expect(reminder.transitionIdentifier == "2026-9-17:\(focus.uuidString):\(rest.uuidString)")
    }

    @Test("Only the last other-zone occurrence on any date moves authority; writers opened before then are refused in the transaction")
    func lastAnchorAcrossDatesRefusesStaleWriters() throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let friday = try f.installTokyoHistory()
        let monday = SelectedDayPlanDate(year: 2026, month: 9, day: 21)
        let later = try f.installTokyoHistory(on: monday)
        let app = try f.bootstrap(deviceZone: f.zone).store
        #expect(try f.repository.loadSnapshot().runtime?.session != nil)
        let oldApp = try #require(app.planCommandService)
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 640, endMinute: 670, note: "Thursday focus")
        let oldCLI = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: f.tomorrow,
                                                     now: { f.clock.now }, timeZone: f.zone)
        let proposal = try oldCLI.proposalService.propose(PlanChangeRequest(date: f.tomorrow, operation: .create, block: block))
        let proposalID = try #require(proposal.id), proposalHash = try #require(proposal.hash)

        // Clearing Friday leaves Monday's Tokyo plan, so Tokyo still anchors every date.
        _ = try oldApp.save(blocks: [], for: f.travelDate, expectedRevision: friday.revision, within: f.regular)
        #expect(!app.refreshPlanAuthority())
        #expect(app.selectedPlanTimeZone == f.tokyo)
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try f.plans.save(blocks: [block], for: f.tomorrow, expectedRevision: 0, within: f.regular)
        }

        // Monday held the last one: authority is the session's zone from now on.
        _ = try oldApp.save(blocks: [], for: monday, expectedRevision: later.revision, within: f.regular)
        let cleared = try f.repository.loadSnapshot()
        #expect(cleared.plannedOccurrences.isEmpty)
        #expect(try f.service.planTimeZones() == .init(displayTimeZone: f.zone, writeTimeZone: f.zone))
        for _ in 0..<2 {
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try oldCLI.proposalService.apply(proposalID: proposalID, hash: proposalHash, confirmationAcknowledged: true)
            }
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try oldApp.save(blocks: [block], for: f.tomorrow, expectedRevision: 0, within: f.regular)
            }
        }
        #expect(try f.repository.loadSnapshot() == cleared)

        // The App's next Schedule refresh adopts it and writes the Vancouver instant.
        #expect(app.refreshPlanAuthority())
        _ = try #require(app.planCommandService).save(blocks: [block], for: f.tomorrow, expectedRevision: 0, within: f.regular)
        let thursday = try #require(try f.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == block.id })
        #expect(thursday.anchorTimeZoneIdentifier == f.zone.identifier)
        #expect(thursday.startsAt == instant("2026-09-17T17:40:00Z"))
        // Clearing that block writes nothing, yet the old writer's zone still counts.
        let written = try f.repository.loadSnapshot()
        let current = try oldApp.load(for: f.tomorrow)
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try oldApp.save(blocks: [], for: f.tomorrow, expectedRevision: current.revision, within: f.regular)
        }
        #expect(try f.repository.loadSnapshot() == written)

        // A CLI opened now resolves the same zone; on a winter date it stores the
        // instant the installed time-zone rules give 10:40 there.
        let november = SelectedDayPlanDate(year: 2026, month: 11, day: 2)
        let fresh = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: november,
                                                    now: { f.clock.now }, timeZone: f.zone)
        let winter = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 640, endMinute: 670, note: "Winter focus")
        let created = try fresh.proposalService.propose(PlanChangeRequest(date: november, operation: .create, block: winter))
        _ = try fresh.proposalService.apply(proposalID: try #require(created.id), hash: try #require(created.hash),
                                            confirmationAcknowledged: true)
        let stored = try #require(try f.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == winter.id })
        #expect(stored.anchorTimeZoneIdentifier == f.zone.identifier)
        #expect(try civilInstant(november, minute: 640, in: f.zone) == stored.startsAt)
        #expect(try civilInstant(november, minute: 670, in: f.zone) == stored.endsAt)
    }

    @Test("Without a stored session, a cleared store holds each writer to its own fallback, not the anchor it read before")
    func noSessionClearedStoreUsesWriterFallback() throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let legacy = try f.installTokyoHistory()
        let tokyoOnly = try f.service.planTimeZones()
        #expect(tokyoOnly == .init(displayTimeZone: f.tokyo, writeTimeZone: f.tokyo))
        // On a Vancouver device both resolve the unique Tokyo anchor.
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 660, endMinute: 690, note: "No session")
        let oldCLI = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: f.tomorrow,
                                                     now: { f.clock.now }, timeZone: f.zone)
        let proposal = try oldCLI.proposalService.propose(PlanChangeRequest(date: f.tomorrow, operation: .create, block: block))
        let proposalID = try #require(proposal.id), proposalHash = try #require(proposal.hash)
        let scope = UUID(), clock = f.clock
        func liveService(fallback: TimeZone) -> PlanCommandService {
            AppBootstrap.livePlanCommandService(
                repository: f.repository, configurationStore: f.store,
                clock: { .init(wallTime: clock.now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
                zones: tokyoOnly, fallbackTimeZone: fallback)
        }
        let oldApp = liveService(fallback: f.zone)

        // A Tokyo device, also without a session, clears the last Tokyo plan.
        _ = try liveService(fallback: f.tokyo).save(blocks: [], for: f.travelDate,
                                                    expectedRevision: legacy.revision, within: f.regular)
        let cleared = try f.repository.loadSnapshot()
        try #require(cleared.runtime?.session == nil)
        #expect(cleared.plannedOccurrences.isEmpty)
        #expect(try f.service.planTimeZones() == .init(displayTimeZone: f.zone, writeTimeZone: f.zone))
        for _ in 0..<2 {
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try oldCLI.proposalService.apply(proposalID: proposalID, hash: proposalHash, confirmationAcknowledged: true)
            }
            #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
                try oldApp.save(blocks: [block], for: f.tomorrow, expectedRevision: 0, within: f.regular)
            }
        }
        #expect(try f.repository.loadSnapshot() == cleared)

        // A client opened now starts from nothing on this device and writes there.
        let fresh = try LocalPlanCommandEnvironment(dataStoreURL: f.root, selectedDate: f.tomorrow,
                                                    now: { f.clock.now }, timeZone: f.zone)
        let current = try fresh.proposalService.propose(PlanChangeRequest(date: f.tomorrow, operation: .create, block: block))
        _ = try fresh.proposalService.apply(proposalID: try #require(current.id), hash: try #require(current.hash),
                                            confirmationAcknowledged: true)
        let stored = try #require(try f.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == block.id })
        #expect(stored.anchorTimeZoneIdentifier == f.zone.identifier)
        #expect(stored.startsAt == instant("2026-09-17T18:00:00Z"))
    }

    @Test("A background reminder on an empty date follows another client's removal of the last Tokyo plan at its next tick")
    func otherClientMovesBackgroundReminder() throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        let legacy = try f.installTokyoHistory()
        let app = try f.bootstrap(deviceZone: f.zone).store
        let launch = try #require(app.planCommandService)
        let reminder = SelectedDayPlanReminderCoordinator(planService: launch, timeZone: app.selectedPlanTimeZone,
                                                          clock: { f.clock.now }, occurrenceTiming: app.selectedPlanOccurrenceTiming)
        reminder.follow(planAuthorityOf: app)
        try reminder.refresh()
        // Its own day, Tokyo's Thursday, is empty and stays untouched below.
        #expect(reminder.timeZone == f.tokyo)

        // Another client clears Friday's last Tokyo plan; a third adds Wednesday in Vancouver.
        let clearing = try #require(try f.bootstrap(deviceZone: f.zone).store.planCommandService)
        _ = try clearing.save(blocks: [], for: f.travelDate, expectedRevision: legacy.revision,
                              within: clearing.workday(for: f.travelDate))
        let fresh = try #require(try f.bootstrap(deviceZone: f.zone).store.planCommandService)
        _ = try fresh.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600, note: "Focus"),
            .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 630, note: "Rest"),
        ], for: f.today, expectedRevision: 0, within: f.regular)
        let written = try f.repository.loadSnapshot()
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try launch.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 640, endMinute: 670, note: "Stale")],
                            for: f.tomorrow, expectedRevision: 0, within: f.regular)
        }
        #expect(try f.repository.loadSnapshot() == written)

        f.clock.now = instant("2026-09-16T16:57:00Z")
        let control = SelectedDayPlanReminderCoordinator(planService: fresh, timeZone: f.zone, clock: { f.clock.now },
                                                         occurrenceTiming: app.selectedPlanOccurrenceTiming)
        try control.refresh()
        try #require(control.presentation == .headsUp)
        try reminder.refresh()
        #expect(reminder.timeZone == f.zone)
        #expect(reminder.presentation == .headsUp)
        #expect(reminder.transitionIdentifier == control.transitionIdentifier)
        // The App's Schedule presents and writes in that zone as well.
        #expect(app.planTimeZoneResolution == .init(displayTimeZone: f.zone, writeTimeZone: f.zone))
        #expect(try scheduleWeek(app, now: f.clock.now).timeZone == f.zone)
        #expect(app.planCommandService?.permitsAuthoring == true)
    }

    @Test("Reminder ticks make one narrow anchor read and resolve authority in full only when the stored anchors change")
    func reminderTicksResolveAuthorityOnlyOnAnchorChange() throws {
        let f = try WorkdayFixture(empty: true, legacy: true); defer { f.remove() }
        f.clock.now = instant("2026-09-16T15:00:00Z")
        _ = try f.installTokyoHistory()
        let app = try f.bootstrap(deviceZone: f.zone).store
        let launch = try #require(app.planCommandService)
        let reminder = SelectedDayPlanReminderCoordinator(planService: launch, timeZone: app.selectedPlanTimeZone,
                                                          clock: { f.clock.now }, occurrenceTiming: app.selectedPlanOccurrenceTiming)
        reminder.follow(planAuthorityOf: app)
        // The production reads `follow(planAuthorityOf:)` binds, counted.
        let anchorReads = RebuildCounter(), fullReads = RebuildCounter(), rebuilds = RebuildCounter()
        reminder.follow(planAnchors: { anchorReads.count += 1; return try app.futureWorkdayService?.storedAnchorIdentifiers() },
                        planAuthority: { fullReads.count += 1; return app.resolvePlanAuthority() })
        let rebind = try #require(app.onPlanAuthorityRebuilt)
        app.onPlanAuthorityRebuilt = { service, zone in rebuilds.count += 1; rebind(service, zone) }
        func ticks(_ count: Int) throws { for _ in 0..<count { try reminder.refresh() } }

        try ticks(10)
        #expect(anchorReads.count == 10)
        #expect(fullReads.count == 1, "only the first tick resolves")

        // An edit that keeps every stored anchor needs no further resolution.
        let tokyoFriday = try launch.load(for: f.travelDate)
        let extra = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 720, endMinute: 750, note: "Tokyo extra")
        _ = try launch.save(blocks: tokyoFriday.blocks + [extra], for: f.travelDate,
                            expectedRevision: tokyoFriday.revision, within: f.regular)
        try ticks(5)
        #expect(fullReads.count == 1)
        #expect(rebuilds.count == 0)

        // Another client removes the last Tokyo plan: one resolution moves the reminder.
        let other = try #require(try f.bootstrap(deviceZone: f.zone).store.planCommandService)
        let friday = try other.load(for: f.travelDate)
        _ = try other.save(blocks: [], for: f.travelDate, expectedRevision: friday.revision, within: f.regular)
        try ticks(5)
        #expect(fullReads.count == 2)
        #expect(rebuilds.count == 1)
        #expect(reminder.timeZone == f.zone)

        // The first Vancouver occurrence changes the anchors but not authority.
        _ = try #require(app.planCommandService).save(
            blocks: [.init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 630, note: "Rest")],
            for: f.tomorrow, expectedRevision: 0, within: f.regular)
        try ticks(5)
        #expect(fullReads.count == 3)
        #expect(rebuilds.count == 1)
        #expect(anchorReads.count == 25)
    }

    /// The week Schedule reads with the writer and grid zone the Today window
    /// hands it from this store.
    private func scheduleWeek(_ app: GentleLoopAppStore, now: Date) throws -> CurrentWeekScheduleState {
        let grid = CurrentWeekScheduleView.gridTimeZoneIdentifier(
            configuration: app.configuration, workdayService: app.futureWorkdayService,
            planTimeZone: app.planTimeZoneResolution?.displayTimeZone, fallback: "UTC")
        return try CurrentWeekScheduleView.loadState(
            service: try #require(app.planCommandService), workdayService: app.futureWorkdayService,
            timeZone: try #require(TimeZone(identifier: grid)), now: now)
    }

    /// Creates one block of `kind` through the production Inspector at a grid minute.
    private func createThroughInspector(_ kind: SelectedDayPlanBlockKind, on date: SelectedDayPlanDate, at minute: Int,
                                        _ app: GentleLoopAppStore, now: Date) throws -> UUID {
        let week = try scheduleWeek(app, now: now)
        let day = try #require(week.days.first { $0.id == date })
        let service = try #require(app.planCommandService)
        let editor = try #require(ScheduleBlockInspector.create(service: service, day: day,
                                                                at: Double(minute), timeZone: week.timeZone, now: now))
        editor.draft.kind = kind
        try #require(editor.save())
        return editor.draft.id
    }
}

/// The instant a civil minute names in a zone under the installed time-zone rules.
private func civilInstant(_ date: SelectedDayPlanDate, minute: Int, in zone: TimeZone) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return try #require(calendar.date(from: DateComponents(
        year: date.year, month: date.month, day: date.day, hour: minute / 60, minute: minute % 60)))
}
