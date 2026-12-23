import Foundation
import Observation

/// Why scheduled reminders are, or are not, working right now. The menu bar
/// and the Schedule page show it so reminders never stop silently.
public enum ScheduleExecutionStatus: Equatable, Sendable {
    /// Reminders follow today's plan.
    case running
    /// "Pause reminders for today" is on; it resumes on the next local day.
    case remindersPausedToday
    /// Setup has not been finished, so nothing can remind yet.
    case setupNotFinished
    /// Today is not a workday or has no planned blocks.
    case noPlanToday
    /// Waiting until a display is awake and the session is active.
    case waitingForActiveDisplay
    /// Today's workday is over; reminders resume at the next workday.
    case waitingForNextWorkday(startsAt: Date?)
    /// Something needs checking; a retry may clear it.
    case blocked(reason: String?)
    /// Reminders could not start or continue.
    case couldNotRun(reason: String)

    public enum Tone: Equatable, Sendable {
        case normal
        case quiet
        case attention
    }

    public var title: String {
        switch self {
        case .running: "Reminders are on"
        case .remindersPausedToday: "Reminders paused for today"
        case .setupNotFinished: "Finish setup to get reminders"
        case .noPlanToday: "Nothing planned today"
        case .waitingForActiveDisplay: "Waiting for an active display"
        case .waitingForNextWorkday: "Waiting for the next workday"
        case .blocked: "Reminders need checking"
        case .couldNotRun: "Reminders could not start"
        }
    }

    /// One short line, or nil when the title says enough.
    public func explanation(timeZone: TimeZone = .autoupdatingCurrent,
                            locale: Locale = .autoupdatingCurrent) -> String? {
        switch self {
        case .running:
            return nil
        case .remindersPausedToday:
            return "The block in progress continues. Reminders resume automatically tomorrow."
        case .setupNotFinished:
            return "Gentle Loop needs your workdays before it can remind you."
        case .noPlanToday:
            return "There are no Focus or Rest blocks to remind you about today."
        case .waitingForActiveDisplay:
            return "Reminders continue when your Mac is awake and unlocked."
        case let .waitingForNextWorkday(startsAt):
            guard let startsAt else { return nil }
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.timeZone = timeZone
            style.locale = locale
            var weekday = Date.FormatStyle().weekday(.wide)
            weekday.timeZone = timeZone
            weekday.locale = locale
            return "Next: \(startsAt.formatted(weekday)) at \(startsAt.formatted(style))."
        case let .blocked(reason):
            return reason ?? "Something stopped today's reminders. Try again."
        case let .couldNotRun(reason):
            return reason
        }
    }

    public var recoveryAction: ScheduleExecutionRecoveryAction? {
        switch self {
        case .running, .waitingForActiveDisplay, .waitingForNextWorkday: nil
        case .remindersPausedToday: .resumeReminders
        case .setupNotFinished: .finishSetup
        case .noPlanToday: .openSchedule
        case .blocked: .retry
        case .couldNotRun: .openSchedule
        }
    }

    public var tone: Tone {
        switch self {
        case .running: .normal
        case .remindersPausedToday, .noPlanToday, .waitingForActiveDisplay, .waitingForNextWorkday: .quiet
        case .setupNotFinished, .blocked, .couldNotRun: .attention
        }
    }

    public var systemImage: String {
        switch self {
        case .running: "bell"
        case .remindersPausedToday: "bell.slash"
        case .setupNotFinished: "checklist"
        case .noPlanToday: "calendar"
        case .waitingForActiveDisplay: "display"
        case .waitingForNextWorkday: "moon.zzz"
        case .blocked, .couldNotRun: "exclamationmark.triangle"
        }
    }

    /// The pause hides an otherwise normal or waiting state; a problem that
    /// needs the person's attention stays visible.
    public func applyingRemindersPause(_ pausedToday: Bool) -> ScheduleExecutionStatus {
        guard pausedToday else { return self }
        switch self {
        case .running, .waitingForActiveDisplay, .remindersPausedToday: return .remindersPausedToday
        default: return self
        }
    }
}

/// A recovery entry a status row can offer. The identifier is stable so the
/// later executor wiring can route it.
public enum ScheduleExecutionRecoveryAction: String, Equatable, Sendable {
    case resumeReminders
    case finishSetup
    case openSchedule
    case retry

    public var title: String {
        switch self {
        case .resumeReminders: "Resume Reminders"
        case .finishSetup: "Finish Setup"
        case .openSchedule: "Open Schedule"
        case .retry: "Try Again"
        }
    }
}

/// The observable source the menu bar and Schedule page render. The executor
/// publishes into `status`; nil renders nothing.
@MainActor
@Observable
public final class ScheduleExecutionStatusSource {
    public var status: ScheduleExecutionStatus?
    @ObservationIgnored
    public var performRecovery: (@MainActor (ScheduleExecutionRecoveryAction) -> Void)?

    public init(
        status: ScheduleExecutionStatus? = nil,
        performRecovery: (@MainActor (ScheduleExecutionRecoveryAction) -> Void)? = nil
    ) {
        self.status = status
        self.performRecovery = performRecovery
    }
}

/// A Focus or Rest the scheduled executor has in progress: its kind, when it
/// began (its block's start, or the switch for a Focus started from a Rest)
/// and the run's own boundary for it (a Rest's extension, a Focus that keeps
/// running while the next block's Ask waits, the workday's end). `next` is
/// the planned block that starts at that boundary, if one does.
public struct ScheduledBlockInProgress: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case focus, rest }
    public struct Next: Equatable, Sendable {
        public let kind: Kind
        public let duration: TimeInterval
        public init(kind: Kind, duration: TimeInterval) { self.kind = kind; self.duration = duration }
    }
    /// While the next block's Ask waits: from `until` (the asked block's
    /// end, after which it can no longer start) the block runs on to
    /// `endsAt` with `next` instead. Nothing reconciles at that instant.
    public struct AfterAsk: Equatable, Sendable {
        public let until: Date
        public let endsAt: Date
        public let next: Next?
    }
    public let kind: Kind
    public let startsAt: Date
    public let endsAt: Date
    public let next: Next?
    public let afterAsk: AfterAsk?

    public init(kind: Kind, startsAt: Date, endsAt: Date, next: Next? = nil, afterAsk: AfterAsk? = nil) {
        self.kind = kind
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.next = next
        self.afterAsk = afterAsk
    }

    /// The block as it stands at `now`.
    func effective(at now: Date) -> ScheduledBlockInProgress {
        guard let afterAsk, now >= afterAsk.until else { return self }
        return .init(kind: kind, startsAt: startsAt, endsAt: afterAsk.endsAt, next: afterAsk.next)
    }

    var transition: StatusTransition {
        guard let next else { return .init(at: endsAt, destination: .end, plannedDurationSeconds: nil) }
        return .init(at: endsAt, destination: next.kind == .focus ? .focus : .rest,
                     plannedDurationSeconds: Int(next.duration))
    }

    /// Time left to the planned end; zero once it has passed (a Focus whose
    /// following Rest still waits for an answer keeps running past it).
    func remaining(at now: Date) -> TimeInterval {
        max(0, endsAt.timeIntervalSince(now))
    }

    func progress(at now: Date) -> Double? {
        let duration = endsAt.timeIntervalSince(startsAt)
        guard duration > 0 else { return nil }
        return min(1, max(0, now.timeIntervalSince(startsAt) / duration))
    }
}
