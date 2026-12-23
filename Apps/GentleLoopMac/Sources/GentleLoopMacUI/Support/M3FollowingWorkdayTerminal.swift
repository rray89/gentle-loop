import Foundation
import GentleLoopCore

/// Read-only evidence from a finished, isolated V1 day. A coverage refusal can
/// also mean an overdue Actual is still open, so refusal alone is insufficient.
struct M3FollowingWorkdayTerminal: Equatable {
    let workday: M3WorkdaySnapshot
    let policy: SelectedDayPlanStartPolicy

    static func read(_ snapshot: M3DataSnapshot) throws -> Self {
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot),
              audit.origin.domain == "isolated", let policy = audit.context.globalPolicy,
              let end = audit.context.globalTrackingEnd,
              let workday = audit.origin.coverage.days.compactMap(\.workday).first(where: { $0.endsAt == end }),
              audit.context.globalTrackingEnded(snapshot, at: audit.latest.checkpoint.at),
              snapshot.runtime?.activeExecutionID == nil,
              snapshot.actualIntervals.allSatisfy({ interval in interval.endedAt.map { $0 <= end } == true }),
              snapshot.lifecycleIntervals.allSatisfy({ interval in interval.endedAt.map { $0 <= end } == true }),
              try M3NativeAskEpisode.pending(snapshot)?.status != .awaitingDecision else {
            throw M3NativeSessionError.invalidAuthority
        }
        return Self(workday: workday, policy: policy.mode)
    }
}
