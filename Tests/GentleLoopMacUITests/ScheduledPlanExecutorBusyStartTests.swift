#if DEBUG
import Darwin
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// A launch can find the calendar's call gate held for a moment by a store
/// call in the same process. The executor tries again shortly instead of
/// showing "Reminders could not start — busy" until a later poll.
@MainActor
@Suite("Executor start while the calendar is briefly busy", .serialized)
struct ScheduledPlanExecutorBusyStartTests {
    private func focus(_ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .focus, startMinute: start, endMinute: end, note: "", startPolicyOverride: nil)
    }

    /// Holds the calendar's call gate shared, as an in-flight store call does,
    /// so the start's exclusive frozen-calendar read is refused as busy.
    private final class HeldGate {
        let fd: Int32
        init(root: URL) throws {
            let url = root.appending(path: ".gentle-loop-root-v1").appending(path: "calls.lock")
            fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0, flock(fd, LOCK_SH | LOCK_NB) == 0 else { throw StorageRootAdmissionError.unavailable }
        }
        func release() { flock(fd, LOCK_UN); Darwin.close(fd) }
    }

    @Test("A start refused as busy is retried about a second later and runs, with no could-not-start status")
    func busyStartRetries() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        let gate = try HeldGate(root: h.root)
        h.runner.start()
        guard case .deferred = h.runner.phaseForTesting else {
            Issue.record("Expected a deferred retry, got \(h.runner.phaseForTesting)")
            gate.release(); await h.close(); return
        }
        #expect(h.runner.statusSource.status == .running)
        gate.release()
        await h.advance(to: h.clock.now.addingTimeInterval(1))
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.statusSource.status == .running)
        await h.close()
    }

    @Test("A calendar that stays busy stops being retried after a few attempts and reports it")
    func busyStartGivesUp() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        let gate = try HeldGate(root: h.root)
        h.runner.start()
        // Five retries, one second apart, each still deferred.
        for attempt in 1...5 {
            guard case let .deferred(at) = h.runner.phaseForTesting else {
                Issue.record("Retry \(attempt) not deferred: \(h.runner.phaseForTesting)")
                gate.release(); await h.close(); return
            }
            #expect(at == h.clock.now.addingTimeInterval(1))
            await h.advance(to: at)
        }
        // The sixth attempt gives up.
        guard case .failed = h.runner.phaseForTesting else {
            Issue.record("Expected a failed start, got \(h.runner.phaseForTesting)")
            gate.release(); await h.close(); return
        }
        // A later start (here, a saved change) has its own retries again.
        h.runner.calendarMayHaveChanged()
        var retried = false
        for _ in 0..<10 {
            await h.advance(to: h.clock.now.addingTimeInterval(0.5))
            if case .deferred = h.runner.phaseForTesting { retried = true; break }
        }
        #expect(retried, "phase: \(h.runner.phaseForTesting)")
        gate.release()
        await h.close()
    }

    @Test("The next workday's start, refused as busy, is retried a second later and runs")
    func nextWorkdayBusyStartRetries() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 1000)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 1021)
        // The producer reports the ended workday asynchronously.
        for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
        try #require(h.runner.phaseForTesting == .waitingForNextDay)
        // The next workday opens at midnight, while a store call holds the calendar.
        try await h.advance(toMinute: 1_439)
        let gate = try HeldGate(root: h.root)
        await h.advance(to: try h.instant(0, on: h.nextDay).addingTimeInterval(0.5))
        for _ in 0..<50 { await Task.yield() }
        #expect(h.runner.phaseForTesting == .waitingForNextDay, "phase: \(h.runner.phaseForTesting)")
        #expect(h.runner.statusSource.status?.recoveryAction == nil,
                "status: \(String(describing: h.runner.statusSource.status))")
        gate.release()
        await h.advance(to: h.clock.now.addingTimeInterval(1))
        for _ in 0..<50 where h.runner.phaseForTesting != .running { await Task.yield() }
        #expect(h.runner.phaseForTesting == .running, "phase: \(h.runner.phaseForTesting)")
        #expect(h.runner.leaseForTesting?.day == h.nextDay.storageKey)
        await h.close()
    }

    @Test("A next workday that stays busy past its retries shows Try Again")
    func nextWorkdayBusyGivesUpVisibly() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 1000)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 1021)
        for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
        try #require(h.runner.phaseForTesting == .waitingForNextDay)
        try await h.advance(toMinute: 1_439)
        let gate = try HeldGate(root: h.root)
        // Midnight, then five retries one second apart, all refused.
        await h.advance(to: try h.instant(0, on: h.nextDay).addingTimeInterval(6))
        for _ in 0..<50 where h.runner.statusSource.status?.recoveryAction == nil { await Task.yield() }
        #expect(h.runner.statusSource.status?.recoveryAction == .retry,
                "status: \(String(describing: h.runner.statusSource.status))")
        gate.release()
        await h.close()
    }
}
#endif
