#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

/// Blocks the calling thread; synchronous on purpose.
private func holdMainActor(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

@Suite("Runtime wake deadline") @MainActor
struct ContinuousRuntimeWakeSchedulerDeadlineTests {
    @Test("A wake sleeps until the instant it was requested for, even when its task starts late")
    func deadlineTakenAtRequest() async {
        let deadlines = AsyncStream<ContinuousClock.Instant>.makeStream()
        let scheduler = ContinuousRuntimeWakeScheduler { deadline in
            deadlines.continuation.yield(deadline)
            throw CancellationError()
        }
        let before = ContinuousClock.now
        let handle = scheduler.schedule(after: 5) { Issue.record("The recording sleep never returns normally") }
        let after = ContinuousClock.now
        // Keep the main actor busy so the wake's task starts late.
        holdMainActor(0.3)
        var iterator = deadlines.stream.makeAsyncIterator()
        let deadline = await iterator.next()
        _ = handle
        #expect(deadline.map { $0 >= before + .seconds(5) && $0 <= after + .seconds(5) } == true,
                "deadline \(String(describing: deadline)) is not 5 s after the request")
    }

    @Test("A cancelled wake never runs its action")
    func cancelledWakeDoesNotRun() async throws {
        let scheduler = ContinuousRuntimeWakeScheduler()
        var ran = false
        let handle = scheduler.schedule(after: 0.1) { ran = true }
        handle.cancel()
        try await Task.sleep(for: .milliseconds(400))
        #expect(!ran)
    }

    @Test("An uncancelled wake runs its action")
    func wakeRuns() async {
        let scheduler = ContinuousRuntimeWakeScheduler()
        let ran = AsyncStream<Void>.makeStream()
        let handle = scheduler.schedule(after: 0.05) { ran.continuation.yield() }
        var iterator = ran.stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = handle
    }
}
#endif
