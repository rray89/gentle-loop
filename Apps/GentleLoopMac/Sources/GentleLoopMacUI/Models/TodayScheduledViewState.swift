import Foundation

/// What the scheduled executor's open run is in and asks. Display only.
struct ScheduledRunNow: Equatable, Sendable {
    let current: M3ActualInterval?
    /// The Ask First prompt that can be answered now.
    let pending: M3PendingPayload?
}

/// Today while the scheduled executor owns reminders: the current status,
/// the plan beside what was recorded, and the day's goals.
struct TodayScheduledViewState: Equatable, Sendable {
    /// Who carries out the current status's own actions.
    enum CurrentOwner: Equatable, Sendable {
        /// The scheduled executor's run.
        case run
        /// A Focus or Rest started by hand, or nothing in progress.
        case manualTimer
    }

    let status: M3TodayCurrentStatus
    let currentOwner: CurrentOwner
    let timeline: M3TodayTimelineProjection
    let goals: M3TodayGoalsProjection
}
