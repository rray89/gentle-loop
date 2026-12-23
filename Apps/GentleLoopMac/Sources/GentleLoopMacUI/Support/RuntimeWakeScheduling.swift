import Foundation
#if DEBUG
import os

/// Opt-in, Debug-only timing trace for runtime wakes: when a wake was
/// requested, when its sleep began and returned, and what the producer did
/// with it. Off unless the process starts with
/// `GENTLE_LOOP_RUNTIME_WAKE_TRACE=1` (for an app bundle:
/// `open -n --env GENTLE_LOOP_RUNTIME_WAKE_TRACE=1 <bundle>`). Read with
/// `log stream --predicate 'subsystem == "com.gentleloop.mac" AND category == "runtime-wake"'`.
/// Release builds compile none of it.
enum RuntimeWakeTrace {
    static let environmentKey = "GENTLE_LOOP_RUNTIME_WAKE_TRACE"
    static let isEnabled = enabled(in: ProcessInfo.processInfo.environment)
    private static let logger = Logger(subsystem: "com.gentleloop.mac", category: "runtime-wake")

    static func enabled(in environment: [String: String]) -> Bool {
        environment[environmentKey] == "1"
    }

    /// The message is built only when tracing is on.
    static func note(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let text = message()
        logger.notice("\(text, privacy: .public)")
    }

    static func stamp(_ date: Date) -> String { String(format: "%.3f", date.timeIntervalSince1970) }
    static func stamp(_ seconds: TimeInterval) -> String { String(format: "%.3f", seconds) }
}
#endif

@MainActor
public protocol RuntimeWakeCancellation: AnyObject {
    func cancel()
}

@MainActor
public protocol RuntimeWakeScheduling: AnyObject {
    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation

    /// A wake for a planned block boundary, which must not be late. A
    /// scheduler with nothing better to offer uses its ordinary wake.
    func scheduleBoundary(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation
}

public extension RuntimeWakeScheduling {
    func scheduleBoundary(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        schedule(after: delay, action: action)
    }
}

@MainActor
public final class ContinuousRuntimeWakeScheduler: RuntimeWakeScheduling {
    /// How long before a boundary the app stops napping. A napping app's
    /// timers may be coalesced by seconds; holding the guard from before that
    /// window makes the last wait, and the pass after it, run at full speed.
    /// It is held only this close to a boundary, never all day.
    static let boundaryLead: TimeInterval = 15

    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    private let boundarySleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    /// Begins the boundary guard and returns what ends it.
    private let beginBoundaryGuard: @MainActor () -> (@MainActor () -> Void)

    public init() {
        sleepUntil = { try await Task.sleep(until: $0, tolerance: .zero, clock: .continuous) }
        boundarySleepUntil = { try await StrictWakeTimer.sleep(until: $0) }
        beginBoundaryGuard = {
            // User-initiated ends App Nap for this process; latency-critical
            // asks for the timer and I/O precision a boundary needs. Idle
            // system sleep stays allowed: a boundary does not keep the Mac up.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Scheduled block boundary")
            return { ProcessInfo.processInfo.endActivity(activity) }
        }
    }
    #if DEBUG
    /// Tests observe the absolute deadline a wake sleeps until, and when the
    /// boundary guard is held.
    init(sleepUntilForTesting: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void,
         boundaryGuardForTesting: @escaping @MainActor () -> (@MainActor () -> Void) = { {} }) {
        sleepUntil = sleepUntilForTesting
        boundarySleepUntil = sleepUntilForTesting
        beginBoundaryGuard = boundaryGuardForTesting
    }
    #endif

    /// Sleeps on a strict timer until `boundaryLead` before the deadline,
    /// then holds the boundary guard through the deadline and the action.
    public func scheduleBoundary(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay))
        let guardFrom = deadline.advanced(by: .seconds(-Self.boundaryLead))
        let planned = Date().addingTimeInterval(delay)
        let sleepUntil = boundarySleepUntil, beginGuard = beginBoundaryGuard
        let task = Task { @MainActor in
            do {
                if ContinuousClock.now < guardFrom { try await sleepUntil(guardFrom) }
                try Task.checkCancellation()
            } catch {
                return
            }
            let endGuard = beginGuard()
            defer { endGuard() }
            ScheduledBoundaryTiming.note(.guardBegan, planned: planned)
            do {
                try await sleepUntil(deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            await action()
        }
        return TaskRuntimeWakeCancellation(task: task)
    }

    public func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        #if DEBUG
        let requested = Date().timeIntervalSince1970
        RuntimeWakeTrace.note("wake schedule requested=\(RuntimeWakeTrace.stamp(requested)) delay=\(RuntimeWakeTrace.stamp(delay)) due=\(RuntimeWakeTrace.stamp(requested + delay))")
        #endif
        // One absolute deadline, taken when the wake is requested: a late
        // task start does not push it back. An explicit zero tolerance keeps
        // the system from widening the default leeway; measured in the app,
        // the default fired about 2.7 s after the requested instant.
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay))
        let sleepUntil = sleepUntil
        let task = Task { @MainActor in
            #if DEBUG
            RuntimeWakeTrace.note("wake sleep-start requested=\(RuntimeWakeTrace.stamp(requested)) at=\(RuntimeWakeTrace.stamp(Date()))")
            #endif
            do {
                try await sleepUntil(deadline)
            } catch {
                return
            }
            #if DEBUG
            RuntimeWakeTrace.note("wake sleep-end requested=\(RuntimeWakeTrace.stamp(requested)) at=\(RuntimeWakeTrace.stamp(Date())) cancelled=\(Task.isCancelled)")
            #endif
            guard !Task.isCancelled else {
                return
            }
            await action()
        }
        return TaskRuntimeWakeCancellation(task: task)
    }
}

@MainActor
private final class TaskRuntimeWakeCancellation: RuntimeWakeCancellation {
    private let task: Task<Void, Never>

    init(task: Task<Void, Never>) {
        self.task = task
    }

    func cancel() {
        task.cancel()
    }
}

/// A cancellable sleep until a continuous-clock deadline, on a strict,
/// leeway-free timer. The system is asked not to coalesce it with other
/// timers, which it otherwise may do by seconds for an app that is napping in
/// the background.
///
/// The strict timer runs on the wall clock, which like the continuous clock
/// keeps counting while the Mac sleeps. Unlike it, the wall clock can be set:
/// so the ordinary continuous sleep runs beside the strict timer, and the
/// deadline itself is always judged on the continuous clock. The wait is
/// never later than the ordinary sleep alone, and never ends before the
/// deadline.
enum StrictWakeTimer {
    @MainActor
    static func sleep(until deadline: ContinuousClock.Instant) async throws {
        while true {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return }
            let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await strictSleep(for: seconds) }
                group.addTask { try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous) }
                try await group.next()
                group.cancelAll()
            }
        }
    }

    private static func strictSleep(for seconds: TimeInterval) async throws {
        let wait = Wait()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                wait.start(after: seconds, continuation)
            }
        } onCancel: {
            wait.cancel()
        }
    }

    /// Resumes its continuation exactly once: when the timer fires, or with
    /// a cancellation, whichever comes first.
    private final class Wait: @unchecked Sendable {
        private let lock = NSLock()
        private var timer: (any DispatchSourceTimer)?
        private var continuation: CheckedContinuation<Void, any Error>?
        private var cancelled = false

        func start(after seconds: TimeInterval, _ continuation: CheckedContinuation<Void, any Error>) {
            lock.lock()
            if cancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInteractive))
            timer.schedule(wallDeadline: .now() + seconds, leeway: .nanoseconds(0))
            timer.setEventHandler { [weak self] in self?.finish(.success(())) }
            self.timer = timer
            self.continuation = continuation
            lock.unlock()
            timer.resume()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<Void, any Error>) {
            lock.lock()
            let continuation = continuation, timer = timer
            self.continuation = nil
            self.timer = nil
            lock.unlock()
            timer?.cancel()
            continuation?.resume(with: result)
        }
    }
}
