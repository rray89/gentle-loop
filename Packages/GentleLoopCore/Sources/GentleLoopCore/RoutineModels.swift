import Foundation

public struct RoutineCadence: Codable, Equatable, Sendable {
    public static let recommended = RoutineCadence(
        focusDuration: 50 * 60,
        shortRestDuration: 10 * 60,
        longRestDuration: 20 * 60,
        longRestAfterFocusCount: 3,
        headsUpDuration: 30
    )

    public let focusDuration: TimeInterval
    public let shortRestDuration: TimeInterval
    public let longRestDuration: TimeInterval
    public let longRestAfterFocusCount: Int
    public let headsUpDuration: TimeInterval

    public var isValid: Bool {
        focusDuration.isFinite
            && focusDuration > 0
            && shortRestDuration.isFinite
            && shortRestDuration > 0
            && longRestDuration.isFinite
            && longRestDuration > 0
            && longRestAfterFocusCount > 0
            && headsUpDuration.isFinite
            && headsUpDuration >= 0
    }

    public init(
        focusDuration: TimeInterval,
        shortRestDuration: TimeInterval,
        longRestDuration: TimeInterval,
        longRestAfterFocusCount: Int,
        headsUpDuration: TimeInterval
    ) {
        self.focusDuration = focusDuration
        self.shortRestDuration = shortRestDuration
        self.longRestDuration = longRestDuration
        self.longRestAfterFocusCount = longRestAfterFocusCount
        self.headsUpDuration = headsUpDuration
    }
}

public enum RoutineRestKind: String, Codable, Equatable, Sendable {
    case short
    case long
}

public struct RoutineRestOccurrence: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let revision: Int
    public let workdayInstanceID: UUID
    public let logicalWorkdayID: UUID
    public let cadenceSequence: Int
    public let kind: RoutineRestKind
    public let plannedDuration: TimeInterval
    public let scheduledStartAt: Date
    public let latestStartAt: Date
    public let totalSnoozedDuration: TimeInterval
    public let totalProtectionDeferredDuration: TimeInterval
    public let pendingProtectionConfidence: RoutineProtectionConfidence?
    public let totalExtendedDuration: TimeInterval

    public init(
        id: UUID,
        revision: Int,
        workdayInstanceID: UUID,
        logicalWorkdayID: UUID,
        cadenceSequence: Int,
        kind: RoutineRestKind,
        plannedDuration: TimeInterval,
        scheduledStartAt: Date,
        latestStartAt: Date,
        totalSnoozedDuration: TimeInterval,
        totalProtectionDeferredDuration: TimeInterval = 0,
        pendingProtectionConfidence: RoutineProtectionConfidence? = nil,
        totalExtendedDuration: TimeInterval
    ) {
        self.id = id
        self.revision = revision
        self.workdayInstanceID = workdayInstanceID
        self.logicalWorkdayID = logicalWorkdayID
        self.cadenceSequence = cadenceSequence
        self.kind = kind
        self.plannedDuration = plannedDuration
        self.scheduledStartAt = scheduledStartAt
        self.latestStartAt = latestStartAt
        self.totalSnoozedDuration = totalSnoozedDuration
        self.totalProtectionDeferredDuration =
            totalProtectionDeferredDuration
        self.pendingProtectionConfidence = pendingProtectionConfidence
        self.totalExtendedDuration = totalExtendedDuration
    }

    public func snoozed(by duration: TimeInterval) -> RoutineRestOccurrence {
        RoutineRestOccurrence(
            id: id,
            revision: revision + 1,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: cadenceSequence,
            kind: kind,
            plannedDuration: plannedDuration,
            scheduledStartAt: scheduledStartAt.addingTimeInterval(duration),
            latestStartAt: latestStartAt,
            totalSnoozedDuration: totalSnoozedDuration + duration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration,
            pendingProtectionConfidence: pendingProtectionConfidence,
            totalExtendedDuration: totalExtendedDuration
        )
    }

    public func deferredByProtection(
        by duration: TimeInterval
    ) -> RoutineRestOccurrence {
        RoutineRestOccurrence(
            id: id,
            revision: revision + 1,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: cadenceSequence,
            kind: kind,
            plannedDuration: plannedDuration,
            scheduledStartAt: min(
                scheduledStartAt.addingTimeInterval(duration),
                latestStartAt
            ),
            latestStartAt: latestStartAt,
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration + duration,
            pendingProtectionConfidence: .blocked,
            totalExtendedDuration: totalExtendedDuration
        )
    }

    public func awaitingProtection(
        _ confidence: RoutineProtectionConfidence
    ) -> RoutineRestOccurrence {
        guard pendingProtectionConfidence != confidence else {
            return self
        }
        return RoutineRestOccurrence(
            id: id,
            revision: revision + 1,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: cadenceSequence,
            kind: kind,
            plannedDuration: plannedDuration,
            scheduledStartAt: scheduledStartAt,
            latestStartAt: latestStartAt,
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration,
            pendingProtectionConfidence: confidence,
            totalExtendedDuration: totalExtendedDuration
        )
    }

    public func overridingProtection() -> RoutineRestOccurrence {
        RoutineRestOccurrence(
            id: id,
            revision: revision + 1,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: cadenceSequence,
            kind: kind,
            plannedDuration: plannedDuration,
            scheduledStartAt: scheduledStartAt,
            latestStartAt: latestStartAt,
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration,
            pendingProtectionConfidence: pendingProtectionConfidence,
            totalExtendedDuration: totalExtendedDuration
        )
    }

    public func extended(by duration: TimeInterval) -> RoutineRestOccurrence {
        RoutineRestOccurrence(
            id: id,
            revision: revision + 1,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: cadenceSequence,
            kind: kind,
            plannedDuration: plannedDuration,
            scheduledStartAt: scheduledStartAt,
            latestStartAt: latestStartAt,
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration,
            pendingProtectionConfidence: pendingProtectionConfidence,
            totalExtendedDuration: totalExtendedDuration + duration
        )
    }
}

public struct CompletedRoutineOccurrence: Codable, Equatable, Sendable {
    public let occurrence: RoutineRestOccurrence
    public let endedAt: Date
    public let reason: TerminalReason

    public init(
        occurrence: RoutineRestOccurrence,
        endedAt: Date,
        reason: TerminalReason
    ) {
        self.occurrence = occurrence
        self.endedAt = endedAt
        self.reason = reason
    }
}

public enum RoutineProtectionConfidence: String, Codable, Equatable, Sendable {
    case blocked
    case clear
    case unknown
}

public struct RoutineCommandIDs: Equatable, Sendable {
    public let workdayInstanceID: UUID
    public let logicalWorkdayID: UUID
    public let nextIntentID: UUID
    public let nextOccurrenceID: UUID

    public init(
        workdayInstanceID: UUID,
        logicalWorkdayID: UUID,
        nextIntentID: UUID,
        nextOccurrenceID: UUID
    ) {
        self.workdayInstanceID = workdayInstanceID
        self.logicalWorkdayID = logicalWorkdayID
        self.nextIntentID = nextIntentID
        self.nextOccurrenceID = nextOccurrenceID
    }
}

public struct RoutineReconciliationContext: Equatable, Sendable {
    public let workWindow: WorkWindowMatch?
    public let cadence: RoutineCadence
    public let presence: IntentDeadlinePresence
    public let protection: RoutineProtectionConfidence
    public let ids: RoutineCommandIDs

    public init(
        workWindow: WorkWindowMatch?,
        cadence: RoutineCadence,
        presence: IntentDeadlinePresence,
        protection: RoutineProtectionConfidence,
        ids: RoutineCommandIDs
    ) {
        self.workWindow = workWindow
        self.cadence = cadence
        self.presence = presence
        self.protection = protection
        self.ids = ids
    }
}
