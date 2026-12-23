import Foundation

/// A blocking lock contender must not depend on the shared executor that its
/// parent (or other repository tests) can occupy while waiting for that lock.
/// Start explicitly after establishing the tested boundary; release that
/// boundary and join before shutting down repositories or removing fixtures.
final class RetentionTestWorker: @unchecked Sendable {
    enum StartError: Error, Equatable { case alreadyStartedOrJoined }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let started = DispatchSemaphore(value: 0)
        let completed = DispatchGroup()
        var hasStarted = false
        var joined = false
        var error: (any Error)?
    }

    private let state: State
    private let thread: Thread

    init(_ operation: @escaping @Sendable () throws -> Void) {
        let state = State()
        self.state = state
        thread = Thread {
            defer { state.completed.leave() }
            autoreleasepool {
                state.started.signal()
                do { try operation() }
                catch { state.lock.withLock { state.error = error } }
            }
        }
        thread.name = "GentleLoop synthetic retention worker"
    }

    var started: DispatchSemaphore { state.started }
    var error: (any Error)? { state.lock.withLock { state.error } }

    func start() throws {
        try state.lock.withLock {
            guard !state.hasStarted, !state.joined else { throw StartError.alreadyStartedOrJoined }
            state.hasStarted = true
            state.completed.enter()
            thread.start()
        }
    }

    /// Unlike a consumed semaphore signal, completion can be observed again
    /// during deferred cleanup, including after an earlier timed-out wait.
    func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
        state.completed.wait(timeout: timeout)
    }

    /// If this returns false, retain every fixture/repository the worker may
    /// still use. A never-started worker is closed so it cannot run after cleanup.
    func join(releasing release: () -> Void = {}, timeout: DispatchTime) -> Bool {
        release()
        state.lock.withLock { state.joined = true }
        return wait(timeout: timeout) == .success
    }
}
