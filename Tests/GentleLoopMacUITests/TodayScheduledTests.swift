#if DEBUG
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

/// Today while the scheduled executor owns reminders, from the store the
/// window reads.
@MainActor
@Suite("Today shows the day scheduled reminders run", .serialized)
struct TodayScheduledTests {
    private func block(_ kind: SelectedDayPlanBlockKind, _ start: Int, _ end: Int, _ note: String = "") -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: kind, startMinute: start, endMinute: end, note: note, startPolicyOverride: nil)
    }

    /// A harness whose store reads the harness's own runs.
    private func harness(_ blocks: [SelectedDayPlanBlock], mode: SelectedDayPlanStartPolicy) async throws -> ExecutorHarness {
        let h = try ExecutorHarness()
        try await h.setUp(blocks, mode: mode)
        h.store.scheduledHistoryReaderForTesting = M3ScheduledHistoryReader(
            calendarDirectory: h.admission.calendarDirectory, calendar: nil, historyCutoff: { nil },
            executingRun: { [weak h] in h?.runner?.executingRun },
            pauses: { [weak h] in h?.store.remindersPause.log.intervals(observedAt: $0) ?? [] }
        )
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        return h
    }

    private func today(_ h: ExecutorHarness) throws -> TodayScheduledViewState {
        h.store.refreshPanelPlans()
        return try #require(h.store.today().scheduled)
    }

    private func current(_ h: ExecutorHarness) throws -> M3TodayCurrentPresentation {
        try today(h).status.presentation(at: h.clock.now)
    }

    private func act(_ h: ExecutorHarness, _ intent: M3TodayCurrentIntent) async throws {
        let action = try #require(try current(h).actions.first { $0.intent == intent })
        h.runner.perform(action)
        await h.runner.settleResponseForTesting()
    }

    @Test("A plan saved by another process reaches Today at the next look at the calendar's files")
    func planSavedElsewhere() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner(pollInterval: 10)
        h.runner.start()
        await h.advance(to: h.clock.now.addingTimeInterval(1))
        #expect(try today(h).timeline.planned.count == 1)

        // As the plan CLI does: nothing tells the app.
        let plans = try #require(h.store.planCommandService)
        let plan = try plans.load(for: h.day)
        _ = try plans.save(blocks: plan.blocks + [block(.rest, 600, 615)], for: h.day,
                           expectedRevision: plan.revision, within: plans.workday(for: h.day))
        #expect(h.store.today().scheduled?.timeline.planned.count == 1)

        await h.advance(to: h.clock.now.addingTimeInterval(11))
        for _ in 0..<20 where h.store.today().scheduled?.timeline.planned.count == 1 { await Task.yield() }
        #expect(h.store.today().scheduled?.timeline.planned.count == 2)
        await h.close()
    }

    @Test("A day follows its plan: status, both lanes and goals agree")
    func automaticDay() async throws {
        let h = try await harness([block(.focus, 540, 600, "Design review"), block(.rest, 600, 615), block(.focus, 660, 700)],
                                  mode: .automatic)
        #expect(try current(h).title == "Your schedule hasn’t started yet")
        #expect(try current(h).actions.isEmpty)

        try await h.advance(toMinute: 545)
        var now = try current(h)
        #expect(now.kind == .focus && now.title == "Design review" && now.remainingSeconds == 55 * 60)
        #expect(now.actions.map(\.intent) == [.restNow])
        #expect(now.next?.kind == .rest && now.next?.isPending == false)

        try await h.advance(toMinute: 605)
        now = try current(h)
        #expect(now.kind == .rest && now.remainingSeconds == 10 * 60 && now.restMode == .offScreen)
        #expect(now.actions.map(\.intent) == [.focusNow, .onScreenRest])
        try await act(h, .onScreenRest)
        #expect(try current(h).restMode == .onScreen)
        #expect(try current(h).actions.map(\.intent) == [.focusNow, .offScreenRest])

        try await h.advance(toMinute: 630)
        now = try current(h)
        #expect(now.kind == .idle && now.next?.kind == .focus)
        #expect(now.actions.map(\.intent) == [.focusNow, .restNow])
        let state = try today(h)
        #expect(state.timeline.planned.map(\.kind) == [.focus, .rest, .focus])
        #expect(state.timeline.completedActual.map(\.kind) == [.focus, .rest], "\(state.timeline.completedActual)")
        #expect(state.timeline.openActual?.interval.kind == .idle)
        #expect(state.goals.actualFocusSeconds == 60 * 60 && state.goals.plannedFocusSeconds == 100 * 60)
        #expect(state.goals.guidedRestSeconds == 15 * 60 && state.goals.restPercentage == 100)
        #expect(state.goals.summaryReasons.isEmpty, "\(state.goals.summaryReasons)")

        try await h.advance(toMinute: 1030)
        #expect(try current(h).title == "Today’s schedule is complete")
        #expect(try current(h).actions.isEmpty)
        await h.close()
    }

    @Test("An Ask is answered from Today as from its prompt, and an old answer does nothing")
    func askFirst() async throws {
        let h = try await harness([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 620, 660)], mode: .askFirst)
        try await h.advance(toMinute: 541)
        var now = try current(h)
        #expect(now.kind == .idle && now.next?.isPending == true)
        #expect(now.actions.map(\.intent) == [.startPending, .skipPending])
        let old = try #require(now.actions.first)
        try await act(h, .startPending)
        now = try current(h)
        #expect(now.kind == .focus && now.next?.isPending == false)
        #expect(h.presenter.visible == nil)

        // The Focus runs on while the Rest is asked: no countdown to its planned end.
        try await h.advance(toMinute: 601)
        now = try current(h)
        #expect(now.kind == .focus && now.remainingSeconds == nil && now.next?.kind == .rest)
        h.runner.perform(old)
        await h.runner.settleResponseForTesting()
        #expect(try current(h).next?.isPending == true)
        try await act(h, .skipPending)
        #expect(try current(h).kind == .focus)
        try await h.advance(toMinute: 610)
        let state = try today(h)
        #expect(state.goals.summaryReasons.map(\.kind) == [.skipped], "\(state.goals.summaryReasons)")
        #expect(state.timeline.planned[1].explanation.contains("skipped"))
        await h.close()
    }

    @Test("Focus Now on a scheduled Rest starts Focus in the same run")
    func focusNowFromRest() async throws {
        let h = try await harness([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 605)
        try await act(h, .focusNow)
        #expect(try current(h).kind == .focus)
        #expect(h.store.sessionState.activeIntent == nil)
        #expect(h.windows.closed.count == h.windows.opened.count)
        await h.close()
    }

    @Test("Paused reminders are Idle with their reason, and announce nothing")
    func paused() async throws {
        let h = try await harness([block(.focus, 540, 600), block(.rest, 660, 675)], mode: .automatic)
        try await h.advance(toMinute: 610)
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 640)
        let now = try current(h)
        #expect(now.kind == .idle && now.title == "Reminders are paused for today" && now.next == nil)
        let state = try today(h)
        #expect(state.goals.summaryReasons.map(\.kind) == [.remindersPaused], "\(state.goals.summaryReasons)")
        #expect(state.timeline.openActual?.explanation == "Reminders were paused for the day.")
        await h.close()
    }

    @Test("A Focus started by hand is shown and ended as the panel does")
    func manualTimer() async throws {
        let h = try await harness([block(.focus, 700, 760)], mode: .automatic)
        try await h.advance(toMinute: 600)
        _ = await h.store.send(.startFocus)
        try await h.advance(toMinute: 610)
        let now = try current(h)
        #expect(now.kind == .focus && now.isTemporary && now.remainingSeconds == 40 * 60)
        #expect(now.actions.map(\.intent) == [.endTemporary, .restNow])
        #expect(try today(h).currentOwner == .manualTimer)
        await h.close()
    }

    @Test("Elapsed workday time without a record is Unknown, and short executions are not counted")
    func gaps() throws {
        let zone = try #require(TimeZone(identifier: "America/Vancouver"))
        let date = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
        func at(_ minute: Int, _ seconds: TimeInterval = 0) throws -> Date {
            try SelectedDayPlanTime.instant(on: date, minute: minute, in: zone).addingTimeInterval(seconds)
        }
        func interval(_ kind: M3ActualKind, _ start: Date, _ end: Date) -> M3ScheduledHistoryInterval {
            .init(executionID: UUID(), kind: kind, start: start, end: end, isOpen: false, generation: 0)
        }
        let recorded = M3ScheduledHistoryDay(
            dayKey: date.storageKey,
            intervals: [interval(.focus, try at(600), try at(630)), interval(.rest, try at(630), try at(630, 4)),
                        interval(.away, try at(630, 4), try at(640))],
            workdayStart: try at(540), workdayEnd: try at(1020), unreadableRunCount: 0, omittedOpenIntervalCount: 0)
        let state = try TodayScheduledProjector.project(.init(
            now: try at(660), dateKey: date.storageKey, timeZone: zone,
            workday: .init(ruleID: UUID(), ruleRevision: 0, localDayKey: date.storageKey, startsAt: try at(540),
                           endsAt: try at(1020), timeZoneIdentifier: zone.identifier),
            plan: .empty(for: date), tomorrow: nil, planTimeZone: zone, recorded: recorded, run: nil, block: nil,
            restMode: nil, pausedToday: false, manual: nil, controls: [.startFocus, .startRest]))
        #expect(state.timeline.completedActual.map(\.kind) == [.unknown, .focus, .away, .unknown])
        #expect(state.timeline.hiddenExecutionCount == 1)
        #expect(state.goals.guidedRestSeconds == 0 && state.goals.actualFocusSeconds == 30 * 60)
        #expect(state.goals.awaySeconds == 9 * 60, "Whole minutes")
        #expect(state.goals.focusPercentage == nil && state.goals.summaryReasons.map(\.kind) == [.unknown])
        #expect(state.status.current?.kind == .unavailable)
        #expect(state == (try TodayScheduledProjector.project(.init(
            now: try at(660), dateKey: date.storageKey, timeZone: zone, workday: state.timeline.day.workday,
            plan: .empty(for: date), tomorrow: nil, planTimeZone: zone, recorded: recorded, run: nil, block: nil,
            restMode: nil, pausedToday: false, manual: nil, controls: [.startFocus, .startRest]))),
            "Unchanged facts give an equal state")
    }
}
#endif
