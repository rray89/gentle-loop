import Foundation
import os

/// Staged timing for scheduled block boundaries: when a boundary was planned,
/// when its timer fired, what was decided, when the Rest screen was shown or
/// dismissed, when the record was written and when what follows the write
/// was ready. One line per stage, each
/// with the planned instant and how late the stage is against it, so a run on
/// a real Mac shows where a delay comes from.
///
/// A line carries times and occurrence, execution and commit identifiers
/// only: no plan text, no app names, nothing the person typed.
///
/// After the fact:
/// `log show --last 2h --predicate 'subsystem == "com.gentleloop.mac" AND category == "boundary-timing"'`
/// Live:
/// `log stream --predicate 'subsystem == "com.gentleloop.mac" AND category == "boundary-timing"'`
enum ScheduledBoundaryTiming {
    static let subsystem = "com.gentleloop.mac"
    static let category = "boundary-timing"

    enum Stage: String, Sendable {
        /// A wake was scheduled for the planned instant.
        case armed
        /// App Nap and timer coalescing are held off ahead of the instant.
        case guardBegan = "guard-began"
        /// The wake's timer fired.
        case fired
        /// A fired wake that was no longer the current one; nothing ran.
        case discarded
        /// What happens at the boundary is decided; nothing is recorded yet.
        case decided
        case screenShown = "screen-shown"
        case screenDismissed = "screen-dismissed"
        /// A screen shown ahead of its record was taken back: the record did
        /// not follow.
        case screenWithdrawn = "screen-withdrawn"
        /// A screen dismissed ahead of its record was put back: the Rest goes on.
        case screenRestored = "screen-restored"
        case promptShown = "prompt-shown"
        /// A command's durable write returned: the record is on disk. From
        /// `decided` to here is the write itself.
        case persisted
        /// The owner's publication of that write reached the producer. From
        /// `persisted` to here is the read, audit and publication after it.
        case publicationReady = "publication-ready"
        /// The pass refused or failed; the producer's state says what follows.
        case failed
        /// The pass that handled the boundary ended.
        case passDone = "pass-done"
    }

    struct Event: Sendable {
        let stage: Stage
        /// The planned instant the stage belongs to, when there is one.
        let planned: Date?
        let at: Date
        let details: [String]

        /// Seconds after the planned instant; negative when ahead of it.
        var late: TimeInterval? { planned.map { at.timeIntervalSince($0) } }

        var line: String {
            var parts = ["stage=\(stage.rawValue)"]
            if let planned, let late {
                parts.append("planned=\(ScheduledBoundaryTiming.clockTime(planned))")
                parts.append(String(format: "late=%+.3fs", late))
            }
            return (parts + details).joined(separator: " ")
        }
    }

    private static let logger = Logger(subsystem: subsystem, category: category)
    private static let signposter = OSSignposter(subsystem: subsystem, category: category)

    /// `at` is the real wall clock, not an injected one: the log describes
    /// what happened on this Mac.
    static func note(_ stage: Stage, planned: Date?, _ details: [String] = []) {
        let event = Event(stage: stage, planned: planned, at: Date(), details: details)
        let line = event.line
        logger.notice("\(line, privacy: .public)")
        #if DEBUG
        recorderForTesting?.record(event)
        #endif
    }

    /// An Instruments interval over one boundary pass, from the timer firing
    /// to the end of the pass.
    static func beginPass() -> OSSignpostIntervalState {
        signposter.beginInterval("BoundaryPass", id: signposter.makeSignpostID())
    }

    static func endPass(_ state: OSSignpostIntervalState) {
        signposter.endInterval("BoundaryPass", state)
    }

    /// Local wall-clock time of day to the millisecond.
    static func clockTime(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        return String(format: "%02d:%02d:%02d.%03d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0,
                      min(999, (parts.nanosecond ?? 0) / 1_000_000))
    }

    static func id(_ label: String, _ value: UUID?) -> String? {
        value.map { "\(label)=\($0.uuidString)" }
    }

    #if DEBUG
    /// Collects the stages noted by the current task, for tests only.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Event] = []
        /// Called with each stage as it is noted, on the noting thread.
        private let observe: ((Event) -> Void)?
        init(observe: ((Event) -> Void)? = nil) { self.observe = observe }
        var events: [Event] { lock.withLock { stored } }
        var stages: [Stage] { events.map(\.stage) }
        func record(_ event: Event) {
            lock.withLock { stored.append(event) }
            observe?(event)
        }
    }
    @TaskLocal static var recorderForTesting: Recorder?
    #endif
}
