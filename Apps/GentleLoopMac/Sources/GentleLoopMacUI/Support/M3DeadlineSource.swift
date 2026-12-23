import Foundation

import GentleLoopCore

/// Session availability is evidence supplied by the lifecycle owner. Only a
/// confirmed active and unlocked user session may show a pointer companion.
public enum M3DeadlineSessionAvailability: String, Equatable, Sendable {
    case activeUnlocked
    case away
    case unavailable
    case unknown

    var permitsReminder: Bool {
        self != .unavailable
    }

    var permitsCompanion: Bool {
        self == .activeUnlocked
    }
}

/// App activation is separate from user-session availability. A background
/// app may still deliver; it is never reclassified as Away on that basis.
public enum M3DeadlineApplicationState: String, Equatable, Sendable {
    case foreground
    case background
}

/// A value-only observation consumed by the deadline source. Producers build
/// it from one immutable runtime/schedule read and advance `generation` whenever
/// that observation changes. This type has no repository or mutation handle.
public struct M3DeadlineScheduleObservation: Equatable, Sendable {
    public let planRevision: Int
    public let occurrences: [M3PlannedOccurrence]
    public let workdays: [M3WorkdaySnapshot]
    public let currentState: M3ActualKind?
    public let availability: M3DeadlineSessionAvailability
    public let applicationState: M3DeadlineApplicationState
    public let generation: UInt64

    public init(
        planRevision: Int,
        occurrences: [M3PlannedOccurrence],
        workdays: [M3WorkdaySnapshot],
        currentState: M3ActualKind?,
        availability: M3DeadlineSessionAvailability,
        applicationState: M3DeadlineApplicationState,
        generation: UInt64
    ) {
        self.planRevision = planRevision
        self.occurrences = occurrences
        self.workdays = workdays
        self.currentState = currentState
        self.availability = availability
        self.applicationState = applicationState
        self.generation = generation
    }
}

/// Generation-scoped identity used to reject stale timer and delivery callbacks.
public struct M3DeadlineIdentity: Equatable, Hashable, Sendable {
    public let occurrenceID: UUID
    public let planRevision: Int
    public let observationGeneration: UInt64

    public init(
        occurrenceID: UUID,
        planRevision: Int,
        observationGeneration: UInt64
    ) {
        self.occurrenceID = occurrenceID
        self.planRevision = planRevision
        self.observationGeneration = observationGeneration
    }

    public var notificationIdentifier: String {
        "gentle-loop.m3.heads-up.\(occurrenceID.uuidString.lowercased()).\(planRevision).\(observationGeneration)"
    }

    var deduplicationKey: M3DeadlineDeduplicationKey {
        M3DeadlineDeduplicationKey(
            occurrenceID: occurrenceID,
            planRevision: planRevision
        )
    }
}

/// Delivery dedupe survives observation-generation changes for the same
/// authored occurrence, including clock rollback and availability updates.
public struct M3DeadlineDeduplicationKey: Equatable, Hashable, Sendable {
    public let occurrenceID: UUID
    public let planRevision: Int

    public init(occurrenceID: UUID, planRevision: Int) {
        self.occurrenceID = occurrenceID
        self.planRevision = planRevision
    }
}

/// The one future heads-up deadline selected from an immutable observation.
public struct M3NextDeadline: Equatable, Sendable {
    public let identity: M3DeadlineIdentity
    public let occurrence: M3PlannedOccurrence
    public let deliveryAt: Date

    public var occurrenceStartsAt: Date { occurrence.startsAt }

    public init(
        identity: M3DeadlineIdentity,
        occurrence: M3PlannedOccurrence,
        deliveryAt: Date
    ) {
        self.identity = identity
        self.occurrence = occurrence
        self.deliveryAt = deliveryAt
    }
}

/// Computes only an advance heads-up. It never catches up a deadline after a
/// clock jump, applies transition policy, or writes runtime state.
public enum M3DeadlineSource {
    public static let advanceInterval: TimeInterval = 5 * 60

    public static func nextDeadline(
        in observation: M3DeadlineScheduleObservation,
        after now: Date,
        excluding delivered: Set<M3DeadlineDeduplicationKey> = []
    ) -> M3NextDeadline? {
        guard now.timeIntervalSinceReferenceDate.isFinite,
              observation.planRevision >= 0,
              observation.availability.permitsReminder,
              observation.currentState != .unavailable
        else {
            return nil
        }

        let occurrences = observation.occurrences
        guard occurrences.allSatisfy({
            $0.planRevision == observation.planRevision
                && $0.startsAt.timeIntervalSinceReferenceDate.isFinite
                && $0.endsAt.timeIntervalSinceReferenceDate.isFinite
                && $0.startsAt < $0.endsAt
        }) else {
            return nil
        }

        let ordered = occurrences.sorted {
            if $0.dateKey != $1.dateKey { return $0.dateKey < $1.dateKey }
            if $0.startsAt != $1.startsAt { return $0.startsAt < $1.startsAt }
            return $0.occurrenceID.uuidString < $1.occurrenceID.uuidString
        }

        // Invalid/overlapping authored topology fails closed. Back-to-back
        // blocks remain valid and naturally produce a heads-up at B.start,
        // which the strict-before-start rule below excludes.
        for pair in zip(ordered, ordered.dropFirst()) where
            pair.0.dateKey == pair.1.dateKey && pair.0.endsAt > pair.1.startsAt
        {
            return nil
        }

        let candidates = ordered.enumerated().compactMap { index, occurrence -> M3NextDeadline? in
            guard occurrence.startsAt > now,
                  !delivered.contains(M3DeadlineDeduplicationKey(
                    occurrenceID: occurrence.occurrenceID,
                    planRevision: occurrence.planRevision
                  )),
                  let workday = uniqueWorkday(
                    for: occurrence.dateKey,
                    in: observation.workdays
                  ),
                  workday.startsAt < workday.endsAt,
                  workday.startsAt <= occurrence.startsAt,
                  occurrence.startsAt < workday.endsAt,
                  occurrence.endsAt <= workday.endsAt,
                  ordered.filter({ $0.dateKey == occurrence.dateKey }).allSatisfy({
                    $0.startsAt >= workday.startsAt && $0.endsAt <= workday.endsAt
                  })
            else {
                return nil
            }

            let sameDayPredecessors = ordered[..<index].filter {
                $0.dateKey == occurrence.dateKey
            }
            let previous = sameDayPredecessors.last
            let proposedDeliveryAt = max(
                occurrence.startsAt.addingTimeInterval(-Self.advanceInterval),
                previous?.endsAt ?? .distantPast
            )

            // A first-block advance notification is valid only after Workday
            // coverage begins. A compressed deadline may equal B.start; that
            // is back-to-back and deliberately has no advance heads-up.
            guard proposedDeliveryAt >= workday.startsAt,
                  proposedDeliveryAt < workday.endsAt,
                  proposedDeliveryAt > now,
                  proposedDeliveryAt < occurrence.startsAt
            else {
                return nil
            }

            return M3NextDeadline(
                identity: M3DeadlineIdentity(
                    occurrenceID: occurrence.occurrenceID,
                    planRevision: occurrence.planRevision,
                    observationGeneration: observation.generation
                ),
                occurrence: occurrence,
                deliveryAt: proposedDeliveryAt
            )
        }

        return candidates.min {
            if $0.deliveryAt != $1.deliveryAt {
                return $0.deliveryAt < $1.deliveryAt
            }
            return $0.identity.occurrenceID.uuidString
                < $1.identity.occurrenceID.uuidString
        }
    }

    private static func uniqueWorkday(
        for localDayKey: String,
        in workdays: [M3WorkdaySnapshot]
    ) -> M3WorkdaySnapshot? {
        let matching = workdays.filter { $0.localDayKey == localDayKey }
        guard matching.count == 1,
              let workday = matching.first,
              workday.startsAt.timeIntervalSinceReferenceDate.isFinite,
              workday.endsAt.timeIntervalSinceReferenceDate.isFinite
        else {
            return nil
        }
        return workday
    }
}
