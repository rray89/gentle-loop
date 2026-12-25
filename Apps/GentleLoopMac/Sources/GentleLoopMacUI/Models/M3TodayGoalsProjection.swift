import Foundation

/// A detached, immutable accounting result at one explicit observation time.
/// No clock, store, settings resolver or rendered timeline participates in it.
struct M3TodayGoalsProjection: Equatable, Sendable {
    let day: M3TodayTimelineDay
    let observedAt: Date
    let plannedFocusSeconds: TimeInterval
    let plannedRestSeconds: TimeInterval
    let actualFocusSeconds: TimeInterval
    let guidedRestSeconds: TimeInterval
    let awaySeconds: TimeInterval
    let excludedExecutionIDs: [UUID]
    let summaryReasons: [M3TodayGoalsSummaryReason]

    var restCreditSeconds: TimeInterval { guidedRestSeconds + awaySeconds }
    var focusPercentage: Double? {
        plannedFocusSeconds > 0 ? actualFocusSeconds / plannedFocusSeconds * 100 : nil
    }
    var restPercentage: Double? {
        plannedRestSeconds > 0 ? min(100, restCreditSeconds / plannedRestSeconds * 100) : nil
    }
}

struct M3TodayGoalsSummaryReason: Equatable, Sendable, Identifiable {
    enum Kind: String, Equatable, Sendable {
        case pendingFocus, missedNoResponse, expiredNoResponse, skipped, awayInterruption, awayCredit
        case protectedFocus, protectedIdle, protectedSuppression
        case temporaryFocus, temporaryRest, unavailable, unknown, excludedShortExecution
        case remindersPaused
    }
    let id: String
    let kind: Kind
    let explanation: String
    let occurrenceID: UUID?
    let executionID: UUID?
    /// Source journal IDs, retained so explanations remain auditable.
    let evidenceIDs: [UUID]
}

enum M3TodayGoalsError: Error, Equatable, LocalizedError {
    case invalidSnapshot, inconsistentWorkday, missingWorkday, futureActual
    case incompleteCoverage, invalidEvidence, unresolvedBoundary

    var errorDescription: String? {
        switch self {
        case .invalidSnapshot: "Goals are unavailable because the recorded intervals are inconsistent."
        case .inconsistentWorkday: "Goals are unavailable because the recorded schedule boundaries do not agree."
        case .missingWorkday: "Goals are unavailable because a recorded interval has no reliable Workday."
        case .futureActual: "Goals are unavailable because execution facts extend beyond this snapshot."
        case .incompleteCoverage: "Goals are unavailable because part of the elapsed schedule has no recorded evidence."
        case .invalidEvidence: "Goals are unavailable because a recorded explanation could not be verified."
        case .unresolvedBoundary: "Goals are unavailable until the open execution's schedule boundary is resolved."
        }
    }
}
