#if DEBUG
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

/// The menu bar, its panel and Today read `store.status()`. While the
/// scheduled executor owns reminders the legacy session state stays empty,
/// so a scheduled block the executor runs must still show there.
@MainActor
@Suite("Menu bar and Today show the scheduled block in progress", .serialized)
struct ScheduledBlockStatusTests {
    private func focus(_ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .focus, startMinute: start, endMinute: end, note: "", startPolicyOverride: nil)
    }
    private func rest(_ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .rest, startMinute: start, endMinute: end, note: "", startPolicyOverride: nil)
    }

    @Test("Start on an Ask First prompt shows Focus with its countdown, then the Rest, then Ready")
    func askFirstStart() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 575), rest(575, 590)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        #expect(h.store.status().phase == .ready)

        // Asked, not started: still Ready.
        try await h.advance(toMinute: 540)
        #expect(h.presenter.visible?.kind == .askToStart)
        #expect(h.store.status().phase == .ready)

        try await h.advance(toMinute: 541)
        await h.presenter.click(start: true)
        #expect(h.store.sessionState.activeIntent == nil)
        var status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.context == .schedule)
        #expect(status.remainingMinutes == 34)
        #expect(status.phaseProgress.map { abs($0 - 1.0 / 35) < 0.001 } == true)
        // The panel and Today say what comes next, not "No active focus or rest".
        #expect(status.nextTransition == .init(at: try h.instant(575), destination: .rest, plannedDurationSeconds: 15 * 60))

        try await h.advance(toMinute: 560)
        #expect(h.store.status().remainingMinutes == 15)

        // The Rest is asked: the Focus keeps running until it is answered,
        // shown at its own end with the asked Rest next, not the workday's end.
        try await h.advance(toMinute: 574)
        #expect(h.store.status().remainingMinutes == 1)
        try await h.advance(toMinute: 576)
        #expect(h.presenter.visible?.blockKind == .rest)
        status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.remainingMinutes == 0)
        #expect(status.nextTransition == .init(at: try h.instant(575), destination: .rest, plannedDurationSeconds: 15 * 60))
        await h.presenter.click(start: true)
        status = h.store.status()
        #expect(status.phase == .rest)
        #expect(status.remainingMinutes == 14)
        #expect(status.nextTransition == .init(at: try h.instant(590), destination: .end, plannedDurationSeconds: nil))

        try await h.advance(toMinute: 591)
        #expect(h.store.status().phase == .ready)
        await h.close()
    }

    @Test("An Ask left unanswered past its block's end stops announcing that block")
    func askFirstUnanswered() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 575), rest(575, 590), rest(600, 610), focus(620, 650)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 580)
        #expect(h.store.status().nextTransition?.destination == .rest)
        try await h.advance(toMinute: 591)
        let status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.nextTransition?.at != (try h.instant(575)))
        #expect(status.nextTransition?.destination == .focus)
        #expect(status.nextTransition?.at == (try h.instant(620)))
        // The executor wakes at the next Rest's start and publishes again
        // with the expired Ask still in the journal.
        try await h.advance(toMinute: 601)
        let later = h.store.status()
        #expect(later.phase == .focus)
        #expect(later.nextTransition?.destination == .focus)
        #expect(later.nextTransition?.at == (try h.instant(620)))
        await h.close()
    }

    @Test("An unanswered Ask with no later Focus shows the block to the workday's end")
    func askFirstUnansweredLastFocus() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 575), rest(575, 590), rest(600, 610)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 601)
        let status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.nextTransition?.destination == .end)
        #expect((status.remainingMinutes ?? 0) > 60)
        await h.close()
    }

    @Test("A plan edit while an Ask waits keeps announcing the asked block")
    func askFirstEditWhileAsked() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 575), rest(575, 590), focus(620, 650)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 576)
        try h.editPlan { Array($0.dropLast()) + [self.focus(630, 650)] }
        try await h.advance(toMinute: 577)
        #expect(h.runner.resegmentPending)
        let status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.nextTransition?.destination == .rest)
        #expect(status.nextTransition?.at == (try h.instant(575)))
        // Unanswered, the block still ends at the old plan's next Focus.
        try await h.advance(toMinute: 591)
        let later = h.store.status()
        #expect(later.phase == .focus)
        #expect(later.nextTransition?.at == (try h.instant(620)))
        #expect(later.nextTransition?.destination == .end)
        await h.close()
    }

    @Test("Skip on an Ask First prompt stays Ready")
    func askFirstSkip() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 575)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: false)
        #expect(h.store.status().phase == .ready)
        try await h.advance(toMinute: 550)
        #expect(h.store.status().phase == .ready)
        await h.close()
    }

    @Test("Auto Start shows each block as it runs, and nothing once the run stops")
    func autoStart() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 545)
        var status = h.store.status()
        #expect(status.phase == .focus && status.remainingMinutes == 55)
        try await h.advance(toMinute: 605)
        status = h.store.status()
        #expect(status.phase == .rest && status.remainingMinutes == 10)
        try await h.advance(toMinute: 616)
        #expect(h.store.status().phase == .ready)

        await h.close()
    }

    @Test("Quitting during a block clears it")
    func shutdownClears() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        #expect(h.store.scheduledBlockInProgress?.kind == .focus)
        h.runner.shutdown()
        #expect(h.store.scheduledBlockInProgress == nil)
        await h.close()
    }

    @Test("A Rest's extension moves its end, and Focus now from the Rest shows the Focus")
    func restActions() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 605)
        #expect(h.store.status().phase == .rest && h.store.status().remainingMinutes == 10)

        func token() throws -> M3NativeAskRestToken {
            let snapshot = try h.runSnapshot()
            let audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
            return try #require(M3NativeAskEpisode.restToken(snapshot, context: audit.context))
        }
        try #require(h.runner.producer).restAction(.extend(token: try token(), seconds: 300))
        var status = h.store.status()
        #expect(status.phase == .rest && status.remainingMinutes == 15)
        // Extended past the next Focus's start: that Focus follows at 10:20.
        #expect(status.nextTransition == .init(at: try h.instant(620), destination: .focus, plannedDurationSeconds: 40 * 60))

        try await h.advance(toMinute: 607)
        try #require(h.runner.producer).restAction(.focusNow(token: try token()))
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.remainingMinutes > 0)
        await h.close()
    }

    @Test("Pause today: the block in progress shows until the run closes at its end")
    func pauseToday() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()
        let paused = h.store.status()
        #expect(paused.phase == .focus)
        // The run closes at the Focus's end: no Rest is announced.
        #expect(paused.nextTransition == .init(at: try h.instant(600), destination: .end, plannedDurationSeconds: nil))
        try await h.advance(toMinute: 601)
        #expect(h.store.scheduledBlockInProgress == nil)
        #expect(h.store.status().phase != .rest)
        await h.close()
    }
}
#endif
