#if DEBUG
import Darwin
import Foundation
import Observation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Each Ask First click once froze the app for 2-3 s late in the
/// day. The click records its answer on the main thread, and that record
/// replayed the whole journal twice and decoded the same payloads again for
/// every commit. Since 2026-12-20 the record's durable write (validating the
/// whole journal, saving, syncing) runs off the main thread.
@MainActor
@Suite("An Ask First click stays cheap as the day's journal grows", .serialized)
struct AskFirstClickCostTests {
    private func focus(_ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .focus, startMinute: start, endMinute: end, note: "", startPolicyOverride: nil)
    }
    private func rest(_ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .rest, startMinute: start, endMinute: end, note: "")
    }

    @Test("Start and Skip each replay the journal once: the saved journal reuses the replay its save passed")
    func oneReplayPerClick() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(660, 700)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        for (minute, start) in [(540, true), (600, false), (660, true)] {
            try await h.advance(toMinute: minute)
            #expect(h.presenter.visible?.kind == .askToStart)
            let probe = M3NativeReceiptAuthority.AuditProbe()
            await M3NativeReceiptAuthority.$auditProbeForTesting.withValue(probe) { await h.presenter.click(start: start) }
            #expect(probe.replays == 1, "minute \(minute): \(probe.replays) full replays")
            #expect(h.runner.pending == nil && h.presenter.visible == nil)
        }
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    @Test("The saved journal reads back in the order the save validated, events of one instant included")
    func journalOrderSurvivesTheSave() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        let events = try h.runSnapshot().actionEvents
        #expect(Set(events.map(\.occurredAt)).count < events.count, "the click writes several events at one instant")
        #expect(events == events.sorted {
            $0.occurredAt != $1.occurredAt ? $0.occurredAt < $1.occurredAt : $0.eventID.uuidString < $1.eventID.uuidString
        })
        await h.close()
    }

    @Test("Identical bytes reuse a decoded payload; other bytes decode in full; a failed decode is not remembered")
    func exactDecodeMemo() throws {
        let memo = M3ExactDecodeMemo<SelectedDayPlan>(capacity: 2)
        let plan = SelectedDayPlan(date: SelectedDayPlanDate(year: 2027, month: 2, day: 11), revision: 3, blocks: [focus(540, 600)])
        let bytes = try M3NativeWire.encode(plan)
        #expect(try memo.decode(bytes) == plan)
        #expect(try memo.decode(bytes) == plan)
        #expect(memo.countForTesting == 1)
        let edited = SelectedDayPlan(date: plan.date, revision: 4, blocks: [focus(540, 590)])
        #expect(try memo.decode(try M3NativeWire.encode(edited)) == edited)
        let malformed = bytes.dropLast()
        #expect(throws: (any Error).self) { try memo.decode(Data(malformed)) }
        #expect(throws: (any Error).self) { try memo.decode(Data(malformed)) }
        #expect(memo.countForTesting == 2)
        let third = SelectedDayPlan(date: plan.date, revision: 5, blocks: [])
        #expect(try memo.decode(try M3NativeWire.encode(third)) == third)
        #expect(memo.countForTesting == 2, "the oldest entry leaves at capacity")
        #expect(try memo.decode(bytes) == plan)
    }

    @Test("A store with many days of plans is decoded once, not again on every scan in date order")
    func manyDaysOfPlansStayDecoded() throws {
        let memo = M3ExactDecodeMemo<SelectedDayPlan>(capacity: ReplayDecodes.planCapacity)
        let start = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let payloads = try (0..<400).map { offset -> Data in
            let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day],
                from: start.addingTimeInterval(Double(offset) * 86_400 + 43_200))
            let date = SelectedDayPlanDate(year: day.year!, month: day.month!, day: day.day!)
            return try M3NativeWire.encode(SelectedDayPlan(date: date, revision: 1, blocks: [focus(540, 600)]))
        }
        for _ in 0..<3 { for payload in payloads { _ = try memo.decode(payload) } }
        #expect(memo.decodesForTesting == payloads.count)
    }

    /// CPU time the calling thread has used. Called on the main actor, that
    /// is the main thread.
    private static func threadCPU() -> Double {
        let port = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return .nan }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
    }

    /// Main-thread CPU one late click may use: 0.2 s on Apple silicon. The
    /// hosted Intel CI runner takes about three times as long for the whole
    /// suite, so the same work gets three times the budget there. The checks
    /// against the click's own wall time are the same on both.
    #if arch(arm64)
    private static let mainCPUBudget = 0.2
    #else
    private static let mainCPUBudget = 0.6
    #endif

    /// Measures the main thread, so other suites' main-actor work run in
    /// parallel would count too: run it serially (`swift test --no-parallel`).
    @Test("Late in a long day a click keeps the main thread free while its record is written")
    func clickRecordsOffTheMainThread() async throws {
        let h = try ExecutorHarness()
        var blocks: [SelectedDayPlanBlock] = []
        for cycle in 0..<8 {
            let start = 540 + cycle * 30
            blocks += [focus(start, start + 25), rest(start + 25, start + 30)]
        }
        try await h.setUp(blocks, mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        var last: (wall: Double, main: Double, gap: Double, beats: Int)?
        var clicks = 0
        for block in blocks {
            try await h.advance(toMinute: block.startMinute + 1)
            // Each Focus and each Rest after it is asked about (Start each);
            // a Focus after a started Rest then follows it without a prompt.
            guard h.presenter.visible?.kind == .askToStart else { continue }
            clicks += 1
            // A main-actor heartbeat: a main thread held by the record would
            // show as one long gap between beats.
            var beating = true, beats = 0, gap = 0.0, previous = Date()
            let heart = Task { @MainActor in
                while beating {
                    try? await Task.sleep(for: .milliseconds(2))
                    let now = Date()
                    gap = max(gap, now.timeIntervalSince(previous)); previous = now; beats += 1
                }
            }
            await Task.yield()
            let wall = Date(), cpu = Self.threadCPU()
            await h.presenter.click(start: true)
            let measured = (wall: Date().timeIntervalSince(wall), main: Self.threadCPU() - cpu)
            beating = false
            await heart.value
            last = (measured.wall, measured.main, gap, beats)
            #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == (block.kind == .focus ? .focus : .rest), "minute \(block.startMinute)")
        }
        #expect(clicks >= blocks.count / 2, "\(clicks) clicks")
        let late = try #require(last)
        let report = "wall \(Int(late.wall * 1000)) ms, main CPU \(Int(late.main * 1000)) ms, longest main gap \(Int(late.gap * 1000)) ms, \(late.beats) beats"
        // Most of the record (the journal's validation replay, receipt checks,
        // save and sync) is not on the main thread...
        #expect(late.main < 0.5 * late.wall, "\(report)")
        #expect(late.main < Self.mainCPUBudget, "\(report)")
        // ...and the main thread kept turning while it ran.
        #expect(late.gap < 0.5 * late.wall, "\(report)")
        #expect(late.beats >= 10, "\(report)")
        await h.close()
    }

    /// Retry at the same reading, as before the record left the main thread:
    /// a Retry after the clock moved on refuses the stale command as it did.
    @Test("A failed off-main record leaves its command frozen and the run blocked; Retry records it")
    func failedRecordRetries() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        #expect(h.presenter.visible?.kind == .askToStart)
        let lease = try #require(h.runner.leaseForTesting)
        lease.repository.failNativeSessionForTesting(.beforeSave)
        await h.presenter.click(start: true)
        #expect(h.runner.producer?.state == .blocked)
        let frozen = try #require(lease.owner.unacknowledgedCommand)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind != .focus, "the failed save wrote nothing")
        #expect(h.runner.statusSource.status?.recoveryAction == .retry,
                "status: \(String(describing: h.runner.statusSource.status))")
        h.runner.statusSource.performRecovery?(.retry)
        #expect(lease.owner.unacknowledgedCommand == nil)
        #expect(try h.runSnapshot().actionReceipts.contains { $0.operationID == frozen.operationID })
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    @Test("Only the first click of a prompt counts while its record is written")
    func onlyTheFirstClickCounts() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        let content = try #require(h.presenter.visible)
        let receipts = try h.runSnapshot().actionReceipts.count
        h.presenter.dismiss(id: content.id)
        content.onStart()
        content.onSkip()
        content.onStartOnScreen()
        await h.runner.settleResponseForTesting()
        let after = try h.runSnapshot()
        #expect(M3NativeAskEpisode.current(after)?.kind == .focus, "Start, the first click, was recorded")
        #expect(after.actionReceipts.count > receipts)
        #expect(h.runner.pending == nil && h.presenter.visible == nil)
        await h.close()
    }

    /// Clicks Start on the visible prompt and returns once its record is
    /// being written off the main thread, before it is acknowledged.
    private func clickAndCatchTheWrite(_ h: ExecutorHarness) async throws -> M3NativeSessionOwner {
        let content = try #require(h.presenter.visible)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        h.presenter.dismiss(id: content.id)
        content.onStart()
        var turns = 0
        while !owner.writeInFlight && turns < 100_000 { await Task.yield(); turns += 1 }
        #expect(owner.writeInFlight, "the click's write was not caught in flight")
        // A minute passes while it is written, so what follows does not close
        // the started block at the instant it began.
        h.clock.seconds += 60
        h.clock.now = h.clock.now.addingTimeInterval(60)
        return owner
    }

    @Test("Locking the screen while a click is recorded records the lock after the click, not against it")
    func lockWhileRecording() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 540)
        let owner = try await clickAndCatchTheWrite(h)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        #expect(!owner.writeInFlight, "the lock waited for the record")
        await h.runner.settleResponseForTesting()
        #expect(h.runner.producer?.state != .blocked)
        #expect(owner.unacknowledgedCommand == nil)
        #expect(try h.runSnapshot().actualIntervals.contains { $0.kind == .focus })
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 545)
        #expect(h.runner.producer?.state == .ready)
        await h.close()
    }

    @Test("Pause today chosen while a click is recorded lets the started Focus run to its end and closes cleanly")
    func pauseWhileRecording() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        let owner = try await clickAndCatchTheWrite(h)
        h.store.remindersPause.pauseToday()
        #expect(!owner.writeInFlight, "the pause waited for the record")
        await h.runner.settleResponseForTesting()
        #expect(h.runner.phaseForTesting == .running, "the Focus runs to its end")
        try await h.advance(toMinute: 605)
        #expect(h.runner.phaseForTesting == .paused)
        let closed = try h.latest()
        #expect(closed.status == .cleanExit)
        let focusEnd = try h.instant(600)
        #expect(closed.snapshot.actualIntervals.contains { $0.kind == .focus && $0.endedAt == focusEnd })
        await h.close()
    }

    @Test("Quitting while a click is recorded keeps the record and closes the run cleanly")
    func quitWhileRecording() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        _ = try await clickAndCatchTheWrite(h)
        h.runner.shutdown()
        await h.runner.settleResponseForTesting()
        let closed = try h.latest()
        #expect(closed.status == .cleanExit)
        #expect(closed.snapshot.actualIntervals.contains { $0.kind == .focus })
        await h.close()
    }

    @Test("Reading or saving the calendar while a click is recorded waits for the record instead of failing busy")
    func calendarAccessWhileRecording() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), focus(660, 700)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        _ = try await clickAndCatchTheWrite(h)
        let plans = try #require(h.store.planCommandService)
        // The menu bar's plan read, then a Schedule edit, on the main thread.
        let plan = try plans.load(for: h.day)
        #expect(plan.blocks.count == 2)
        _ = try plans.save(blocks: plan.blocks.filter { $0.startMinute == 540 } + [focus(660, 710)], for: h.day,
                           expectedRevision: plan.revision, within: plans.workday(for: h.day))
        await h.runner.settleResponseForTesting()
        #expect(h.runner.producer?.state != .blocked)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    /// A manual break is saved on its own actor, not the main thread, so it
    /// is held to the same wait.
    @Test("A manual Rest started while a Skip is recorded waits for the record and starts")
    func manualRestWhileRecording() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), focus(660, 700)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        let content = try #require(h.presenter.visible)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        h.presenter.dismiss(id: content.id)
        content.onSkip()
        var turns = 0
        while !owner.writeInFlight && turns < 100_000 { await Task.yield(); turns += 1 }
        #expect(owner.writeInFlight, "the click's write was not caught in flight")
        _ = await h.store.send(.startRest)
        await h.runner.settleResponseForTesting()
        #expect(h.store.sessionState.activeIntent?.kind == .timedRest)
        #expect(h.runner.producer?.state != .blocked)
        await h.close()
    }

    @Test("A status shown while a Start is recorded is drawn again once the record is in")
    func statusRedrawnAfterRecording() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), focus(660, 700)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        _ = h.store.status()
        _ = try await clickAndCatchTheWrite(h)
        final class Flag: @unchecked Sendable { var changed = false }
        let flag = Flag()
        withObservationTracking { _ = h.store.status() } onChange: { flag.changed = true }
        await h.runner.settleResponseForTesting()
        #expect(flag.changed, "the menu bar would keep the status from before the click")
        #expect(h.store.scheduledBlockInProgress != nil)
        await h.close()
    }
}
#endif
