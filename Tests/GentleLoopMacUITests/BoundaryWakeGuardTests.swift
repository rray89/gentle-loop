#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@MainActor
@Suite("Boundary wakes hold off App Nap close to the boundary only")
struct BoundaryWakeGuardTests {
    @MainActor final class Log {
        var entries: [String] = []
        var sleeps: [ContinuousClock.Instant] = []
    }

    @Test("A boundary wake sleeps to the lead-in, holds the guard through the deadline and its action, then releases it")
    func guardAroundTheBoundary() async {
        let log = Log()
        let done = AsyncStream<Void>.makeStream()
        let scheduler = ContinuousRuntimeWakeScheduler(sleepUntilForTesting: { deadline in
            log.sleeps.append(deadline)
            log.entries.append("sleep")
        }, boundaryGuardForTesting: {
            log.entries.append("guard-begin")
            return { log.entries.append("guard-end"); done.continuation.yield() }
        })
        let before = ContinuousClock.now
        let recorder = ScheduledBoundaryTiming.Recorder()
        let handle = ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            scheduler.scheduleBoundary(after: 3600) { log.entries.append("action") }
        }
        let after = ContinuousClock.now
        var iterator = done.stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = handle

        #expect(log.entries == ["sleep", "guard-begin", "sleep", "action", "guard-end"])
        let lead = Duration.seconds(ContinuousRuntimeWakeScheduler.boundaryLead)
        #expect(log.sleeps.count == 2)
        if log.sleeps.count == 2 {
            #expect(log.sleeps[0] >= before + .seconds(3600) - lead && log.sleeps[0] <= after + .seconds(3600) - lead)
            #expect(log.sleeps[1] >= before + .seconds(3600) && log.sleeps[1] <= after + .seconds(3600))
        }
        #expect(recorder.stages == [.guardBegan])
    }

    @Test("A boundary closer than the lead-in is guarded at once")
    func nearBoundary() async {
        let log = Log()
        let done = AsyncStream<Void>.makeStream()
        let scheduler = ContinuousRuntimeWakeScheduler(sleepUntilForTesting: { _ in log.entries.append("sleep") },
            boundaryGuardForTesting: {
                log.entries.append("guard-begin")
                return { log.entries.append("guard-end"); done.continuation.yield() }
            })
        let handle = scheduler.scheduleBoundary(after: 2) { log.entries.append("action") }
        var iterator = done.stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = handle
        #expect(log.entries == ["guard-begin", "sleep", "action", "guard-end"])
    }

    @Test("A boundary wake cancelled before the lead-in never begins the guard or runs its action")
    func cancelledBeforeLeadIn() async throws {
        let log = Log()
        let scheduler = ContinuousRuntimeWakeScheduler(sleepUntilForTesting: { _ in
            log.entries.append("sleep")
            try await Task.sleep(for: .seconds(30))
        }, boundaryGuardForTesting: {
            log.entries.append("guard-begin")
            return { log.entries.append("guard-end") }
        })
        let handle = scheduler.scheduleBoundary(after: 3600) { log.entries.append("action") }
        try await Task.sleep(for: .milliseconds(50))
        handle.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.entries == ["sleep"])
    }

    @Test("A boundary wake cancelled inside the lead-in releases the guard and never runs its action")
    func cancelledInsideLeadIn() async throws {
        let log = Log()
        let scheduler = ContinuousRuntimeWakeScheduler(sleepUntilForTesting: { _ in
            log.entries.append("sleep")
            try await Task.sleep(for: .seconds(30))
        }, boundaryGuardForTesting: {
            log.entries.append("guard-begin")
            return { log.entries.append("guard-end") }
        })
        let handle = scheduler.scheduleBoundary(after: 2) { log.entries.append("action") }
        try await Task.sleep(for: .milliseconds(50))
        handle.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.entries == ["guard-begin", "sleep", "guard-end"])
    }

    @Test("The production boundary wake runs its action at the deadline, not before")
    func productionBoundaryWakeRuns() async {
        let scheduler = ContinuousRuntimeWakeScheduler()
        let ran = AsyncStream<ContinuousClock.Instant>.makeStream()
        let start = ContinuousClock.now
        let handle = scheduler.scheduleBoundary(after: 0.15) { ran.continuation.yield(ContinuousClock.now) }
        var iterator = ran.stream.makeAsyncIterator()
        let at = await iterator.next()
        _ = handle
        #expect(at.map { $0 >= start + .milliseconds(150) } == true)
    }

    @Test("The strict timer waits for its deadline, returns at once for a past one, and stops when cancelled")
    func strictTimer() async throws {
        let start = ContinuousClock.now
        try await StrictWakeTimer.sleep(until: start + .milliseconds(120))
        #expect(ContinuousClock.now >= start + .milliseconds(120))

        let past = ContinuousClock.now
        try await StrictWakeTimer.sleep(until: past - .seconds(5))
        #expect(ContinuousClock.now < past + .seconds(2))

        // The bound is far from both ends: other suites can keep the main
        // actor busy for seconds, and the wait itself would take ten minutes.
        let began = ContinuousClock.now
        let task = Task { @MainActor in try await StrictWakeTimer.sleep(until: ContinuousClock.now + .seconds(600)) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now < began + .seconds(300))
    }
}
#endif
