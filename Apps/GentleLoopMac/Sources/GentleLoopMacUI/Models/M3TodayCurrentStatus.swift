import Foundation

/// No persistence or policy owner is retained by these production presentation values.
enum M3TodayCurrentIntent: String, Equatable, Sendable, CaseIterable {
    case focusNow, restNow, endTemporary, startPending, skipPending, hidePending
    case onScreenRest, offScreenRest
}

struct M3TodayCurrentPendingIdentity: Equatable, Sendable {
    let generationID: UUID
    let occurrenceID: UUID
    let revision: Int
}

/// Frozen at render time. A caller revokes the presentationID on every data event,
/// failure, scenario replacement, and disposal, including changes with the same Actual.
struct M3TodayCurrentToken: Equatable, Sendable {
    let presentationID: UUID
    let executionID: UUID?
    let pending: M3TodayCurrentPendingIdentity?
}

struct M3TodayCurrentAction: Equatable, Sendable, Identifiable {
    let intent: M3TodayCurrentIntent
    let label: String
    let token: M3TodayCurrentToken
    var id: String { "a20.\(intent.rawValue)" }
}

enum M3TodayCurrentRestMode: String, Equatable, Sendable {
    case onScreen = "On-screen Rest"
    case offScreen = "Off-screen Rest"
}

struct M3TodayCurrentDeadline: Equatable, Sendable {
    let executionID: UUID
    let endsAt: Date
}

struct M3TodayCurrentNext: Equatable, Sendable {
    let occurrenceID: UUID
    let kind: M3PlanKind
    let title: String
    let startsAt: Date
    let endsAt: Date
    let isPending: Bool
}

struct M3TodayCurrentPresentation: Equatable, Sendable {
    let kind: M3ActualKind?
    let title: String
    let explanation: String
    let remainingSeconds: Int?
    let endsAt: Date?
    let isTemporary: Bool
    let restMode: M3TodayCurrentRestMode?
    let next: M3TodayCurrentNext?
    let pendingExplanation: String?
    let outcome: String?
    let actions: [M3TodayCurrentAction]
    let timeZoneIdentifier: String
    let awaitsRecordedTransition: Bool
    var actualLabel: String {
        kind?.rawValue.capitalized ?? (awaitsRecordedTransition ? "Status unavailable" : "Outside schedule")
    }
}

struct M3TodayCurrentStatus: Equatable, Sendable {
    let observedAt: Date
    let day: M3TodayTimelineDay
    let token: M3TodayCurrentToken
    let current: M3ActualInterval?
    let title: String
    let explanation: String
    let deadline: Date?
    let refreshAt: Date?
    let restMode: M3TodayCurrentRestMode?
    let next: M3TodayCurrentNext?
    let pending: M3PendingPayload?
    let outcome: String?
    let actions: [M3TodayCurrentAction]

    /// Pure time formatting/eligibility only. A tick cannot settle Pending, read
    /// a store, or manufacture the next Actual. Boundary transitions need facts.
    func presentation(at now: Date) -> M3TodayCurrentPresentation {
        let invalidClock = !now.timeIntervalSinceReferenceDate.isFinite || now < observedAt
        let trackingExpired = current != nil && day.workday.map { now >= $0.endsAt } == true
        let deadlineExpired = deadline.map { now >= $0 } == true
        let pendingExpired = pending?.askFirst.map { now >= $0.occurrenceEndsAt } == true
        let awaiting = trackingExpired || deadlineExpired || now >= day.end
            || (refreshAt.map { now >= $0 } ?? false)
        let available = invalidClock || awaiting ? [] : actions.filter { action in
            if [.focusNow, .restNow, .endTemporary, .startPending].contains(action.intent),
               let current, now <= current.startedAt { return false }
            return !pendingExpired || ![.startPending, .skipPending, .hidePending].contains(action.intent)
        }
        let pendingText: String?
        if let details = pending?.askFirst {
            if pendingExpired {
                pendingText = details.continuingFocusExecutionID == nil
                    ? "This offer has elapsed. Waiting for a recorded transition."
                    : "This Rest offer has elapsed. Focus continues until a recorded decision boundary."
            } else {
                switch details.promptState {
                case .visible: pendingText = "Awaiting your decision."
                case .hiddenUntilFinalRetry: pendingText = "Prompt hidden for now. The pending occurrence is unchanged."
                case .hiddenAfterFinalRetry: pendingText = "Prompt hidden after the final reminder. The pending occurrence is unchanged."
                }
            }
        } else { pendingText = nil }
        return .init(kind: current?.kind, title: current == nil && awaiting ? "Waiting for current status" : title,
            explanation: invalidClock ? "The displayed clock precedes these recorded facts. Refresh to continue."
                : awaiting ? "Waiting for a recorded transition. Runtime actions are unavailable." : explanation,
            remainingSeconds: !invalidClock && !awaiting ? deadline.map { max(0, Int(ceil($0.timeIntervalSince(now)))) } : nil,
            endsAt: !invalidClock && !awaiting ? deadline : nil,
            isTemporary: current.map { [.focus, .rest].contains($0.kind) && $0.plannedOccurrenceID == nil && $0.provenanceKind == .manual } ?? false,
            restMode: restMode, next: next, pendingExplanation: pendingText,
            outcome: outcome, actions: available, timeZoneIdentifier: day.timeZoneIdentifier,
            awaitsRecordedTransition: awaiting || invalidClock)
    }
}
