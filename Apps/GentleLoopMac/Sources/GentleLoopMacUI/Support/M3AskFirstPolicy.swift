import Foundation

import GentleLoopCore

public enum M3AskFirstTopology: String, Codable, CaseIterable, Sendable {
    case asymmetric
    case symmetric
}

enum M3AskFirstDecision: Equatable, Sendable {
    case ask
    case autoStart
    case confirmSameType
    case unavailable
}

/// The A08 topology trial is a pure policy choice. Persistence and execution
/// identity remain owned by the runtime transition command.
enum M3AskFirstPolicy {
    static func decision(
        from current: M3ActualKind?,
        to next: M3PlanKind,
        topology: M3AskFirstTopology
    ) -> M3AskFirstDecision {
        guard let current else { return .ask }
        switch current {
        case .idle:
            return .ask
        case .focus:
            return next == .focus ? .confirmSameType : .ask
        case .rest:
            if next == .rest { return .confirmSameType }
            return topology == .symmetric ? .ask : .autoStart
        case .away, .unavailable, .unknown:
            return .unavailable
        }
    }
}

public enum M3AskFirstRetryDelay: Int, Codable, CaseIterable, Sendable {
    case off = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case tenMinutes = 600

    var seconds: TimeInterval { TimeInterval(rawValue) }
}

enum M3AskFirstRetryDecision: Equatable, Sendable {
    case disabled
    case cancelledByAway
    case cancelledByClosedPending
    case cancelledAtOccurrenceEnd
    case cannotFitBeforeOccurrenceEnd
    case alreadyDelivered
    case wait(until: Date)
    case deliverFinalRetry
}

/// Computes the one optional final retry from the original ask boundary.
/// Hiding a card is intentionally absent from this value: it cannot move the
/// retry deadline or make a stale callback eligible.
enum M3AskFirstRetryPolicy {
    static func decision(
        now: Date,
        initialBoundary: Date,
        occurrenceEnd: Date,
        delay: M3AskFirstRetryDelay,
        pendingIsOpen: Bool,
        awayIsActive: Bool,
        finalRetryWasDelivered: Bool
    ) -> M3AskFirstRetryDecision {
        guard now.timeIntervalSinceReferenceDate.isFinite,
              initialBoundary.timeIntervalSinceReferenceDate.isFinite,
              occurrenceEnd.timeIntervalSinceReferenceDate.isFinite,
              initialBoundary < occurrenceEnd else {
            return .cancelledAtOccurrenceEnd
        }
        guard !awayIsActive else { return .cancelledByAway }
        guard pendingIsOpen else { return .cancelledByClosedPending }
        guard delay != .off else { return .disabled }

        let deadline = initialBoundary.addingTimeInterval(delay.seconds)
        guard deadline.timeIntervalSinceReferenceDate.isFinite else {
            return .cannotFitBeforeOccurrenceEnd
        }
        // The reminder must be strictly before the occurrence end. Equality
        // is already outside its actionable window.
        guard deadline < occurrenceEnd else {
            return .cannotFitBeforeOccurrenceEnd
        }
        guard now < occurrenceEnd else { return .cancelledAtOccurrenceEnd }
        guard !finalRetryWasDelivered else { return .alreadyDelivered }
        guard now >= deadline else { return .wait(until: deadline) }
        return .deliverFinalRetry
    }

    static func canStartWithoutBackfill(
        at now: Date,
        occurrenceStart: Date,
        occurrenceEnd: Date
    ) -> Bool {
        now.timeIntervalSinceReferenceDate.isFinite
            && occurrenceStart.timeIntervalSinceReferenceDate.isFinite
            && occurrenceEnd.timeIntervalSinceReferenceDate.isFinite
            && occurrenceStart <= now
            && now < occurrenceEnd
    }
}
