import Foundation

/// A sleep-inclusive monotonic reading that is comparable only within its scope.
public struct ContinuousClockReading: Codable, Equatable, Sendable {
    public let scopeID: UUID
    public let seconds: TimeInterval

    public init(scopeID: UUID, seconds: TimeInterval) {
        self.scopeID = scopeID
        self.seconds = seconds
    }
}

public struct ClockReading: Codable, Equatable, Sendable {
    /// Display and persistence projection; never authoritative for live duration.
    public let wallTime: Date
    public let continuousTime: ContinuousClockReading

    public init(
        wallTime: Date,
        continuousTime: ContinuousClockReading
    ) {
        self.wallTime = wallTime
        self.continuousTime = continuousTime
    }
}

public struct IntentClockAnchor: Codable, Equatable, Sendable {
    public let wallStartedAt: Date
    public let continuousStartedAt: ContinuousClockReading
    public let plannedDuration: TimeInterval
    /// Elapsed duration already accounted for before this process-local anchor.
    public let elapsedDurationBeforeContinuousAnchor: TimeInterval

    public init(
        wallStartedAt: Date,
        continuousStartedAt: ContinuousClockReading,
        plannedDuration: TimeInterval,
        elapsedDurationBeforeContinuousAnchor: TimeInterval = 0
    ) {
        self.wallStartedAt = wallStartedAt
        self.continuousStartedAt = continuousStartedAt
        self.plannedDuration = plannedDuration
        self.elapsedDurationBeforeContinuousAnchor =
            elapsedDurationBeforeContinuousAnchor
    }
}

public enum IntentKind: String, Codable, Equatable, Sendable {
    case focus
    case timedRest
}

public enum IntentSource: String, Codable, Equatable, Sendable {
    case manual
    case routine
    case schedule
}

public struct Intent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let kind: IntentKind
    public let source: IntentSource
    public let totalExtendedDuration: TimeInterval
    public let clockAnchor: IntentClockAnchor
    public let workdayInstanceID: UUID?
    public let routineOccurrenceID: UUID?
    public let scheduleOccurrenceID: ScheduleOccurrenceID?

    public var startedAt: Date {
        clockAnchor.wallStartedAt
    }

    public var plannedEnd: Date {
        clockAnchor.wallStartedAt.addingTimeInterval(
            clockAnchor.plannedDuration
        )
    }

    public init(
        id: UUID,
        kind: IntentKind,
        source: IntentSource,
        clockAnchor: IntentClockAnchor,
        workdayInstanceID: UUID?,
        routineOccurrenceID: UUID?,
        scheduleOccurrenceID: ScheduleOccurrenceID? = nil,
        totalExtendedDuration: TimeInterval = 0
    ) {
        self.id = id
        self.kind = kind
        self.source = source
        self.totalExtendedDuration = totalExtendedDuration
        self.clockAnchor = clockAnchor
        self.workdayInstanceID = workdayInstanceID
        self.routineOccurrenceID = routineOccurrenceID
        self.scheduleOccurrenceID = scheduleOccurrenceID
    }

    public init(
        id: UUID,
        kind: IntentKind,
        source: IntentSource,
        clockAnchor: IntentClockAnchor
    ) {
        self.init(
            id: id,
            kind: kind,
            source: source,
            clockAnchor: clockAnchor,
            workdayInstanceID: nil,
            routineOccurrenceID: nil,
            scheduleOccurrenceID: nil
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case source
        case totalExtendedDuration
        case clockAnchor
        case workdayInstanceID
        case routineOccurrenceID
        case scheduleOccurrenceID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(IntentKind.self, forKey: .kind)
        source = try container.decode(IntentSource.self, forKey: .source)
        totalExtendedDuration = try container.decodeIfPresent(
            TimeInterval.self,
            forKey: .totalExtendedDuration
        ) ?? 0
        clockAnchor = try container.decode(
            IntentClockAnchor.self,
            forKey: .clockAnchor
        )
        workdayInstanceID = try container.decodeIfPresent(
            UUID.self,
            forKey: .workdayInstanceID
        )
        routineOccurrenceID = try container.decodeIfPresent(
            UUID.self,
            forKey: .routineOccurrenceID
        )
        scheduleOccurrenceID = try container.decodeIfPresent(
            ScheduleOccurrenceID.self,
            forKey: .scheduleOccurrenceID
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(source, forKey: .source)
        try container.encode(
            totalExtendedDuration,
            forKey: .totalExtendedDuration
        )
        try container.encode(clockAnchor, forKey: .clockAnchor)
        try container.encode(
            workdayInstanceID,
            forKey: .workdayInstanceID
        )
        try container.encode(
            routineOccurrenceID,
            forKey: .routineOccurrenceID
        )
        try container.encode(
            scheduleOccurrenceID,
            forKey: .scheduleOccurrenceID
        )
    }

    public init(
        id: UUID,
        kind: IntentKind,
        source: IntentSource,
        clockAnchor: IntentClockAnchor,
        workdayInstanceID: UUID?
    ) {
        self.init(
            id: id,
            kind: kind,
            source: source,
            clockAnchor: clockAnchor,
            workdayInstanceID: workdayInstanceID,
            routineOccurrenceID: nil,
            scheduleOccurrenceID: nil
        )
    }

    /// A display projection. Reducer decisions use the authoritative method.
    public func wallProjectedRemainingDuration(at date: Date) -> TimeInterval {
        max(0, plannedEnd.timeIntervalSince(date))
    }

    /// Returns nil when the reading cannot be compared safely with this intent.
    public func authoritativeRemainingDuration(
        at reading: ClockReading
    ) -> TimeInterval? {
        guard
            clockAnchor.continuousStartedAt.scopeID
                == reading.continuousTime.scopeID,
            reading.continuousTime.seconds
                >= clockAnchor.continuousStartedAt.seconds
        else {
            return nil
        }

        let elapsed = reading.continuousTime.seconds
            - clockAnchor.continuousStartedAt.seconds
        return max(
            0,
            clockAnchor.plannedDuration
                - clockAnchor.elapsedDurationBeforeContinuousAnchor
                - elapsed
        )
    }

    /// The end this intent has when `reading` is the last time it was seen
    /// running.
    public func endDate(observedAt reading: ClockReading) -> Date {
        guard
            clockAnchor.continuousStartedAt.scopeID
                == reading.continuousTime.scopeID
        else {
            return reading.wallTime
        }
        return clockAnchor.wallStartedAt.addingTimeInterval(
            clockAnchor.elapsedDurationBeforeContinuousAnchor
                + reading.continuousTime.seconds
                - clockAnchor.continuousStartedAt.seconds
        )
    }

    /// Whether `reading` shows the intent running for any time at all. A
    /// recovery whose last saved reading does not has no length to record.
    public func wasObservedRunning(at reading: ClockReading) -> Bool {
        endDate(observedAt: reading) > startedAt
    }
}

public enum TerminalReason: String, Codable, Equatable, Sendable {
    case completed
    case endedEarly
    case elapsedWhileAway
    case skipped
    case cancelledByUser
    case missed
    case blockedByManual
    case suppressedByProtection
    case suppressedWhileAway
    case suppressedWhilePaused
    case pausedByUser
    case stoppedForToday
    case replacedByManual
    case supersededBySchedule
    case workWindowEnded
    case clockDiscontinuity
    case uncleanExit
    case accessRestricted
    case entitlementExpired
    case historyDeleted
}

public struct CompletedIntent: Codable, Equatable, Sendable {
    public let intent: Intent
    public let endedAt: Date
    public let reason: TerminalReason

    public init(intent: Intent, endedAt: Date, reason: TerminalReason) {
        self.intent = intent
        self.endedAt = endedAt
        self.reason = reason
    }
}

public enum PauseUntil: Codable, Equatable, Sendable {
    case indefinitely
    case date(Date)
}

public enum AutomationState: Codable, Equatable, Sendable {
    case running
    case paused(until: PauseUntil)
    case stoppedForLogicalWorkday(UUID)
    case suspendedForAccess
}

public enum SessionRejectionReason: Codable, Equatable, Sendable {
    case invalidClockReading
    case invalidDuration
    case accessSuspended
    case invalidActiveIntent
    case duplicateIntentID
    case duplicateWorkdayInstanceID
    case duplicateOccurrenceID
    case commandPredatesActiveIntent
    case continuousClockScopeMismatch
    case noActiveIntent
    case invalidRecoveryContext
    case invalidTrustedObservation
    case invalidRoutineContext
    case noPendingRoutineRest
    case routineLimitExceeded
    case invalidRoutineRest
    case invalidScheduleContext
    case invalidHistoryDeletionContext
    case noPendingScheduleOccurrence
    case scheduleLimitExceeded
    case invalidScheduledIntent
}

public enum ProtectionSuppressionSource:
    String,
    Codable,
    Equatable,
    Sendable
{
    case routine
    case schedule
}

public struct ProtectionSuppressionRecord:
    Codable,
    Equatable,
    Sendable
{
    public let source: ProtectionSuppressionSource
    public let confidence: RoutineProtectionConfidence
    public let suppressedAt: Date

    public init(
        source: ProtectionSuppressionSource,
        confidence: RoutineProtectionConfidence,
        suppressedAt: Date
    ) {
        self.source = source
        self.confidence = confidence
        self.suppressedAt = suppressedAt
    }
}

/// The durable, replayable result of reducing one idempotent command.
public enum SessionCommandResult: Codable, Equatable, Sendable {
    case applied
    case rejected(SessionRejectionReason)
}

public struct SessionState: Codable, Equatable, Sendable {
    public var activeIntent: Intent?
    public var automation: AutomationState
    public var completedIntents: [CompletedIntent]
    public var routineCompletedFocusCount: Int
    public var routineCadenceSequence: Int
    /// The logical workday that owns the current routine counter/debt.
    ///
    /// This intentionally survives the gap between work windows so the next
    /// logical workday can reset the cadence even after
    /// `currentWorkdayInstanceID` becomes nil.
    public var routineLogicalWorkdayID: UUID?
    public var workdayInstances: [WorkdayInstance]
    public var currentWorkdayInstanceID: UUID?
    public var pendingRoutineRest: RoutineRestOccurrence?
    public var activeRoutineRest: RoutineRestOccurrence?
    public var completedRoutineOccurrences: [CompletedRoutineOccurrence]
    public var pendingScheduleOccurrence: PendingScheduleOccurrence?
    public var activeScheduleOccurrence: ScheduleOccurrence?
    public var completedScheduleOccurrences: [CompletedScheduleOccurrence]
    public var lastScheduleEvaluationAt: Date?
    public var presenceTransitions: [PresenceTransition]
    public var historyRetentionPolicy: HistoryRetentionPolicy
    public var historyDeletionAt: Date?
    public var protectionSuppression: ProtectionSuppressionRecord?
    /// Exact prior results keyed by durable command idempotency key.
    public var commandResultsByID: [UUID: SessionCommandResult]

    public init(
        activeIntent: Intent?,
        automation: AutomationState,
        completedIntents: [CompletedIntent],
        routineCompletedFocusCount: Int,
        routineCadenceSequence: Int,
        routineLogicalWorkdayID: UUID?,
        workdayInstances: [WorkdayInstance],
        currentWorkdayInstanceID: UUID?,
        pendingRoutineRest: RoutineRestOccurrence?,
        activeRoutineRest: RoutineRestOccurrence?,
        completedRoutineOccurrences: [CompletedRoutineOccurrence],
        pendingScheduleOccurrence: PendingScheduleOccurrence? = nil,
        activeScheduleOccurrence: ScheduleOccurrence? = nil,
        completedScheduleOccurrences: [CompletedScheduleOccurrence] = [],
        lastScheduleEvaluationAt: Date? = nil,
        presenceTransitions: [PresenceTransition] = [],
        historyRetentionPolicy: HistoryRetentionPolicy = .ninetyDays,
        historyDeletionAt: Date? = nil,
        protectionSuppression: ProtectionSuppressionRecord? = nil,
        commandResultsByID: [UUID: SessionCommandResult]
    ) {
        self.activeIntent = activeIntent
        self.automation = automation
        self.completedIntents = completedIntents
        self.routineCompletedFocusCount = routineCompletedFocusCount
        self.routineCadenceSequence = routineCadenceSequence
        self.routineLogicalWorkdayID = routineLogicalWorkdayID
        self.workdayInstances = workdayInstances
        self.currentWorkdayInstanceID = currentWorkdayInstanceID
        self.pendingRoutineRest = pendingRoutineRest
        self.activeRoutineRest = activeRoutineRest
        self.completedRoutineOccurrences = completedRoutineOccurrences
        self.pendingScheduleOccurrence = pendingScheduleOccurrence
        self.activeScheduleOccurrence = activeScheduleOccurrence
        self.completedScheduleOccurrences = completedScheduleOccurrences
        self.lastScheduleEvaluationAt = lastScheduleEvaluationAt
        self.presenceTransitions = presenceTransitions
        self.historyRetentionPolicy = historyRetentionPolicy
        self.historyDeletionAt = historyDeletionAt
        self.protectionSuppression = protectionSuppression
        self.commandResultsByID = commandResultsByID
    }

    public init(
        activeIntent: Intent?,
        automation: AutomationState,
        completedIntents: [CompletedIntent],
        routineCompletedFocusCount: Int,
        commandResultsByID: [UUID: SessionCommandResult]
    ) {
        self.init(
            activeIntent: activeIntent,
            automation: automation,
            completedIntents: completedIntents,
            routineCompletedFocusCount: routineCompletedFocusCount,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: nil,
            workdayInstances: [],
            currentWorkdayInstanceID: nil,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            pendingScheduleOccurrence: nil,
            activeScheduleOccurrence: nil,
            completedScheduleOccurrences: [],
            lastScheduleEvaluationAt: nil,
            presenceTransitions: [],
            commandResultsByID: commandResultsByID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case activeIntent
        case automation
        case completedIntents
        case routineCompletedFocusCount
        case routineCadenceSequence
        case routineLogicalWorkdayID
        case workdayInstances
        case currentWorkdayInstanceID
        case pendingRoutineRest
        case activeRoutineRest
        case completedRoutineOccurrences
        case pendingScheduleOccurrence
        case activeScheduleOccurrence
        case completedScheduleOccurrences
        case lastScheduleEvaluationAt
        case presenceTransitions
        case historyRetentionPolicy
        case historyDeletionAt
        case protectionSuppression
        case commandResultsByID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activeIntent = try container.decodeIfPresent(
            Intent.self,
            forKey: .activeIntent
        )
        automation = try container.decode(
            AutomationState.self,
            forKey: .automation
        )
        completedIntents = try container.decode(
            [CompletedIntent].self,
            forKey: .completedIntents
        )
        routineCompletedFocusCount = try container.decode(
            Int.self,
            forKey: .routineCompletedFocusCount
        )
        routineCadenceSequence = try container.decodeIfPresent(
            Int.self,
            forKey: .routineCadenceSequence
        ) ?? 0
        routineLogicalWorkdayID = try container.decodeIfPresent(
            UUID.self,
            forKey: .routineLogicalWorkdayID
        )
        workdayInstances = try container.decodeIfPresent(
            [WorkdayInstance].self,
            forKey: .workdayInstances
        ) ?? []
        currentWorkdayInstanceID = try container.decodeIfPresent(
            UUID.self,
            forKey: .currentWorkdayInstanceID
        )
        pendingRoutineRest = try container.decodeIfPresent(
            RoutineRestOccurrence.self,
            forKey: .pendingRoutineRest
        )
        activeRoutineRest = try container.decodeIfPresent(
            RoutineRestOccurrence.self,
            forKey: .activeRoutineRest
        )
        completedRoutineOccurrences = try container.decodeIfPresent(
            [CompletedRoutineOccurrence].self,
            forKey: .completedRoutineOccurrences
        ) ?? []
        pendingScheduleOccurrence = try container.decodeIfPresent(
            PendingScheduleOccurrence.self,
            forKey: .pendingScheduleOccurrence
        )
        activeScheduleOccurrence = try container.decodeIfPresent(
            ScheduleOccurrence.self,
            forKey: .activeScheduleOccurrence
        )
        completedScheduleOccurrences = try container.decodeIfPresent(
            [CompletedScheduleOccurrence].self,
            forKey: .completedScheduleOccurrences
        ) ?? []
        lastScheduleEvaluationAt = try container.decodeIfPresent(
            Date.self,
            forKey: .lastScheduleEvaluationAt
        )
        presenceTransitions = try container.decodeIfPresent(
            [PresenceTransition].self,
            forKey: .presenceTransitions
        ) ?? []
        historyRetentionPolicy = try container.decodeIfPresent(
            HistoryRetentionPolicy.self,
            forKey: .historyRetentionPolicy
        ) ?? .ninetyDays
        historyDeletionAt = try container.decodeIfPresent(
            Date.self,
            forKey: .historyDeletionAt
        )
        protectionSuppression = try container.decodeIfPresent(
            ProtectionSuppressionRecord.self,
            forKey: .protectionSuppression
        )
        commandResultsByID = try container.decode(
            [UUID: SessionCommandResult].self,
            forKey: .commandResultsByID
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(activeIntent, forKey: .activeIntent)
        try container.encode(automation, forKey: .automation)
        try container.encode(completedIntents, forKey: .completedIntents)
        try container.encode(
            routineCompletedFocusCount,
            forKey: .routineCompletedFocusCount
        )
        try container.encode(
            routineCadenceSequence,
            forKey: .routineCadenceSequence
        )
        try container.encode(
            routineLogicalWorkdayID,
            forKey: .routineLogicalWorkdayID
        )
        try container.encode(workdayInstances, forKey: .workdayInstances)
        try container.encode(
            currentWorkdayInstanceID,
            forKey: .currentWorkdayInstanceID
        )
        try container.encode(
            pendingRoutineRest,
            forKey: .pendingRoutineRest
        )
        try container.encode(
            activeRoutineRest,
            forKey: .activeRoutineRest
        )
        try container.encode(
            completedRoutineOccurrences,
            forKey: .completedRoutineOccurrences
        )
        try container.encode(
            pendingScheduleOccurrence,
            forKey: .pendingScheduleOccurrence
        )
        try container.encode(
            activeScheduleOccurrence,
            forKey: .activeScheduleOccurrence
        )
        try container.encode(
            completedScheduleOccurrences,
            forKey: .completedScheduleOccurrences
        )
        try container.encode(
            lastScheduleEvaluationAt,
            forKey: .lastScheduleEvaluationAt
        )
        try container.encode(
            presenceTransitions,
            forKey: .presenceTransitions
        )
        try container.encode(
            historyRetentionPolicy,
            forKey: .historyRetentionPolicy
        )
        try container.encode(
            historyDeletionAt,
            forKey: .historyDeletionAt
        )
        try container.encode(
            protectionSuppression,
            forKey: .protectionSuppression
        )
        // Dictionary<UUID, Value> uses alternating JSON key/value elements.
        // Preserve that codec while making snapshots and retention candidates
        // deterministic across processes and repeated decodes.
        var results = container.nestedUnkeyedContainer(forKey: .commandResultsByID)
        for id in commandResultsByID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            try results.encode(id)
            try results.encode(commandResultsByID[id]!)
        }
    }
}
