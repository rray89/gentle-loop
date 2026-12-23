#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A06 Schedule Block Inspector") @MainActor
struct ScheduleBlockInspectorTests {
    @Test("navigation departure waits for discard, and Keep Editing or Esc cancels the requested destination")
    func navigationDeparture() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        let editor = try #require(fixture.create(try fixture.day(), at: 630))
        let session = ScheduleInspectorSession()
        session.editor = editor
        var navigation = TodayWindowNavigationState(configuration: .fresh { UUID() }, initialDestination: .schedule)
        // Same boundary used by native sidebar actions, including keyboard/AX.
        editor.draft.title = "Unsaved"
        for destination in [MainNavigationDestination.today, .insights] {
            session.requestDeparture { navigation.select(destination) }
            #expect(navigation.selection == .schedule)
            #expect(editor.confirmation == .discard)
            session.keepEditing()
            #expect(editor.draft.title == "Unsaved")
            #expect(session.editor === editor)
        }
        session.requestDeparture { navigation.select(.today) }
        #expect(!session.requestClose(), "Esc cancels confirmation and its pending destination")
        #expect(editor.confirmation == nil)
        #expect(!session.requestClose())
        session.discard()
        #expect(navigation.selection == .schedule, "A later local discard cannot perform canceled navigation")

        session.editor = editor
        editor.confirmation = nil
        session.requestDeparture { navigation.select(.insights) }
        session.discard()
        #expect(navigation.selection == .insights)
        #expect(session.editor == nil)
        #expect(try fixture.service.load(for: fixture.date).blocks.isEmpty)

        // Pristine departure remains immediate and requires no extra prompt.
        let pristine = try #require(fixture.create(try fixture.day(), at: 630))
        session.editor = pristine
        session.requestDeparture { navigation.select(.today) }
        #expect(navigation.selection == .today)
        #expect(session.editor == nil)
    }

    @Test("blank clicks snap exact/between ticks, prefer precise End and clip gaps")
    func clickRules() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        let previous = fixture.block(600, 617)
        let next = fixture.block(660, 690)
        let day = try fixture.day(blocks: [previous, next])
        let cases: [(Double, Int?, Int?)] = [(630, 630, 660), (630.1, 635, 660), (617, 617, 647),
                                           (622, 617, 647), (622.1, 625, 655), (655, 655, 660),
                                           (658, nil, nil), (601, nil, nil), (539, nil, nil), (1_080, nil, nil)]
        for (click, start, end) in cases {
            let edit = fixture.create(day, at: click)
            #expect(edit?.draft.start.minute == start, "click \(click)")
            #expect(edit?.draft.endMinute == end, "click \(click)")
        }
        let exactThree = try fixture.day(blocks: [fixture.block(633, 660)])
        #expect(fixture.create(exactThree, at: 630)?.duration == 3)
        let two = try fixture.day(blocks: [fixture.block(632, 660)])
        #expect(fixture.create(two, at: 630) == nil)
        let disabled = CurrentWeekScheduleState.Day(date: day.date, plan: day.plan,
                                                    workday: .init(isEnabled: false, startMinute: 540, endMinute: 1_080), isToday: true)
        #expect(fixture.create(disabled, at: 630) == nil)
        #expect(try fixture.service.load(for: fixture.date).revision == 0)
    }

    @Test("untyped 30m draft, type switching and title fallback never recalculate time")
    func typeAndTitle() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        for next in [Int?.none, 642] {
            let day = try fixture.day(blocks: next.map { [fixture.block($0, $0 + 30)] } ?? [])
            let edit = try #require(fixture.create(day, at: 630))
            #expect(edit.draft.kind == nil); #expect(!edit.canSave); #expect(!edit.canDelete)
            #expect(edit.duration == (next == nil ? 30 : 12))
            let start = edit.draft.start; let end = edit.draft.end
            for kind in [SelectedDayPlanBlockKind.rest, .focus, .rest] {
                edit.draft.kind = kind
                #expect(edit.draft.start == start); #expect(edit.draft.end == end)
                #expect(edit.draft.displayTitle == (kind == .focus ? "Focus" : "Rest"))
            }
            edit.draft.start = .init(minute: 635); edit.draft.end = .init(minute: 640)
            edit.draft.kind = .focus; edit.draft.title = "Named work"
            #expect(edit.duration == 5); #expect(edit.draft.displayTitle == "Named work")
        }
    }

    @Test("invalid input stays visible and all validation recovers immediately")
    func validation() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        let edit = try #require(fixture.create(try fixture.day(blocks: [fixture.block(700, 730, title: "Lunch break")]), at: 630))
        edit.draft.kind = .focus
        let cases: [(Int, Int, String)] = [(630, 632, "at least 3"), (630, 630, "later than Start"),
                                           (630, 600, "later than Start"), (630, 701, "Lunch break"), (630, 1_100, "Workday")]
        for (start, end, text) in cases {
            edit.draft.start = .init(minute: start); edit.draft.end = .init(minute: end)
            #expect(edit.validationMessage?.contains(text) == true)
            #expect(!edit.canSave)
            edit.draft.end = .init(minute: 660)
            #expect(edit.validationMessage == nil); #expect(edit.canSave)
        }
        edit.draft.start.text = "not a time"
        #expect(!edit.save()); #expect(edit.draft.start.text == "not a time")
        edit.draft.start = .init(minute: 630); edit.draft.end = .init(minute: 633)
        #expect(edit.canSave)
    }

    @Test("explicit day endpoint is separate from typed midnight and restores ordinary End")
    func midnight() throws {
        let fixture = try InspectorFixture(end: 1_440); defer { fixture.remove() }
        let edit = try #require(fixture.create(try fixture.day(), at: 1_410))
        #expect(edit.draft.endsAtDayBoundary); #expect(edit.duration == 30)
        edit.draft.kind = .rest
        edit.draft.endsAtDayBoundary = false
        edit.draft.end = .init(minute: 0)
        #expect(edit.validationMessage == "End must be later than Start.")
        edit.draft.end = .init(minute: 1_435)
        let ordinary = edit.draft.end
        edit.draft.endsAtDayBoundary = true
        #expect(edit.canSave); #expect(edit.duration == 30)
        edit.draft.endsAtDayBoundary = false
        #expect(edit.draft.end == ordinary)
        edit.draft.endsAtDayBoundary = true
        #expect(edit.save())
        #expect(try fixture.service.load(for: fixture.date).blocks.first?.endMinute == 1_440)
    }

    @Test("new and saved pristine/dirty close matrices preserve persisted version")
    func dirtyClose() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        let new = try #require(fixture.create(try fixture.day(), at: 630))
        #expect(new.requestClose())
        new.draft.kind = .focus
        #expect(!new.requestClose()); #expect(new.confirmation == .discard)
        #expect(!new.requestClose()); #expect(new.confirmation == nil, "Second Esc keeps editing")
        #expect(new.draft.kind == .focus)
        #expect(new.save())
        let plan = try fixture.service.load(for: fixture.date)
        let saved = try #require(fixture.edit(try fixture.day(plan: plan), block: plan.blocks[0]))
        #expect(saved.requestClose()); #expect(!saved.isDirty)
        saved.draft.title = "Unsaved title"
        #expect(!saved.requestClose()); #expect(saved.confirmation == .discard)
        saved.confirmation = nil // production backdrop/Keep Editing
        #expect(saved.draft.title == "Unsaved title")
        #expect(try fixture.service.load(for: fixture.date) == plan)
        saved.draft.title = ""
        #expect(!saved.isDirty); #expect(saved.requestClose())
    }

    @Test("create edit delete round-trip retains empty title identity, earlier plan and Actual")
    func durableFlow() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        let earlier = fixture.block(540, 570, title: "Earlier")
        _ = try fixture.service.save(blocks: [earlier], for: fixture.date, expectedRevision: 0, within: fixture.workday)
        let initial = try fixture.service.load(for: fixture.date)
        let edit = try #require(fixture.create(try fixture.day(plan: initial), at: 630))
        edit.draft.kind = .focus
        #expect(edit.save())
        let saved = try fixture.service.load(for: fixture.date)
        let created = try #require(saved.blocks.first { $0.id == edit.draft.id })
        #expect(created.note.isEmpty); #expect(ScheduleBlockInspector.title(created) == "Focus")
        let reopenedRepository = try CoreDataM3DataRepository.open(storeURL: fixture.url)
        let reopened = try M3SelectedDayPlanStore(repository: reopenedRepository, timeZone: fixture.zone).load(for: fixture.date)
        #expect(reopened == saved)
        let update = try #require(fixture.edit(try fixture.day(plan: saved), block: created))
        update.draft.title = "Write proposal"; update.draft.kind = .rest
        #expect(update.save())
        let updated = try fixture.service.load(for: fixture.date)
        #expect(updated.blocks.contains(earlier))
        let block = try #require(updated.blocks.first { $0.id == created.id })
        let deletion = try #require(fixture.edit(try fixture.day(plan: updated), block: block))
        #expect(!deletion.delete(), "No deletion without the explicit confirmation")
        deletion.confirmation = .delete
        #expect(deletion.deleteMessage.contains("Write proposal"))
        #expect(deletion.deleteMessage.contains("10:30 AM"))
        #expect(deletion.delete())
        let final = try fixture.service.load(for: fixture.date)
        #expect(final.blocks == [earlier]); #expect(final.tombstonedBlockIDs.contains(created.id))
        #expect(try fixture.repository.loadSnapshot().actualIntervals.isEmpty)
    }

    @Test("stale revision, start rollover and failed write never replace saved values")
    func staleAndFailure() throws {
        let fixture = try InspectorFixture(); defer { fixture.remove() }
        let edit = try #require(fixture.create(try fixture.day(), at: 630))
        edit.draft.kind = .focus
        let concurrent = fixture.block(800, 830)
        _ = try fixture.service.save(blocks: [concurrent], for: fixture.date, expectedRevision: 0, within: fixture.workday)
        #expect(!edit.save()); #expect(edit.persistenceError?.contains("schedule changed") == true)
        #expect(edit.draft.kind == .focus)
        #expect(try fixture.service.load(for: fixture.date).blocks == [concurrent])

        let failing = OneFailureStore(base: M3SelectedDayPlanStore(repository: fixture.repository, timeZone: fixture.zone))
        let service = PlanCommandService(store: failing, workdayProvider: InspectorWorkday(value: fixture.workday))
        let day = try fixture.day(plan: fixture.service.load(for: fixture.date))
        let retry = try #require(ScheduleBlockInspector.create(service: service, day: day, at: 630, timeZone: fixture.zone, now: fixture.now))
        retry.draft.kind = .rest
        #expect(!retry.save()); #expect(retry.persistenceError?.contains("Try Save again") == true)
        #expect(retry.save())
        let saved = try fixture.service.load(for: fixture.date)
        let block = try #require(saved.blocks.first { $0.id == retry.draft.id })
        let held = try #require(fixture.edit(try fixture.day(plan: saved), block: block))
        held.draft.title = "Late change"
        held.refresh(at: try SelectedDayPlanTime.instant(on: fixture.date, minute: 630, in: fixture.zone))
        #expect(!held.canSave); #expect(!held.canDelete)
    }

    @Test("native time input is explicit AM/PM and arrows move five minutes")
    func timeInputs() {
        var time = ScheduleClockInput(minute: 0)
        #expect(time.text == "12:00"); #expect(!time.isPM); #expect(time.minute == 0)
        time.isPM = true; #expect(time.minute == 720)
        time = .init(minute: 719); time.step(5)
        #expect(time.minute == 724); #expect(time.isPM)
        time.step(-5); #expect(time.minute == 719)
        for invalid in ["0:30", "13:00", "12:60", "1", "1:", "-1:20"] {
            time.text = invalid; #expect(time.minute == nil)
        }
    }

    @Test("day endpoint uses real calendar length and skipped local times reject")
    func calendarEndpoints() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        for (date, hours) in [(SelectedDayPlanDate(year: 2025, month: 3, day: 9), 23.0),
                              (SelectedDayPlanDate(year: 2025, month: 11, day: 2), 25.0)] {
            let start = try SelectedDayPlanTime.instant(on: date, minute: 0, in: zone)
            let end = try SelectedDayPlanTime.instant(on: date, minute: 1_440, in: zone)
            #expect(end.timeIntervalSince(start) == hours * 3_600)
        }
        #expect(throws: SelectedDayPlanTime.ResolutionError.self) {
            try SelectedDayPlanTime.instant(on: .init(year: 2025, month: 3, day: 9), minute: 150, in: zone)
        }
    }
}

@MainActor
private struct InspectorFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a06-test-\(UUID())")
    let zone = TimeZone(secondsFromGMT: 0)!
    let date = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
    let now = ISO8601DateFormatter().date(from: "2026-09-16T09:50:00Z")!
    let repository: CoreDataM3DataRepository
    let workday: SelectedDayPlanWorkday
    let service: PlanCommandService
    var url: URL { root.appending(path: "store.sqlite") }
    init(end: Int = 1_080) throws {
        workday = .init(isEnabled: true, startMinute: 540, endMinute: end)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "store.sqlite"))
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                        localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: end == 1_440 ? 0 : end / 60, minute: end % 60))
        }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
            scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
        try repository.install(M3DataSnapshot(plannedOccurrences: [], actualIntervals: [],
                                             runtime: .init(deviceID: UUID(), configuration: try JSONEncoder().encode(configuration), session: nil, onboarding: nil, activeExecutionID: nil), quarantine: []))
        service = PlanCommandService(store: M3SelectedDayPlanStore(repository: repository, timeZone: zone),
                                     workdayProvider: InspectorWorkday(value: workday))
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func block(_ start: Int, _ end: Int, title: String = "") -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .focus, startMinute: start, endMinute: end, note: title)
    }
    func day(blocks: [SelectedDayPlanBlock] = [], plan: SelectedDayPlan? = nil) throws -> CurrentWeekScheduleState.Day {
        .init(date: try SelectedDayPlanTime.instant(on: date, minute: 0, in: zone),
              plan: plan ?? .init(date: date, revision: 0, blocks: blocks), workday: workday, isToday: true)
    }
    func create(_ day: CurrentWeekScheduleState.Day, at minute: Double) -> ScheduleBlockInspector? {
        .create(service: service, day: day, at: minute, timeZone: zone, now: now)
    }
    func edit(_ day: CurrentWeekScheduleState.Day, block: SelectedDayPlanBlock) -> ScheduleBlockInspector? {
        .edit(service: service, day: day, block: block, timeZone: zone, now: now)
    }
}
private struct InspectorWorkday: SelectedDayPlanWorkdayProviding {
    let value: SelectedDayPlanWorkday
    func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday { value }
}
private final class OneFailureStore: SelectedDayPlanStoring, @unchecked Sendable {
    let base: M3SelectedDayPlanStore
    let lock = NSLock()
    var shouldFail = true
    init(base: M3SelectedDayPlanStore) { self.base = base }
    func load(for date: SelectedDayPlanDate) throws -> SelectedDayPlan? { try base.load(for: date) }
    @discardableResult
    func replace(_ plan: SelectedDayPlan, expectedRevision: Int, validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void) throws -> SelectedDayPlan {
        let fail = lock.withLock { let value = shouldFail; shouldFail = false; return value }
        if fail { throw SelectedDayPlanStoreError.lockFailure }
        return try base.replace(plan, expectedRevision: expectedRevision, validating: validate)
    }
}
#endif
