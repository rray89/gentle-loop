import Foundation

import GentleLoopCore

public enum M3PlanKind: String, Codable, Equatable, Sendable {
    case focus
    case rest
}

public enum M3ActualKind: String, Codable, Equatable, Sendable {
    case focus
    case rest
    case idle
    case away
    case unavailable
    case unknown
}

public enum M3ActualProvenanceKind: String, Codable, Equatable, Sendable {
    case manual
    case routine
    case schedule
    case selectedDayPlan
}

public struct M3PlannedOccurrence: Codable, Equatable, Sendable {
    public let occurrenceID: UUID
    public let dateKey: String
    public let planRevision: Int
    public let kind: M3PlanKind
    public let startsAt: Date
    public let endsAt: Date
    public let anchorTimeZoneIdentifier: String

    public init(
        occurrenceID: UUID,
        dateKey: String,
        planRevision: Int,
        kind: M3PlanKind,
        startsAt: Date,
        endsAt: Date,
        anchorTimeZoneIdentifier: String
    ) {
        self.occurrenceID = occurrenceID
        self.dateKey = dateKey
        self.planRevision = planRevision
        self.kind = kind
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.anchorTimeZoneIdentifier = anchorTimeZoneIdentifier
    }
}

public struct M3ActualInterval: Codable, Equatable, Sendable {
    public let executionID: UUID
    public let kind: M3ActualKind
    public let startedAt: Date
    public let endedAt: Date?
    /// Nil is intentional for manually started or otherwise unbound states.
    /// The UUID is retained even after a future-plan edit removes the current
    /// occurrence row, so historical Actual never depends on mutable plan data.
    public let plannedOccurrenceID: UUID?
    /// Encoded stable identity for legacy routine/schedule bindings whose
    /// identity shape is not a selected-day block UUID.
    public let provenanceKind: M3ActualProvenanceKind
    public let provenancePayload: Data?
    /// Stable, privacy-minimal explanation for how this interval was formed.
    public let reasonCode: String
    /// Structured lifecycle/scheduler evidence. It must never contain captured
    /// keyboard, window, screen, URL, audio, or other activity content.
    public let evidencePayload: Data?
    /// Immutable reporting boundary that applied when this fact was recorded.
    public let workdaySnapshot: M3WorkdaySnapshot?

    public init(
        executionID: UUID,
        kind: M3ActualKind,
        startedAt: Date,
        endedAt: Date?,
        plannedOccurrenceID: UUID?,
        provenanceKind: M3ActualProvenanceKind? = nil,
        provenancePayload: Data? = nil,
        reasonCode: String = "legacy",
        evidencePayload: Data? = nil,
        workdaySnapshot: M3WorkdaySnapshot? = nil
    ) {
        self.executionID = executionID
        self.kind = kind
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.plannedOccurrenceID = plannedOccurrenceID
        self.provenanceKind = provenanceKind
            ?? (plannedOccurrenceID == nil ? .manual : .selectedDayPlan)
        self.provenancePayload = provenancePayload
        self.reasonCode = reasonCode
        self.evidencePayload = evidencePayload
        self.workdaySnapshot = workdaySnapshot
    }
}

public struct M3WorkdaySnapshot: Codable, Equatable, Sendable {
    public let ruleID: UUID
    public let ruleRevision: Int
    public let localDayKey: String
    public let startsAt: Date
    public let endsAt: Date
    public let timeZoneIdentifier: String

    public init(
        ruleID: UUID,
        ruleRevision: Int,
        localDayKey: String,
        startsAt: Date,
        endsAt: Date,
        timeZoneIdentifier: String
    ) {
        self.ruleID = ruleID
        self.ruleRevision = ruleRevision
        self.localDayKey = localDayKey
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.timeZoneIdentifier = timeZoneIdentifier
    }
}

public enum M3LifecycleKind: String, Codable, Equatable, Sendable {
    case away
    case unavailable
    case unknown
}

public struct M3LifecycleInterval: Codable, Equatable, Sendable {
    public let intervalID: UUID
    public let kind: M3LifecycleKind
    public let startedAt: Date
    public let endedAt: Date?
    public let reasonCode: String
    public let evidencePayload: Data?

    public init(
        intervalID: UUID,
        kind: M3LifecycleKind,
        startedAt: Date,
        endedAt: Date?,
        reasonCode: String,
        evidencePayload: Data? = nil
    ) {
        self.intervalID = intervalID
        self.kind = kind
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.reasonCode = reasonCode
        self.evidencePayload = evidencePayload
    }
}

/// Definite system signals that may interrupt native execution. Unknown
/// screen-lock state, generic input idle, and Screen Saver are deliberately
/// absent from this enum.
public enum M3AwayReason: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case locked
    case machineSleeping
    case displaySleeping
    case switchedAwayFromThisSession
}

public enum M3AwayReasonChange: Codable, Equatable, Sendable {
    case added(M3AwayReason)
    case removed(M3AwayReason)
    case reasonsChanged(added: [M3AwayReason], removed: [M3AwayReason])
    case timeContextChanged
    case workdayStarted
    case workdayEnded
}

public struct M3AwayReasonEvent: Codable, Equatable, Sendable {
    public let eventID: UUID
    public let streamID: UUID
    public let order: UInt64
    public let at: Date
    public let change: M3AwayReasonChange

    public init(eventID: UUID, streamID: UUID, order: UInt64, at: Date,
                change: M3AwayReasonChange) {
        self.eventID = eventID
        self.streamID = streamID
        self.order = order
        self.at = at
        self.change = change
    }
}

/// Privacy-minimal checkpoint stored in the existing lifecycle evidence blob.
public struct M3AwayLifecycleEvidence: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public let version: Int
    public let activeReasons: [M3AwayReason]
    public let lastEvent: M3AwayReasonEvent
    public let history: [M3AwayReasonEvent]

    public init(version: Int = currentVersion, activeReasons: [M3AwayReason],
                lastEvent: M3AwayReasonEvent, history: [M3AwayReasonEvent]) {
        self.version = version
        self.activeReasons = activeReasons.sorted { $0.rawValue < $1.rawValue }
        self.lastEvent = lastEvent
        self.history = history
    }
}

public struct M3AwayActualEvidence: Codable, Equatable, Sendable {
    public let lifecycleIntervalID: UUID
    public let activeReasons: [M3AwayReason]
    public let signalAt: Date

    public init(lifecycleIntervalID: UUID, activeReasons: [M3AwayReason], signalAt: Date) {
        self.lifecycleIntervalID = lifecycleIntervalID
        self.activeReasons = activeReasons.sorted { $0.rawValue < $1.rawValue }
        self.signalAt = signalAt
    }
}

/// The A16-only Pending payload. It records the minimum versioned state
/// needed to prove interruption while preserving the action audit already in
/// `M3ActionEvent`; it does not define reminder or no-response policy.
public struct M3PendingPayload: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let eventKind = "m3.pending.state.v1"
    public enum Status: String, Codable, Equatable, Sendable {
        case awaitingDecision
        case interruptedByAway
        /// A08 terminal state. The outcome event carries whether the user
        /// started/skipped or whether the offer expired without a response.
        case closed
    }

    public let version: Int
    public let generationID: UUID
    public let occurrenceID: UUID
    public let status: Status
    public let revision: Int
    public let createdAt: Date
    public let updatedAt: Date
    /// Absent for historic A16 v1 records. A16 can interrupt those records,
    /// but A08 policy must never infer a retry or planned occurrence from nil.
    public let askFirst: M3AskFirstPendingDetails?

    public init(version: Int = currentVersion, generationID: UUID, occurrenceID: UUID,
                status: Status, revision: Int, createdAt: Date, updatedAt: Date,
                askFirst: M3AskFirstPendingDetails? = nil) {
        self.version = version
        self.generationID = generationID
        self.occurrenceID = occurrenceID
        self.status = status
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.askFirst = askFirst
    }

    public func validate() throws {
        guard version == Self.currentVersion, revision >= 0,
              createdAt.timeIntervalSinceReferenceDate.isFinite,
              updatedAt.timeIntervalSinceReferenceDate.isFinite,
              updatedAt >= createdAt else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        try askFirst?.validate()
    }

    public static func current(in events: [M3ActionEvent]) throws -> Self? {
        let decoded = try all(in: events)
        let ordered = decoded.sorted {
            if $0.1.updatedAt != $1.1.updatedAt { return $0.1.updatedAt < $1.1.updatedAt }
            return $0.1.revision < $1.1.revision
        }
        for pair in zip(ordered, ordered.dropFirst()) {
            guard pair.0.1.updatedAt != pair.1.1.updatedAt
                    || pair.0.1.revision != pair.1.1.revision else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        return ordered.last?.1
    }

    public static func all(in events: [M3ActionEvent]) throws -> [(M3ActionEvent, Self)] {
        let tagged = events.filter { $0.kind.hasPrefix("m3.pending.") }
        var decoded: [(M3ActionEvent, Self)] = []
        for event in tagged {
            guard event.kind == eventKind, let payload = event.payload else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let value: Self
            do { value = try JSONDecoder().decode(Self.self, from: payload) }
            catch { throw M3DataRepositoryError.invalidTypedPayload }
            try value.validate()
            decoded.append((event, value))
        }
        return decoded
    }
}

public enum M3AskFirstPromptState: String, Codable, Equatable, Sendable {
    case visible
    case hiddenUntilFinalRetry
    case hiddenAfterFinalRetry
}

/// Optional A08-only details layered onto the unchanged A16 v1 Pending wire
/// type. Old payloads decode with `nil` and remain limited to A16 semantics.
public struct M3AskFirstPendingDetails: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public let version: Int
    public let topology: M3AskFirstTopology
    public let targetKind: M3PlanKind
    public let planRevision: Int
    public let occurrenceStartsAt: Date
    public let occurrenceEndsAt: Date
    public let initialBoundary: Date
    public let retryDelay: M3AskFirstRetryDelay
    public let finalRetryAt: Date?
    public let promptState: M3AskFirstPromptState
    /// Present only while a Focus execution is deliberately extended across
    /// an unresolved Rest occurrence. Adjacent Rest offers retain this ID.
    public let continuingFocusExecutionID: UUID?

    public init(version: Int = currentVersion, topology: M3AskFirstTopology,
                targetKind: M3PlanKind, planRevision: Int,
                occurrenceStartsAt: Date, occurrenceEndsAt: Date,
                initialBoundary: Date, retryDelay: M3AskFirstRetryDelay,
                finalRetryAt: Date? = nil, promptState: M3AskFirstPromptState = .visible,
                continuingFocusExecutionID: UUID? = nil) {
        self.version = version
        self.topology = topology
        self.targetKind = targetKind
        self.planRevision = planRevision
        self.occurrenceStartsAt = occurrenceStartsAt
        self.occurrenceEndsAt = occurrenceEndsAt
        self.initialBoundary = initialBoundary
        self.retryDelay = retryDelay
        self.finalRetryAt = finalRetryAt
        self.promptState = promptState
        self.continuingFocusExecutionID = continuingFocusExecutionID
    }

    public func validate() throws {
        guard version == Self.currentVersion, planRevision >= 0,
              occurrenceStartsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrenceEndsAt.timeIntervalSinceReferenceDate.isFinite,
              initialBoundary.timeIntervalSinceReferenceDate.isFinite,
              occurrenceStartsAt <= initialBoundary,
              initialBoundary < occurrenceEndsAt,
              (continuingFocusExecutionID == nil || targetKind == .rest),
              (finalRetryAt == nil || retryDelay != .off),
              promptState != .hiddenAfterFinalRetry || finalRetryAt != nil else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        if let finalRetryAt {
            guard finalRetryAt.timeIntervalSinceReferenceDate.isFinite,
                  finalRetryAt >= initialBoundary.addingTimeInterval(retryDelay.seconds),
                  finalRetryAt < occurrenceEndsAt else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
    }
}

public enum M3AskFirstOutcomeKind: String, Codable, Equatable, Sendable {
    case started
    case skipped
    case expiredNoResponse
    case missedNoResponse
}

public struct M3AskFirstOutcomeEvent: Codable, Equatable, Sendable {
    public static let eventKind = "m3.askfirst.outcome.v1"
    public static let currentVersion = 1
    public let version: Int
    public let generationID: UUID
    public let occurrenceID: UUID
    public let kind: M3AskFirstOutcomeKind
    public let initialBoundary: Date
    public let resolvedAt: Date
    public let continuingFocusExecutionID: UUID?

    public init(version: Int = currentVersion, generationID: UUID,
                occurrenceID: UUID, kind: M3AskFirstOutcomeKind,
                initialBoundary: Date, resolvedAt: Date,
                continuingFocusExecutionID: UUID?) {
        self.version = version
        self.generationID = generationID
        self.occurrenceID = occurrenceID
        self.kind = kind
        self.initialBoundary = initialBoundary
        self.resolvedAt = resolvedAt
        self.continuingFocusExecutionID = continuingFocusExecutionID
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              initialBoundary.timeIntervalSinceReferenceDate.isFinite,
              resolvedAt.timeIntervalSinceReferenceDate.isFinite,
              resolvedAt >= initialBoundary,
              (continuingFocusExecutionID == nil || kind == .missedNoResponse
                || kind == .started || kind == .skipped) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }

    public static func all(in events: [M3ActionEvent]) throws -> [(M3ActionEvent, Self)] {
        let legacy = try events.filter { $0.kind.hasPrefix("m3.askfirst.") }.map { event in
            guard event.kind == eventKind, let payload = event.payload else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let value: Self
            do { value = try JSONDecoder().decode(Self.self, from: payload) }
            catch { throw M3DataRepositoryError.invalidTypedPayload }
            try value.validate()
            return (event, value)
        }
        return legacy + (try M3NativeProtectedRest.outcomes(events)).compactMap { event, packet in
            packet.ask.map { (event, $0) }
        }
    }
}

/// One Rest occurrence skipped between an unanswered Rest and its next
/// resolution boundary. The repository checks every field against the stored
/// plan before writing the event batch.
public struct M3AskFirstMissedRestOccurrence: Codable, Equatable, Sendable {
    public let generationID: UUID
    public let occurrenceID: UUID
    public let planRevision: Int
    public let startsAt: Date
    public let endsAt: Date

    public init(generationID: UUID, occurrenceID: UUID, planRevision: Int,
                startsAt: Date, endsAt: Date) {
        self.generationID = generationID
        self.occurrenceID = occurrenceID
        self.planRevision = planRevision
        self.startsAt = startsAt
        self.endsAt = endsAt
    }

    public func validate() throws {
        guard planRevision >= 0,
              startsAt.timeIntervalSinceReferenceDate.isFinite,
              endsAt.timeIntervalSinceReferenceDate.isFinite,
              endsAt > startsAt else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }
}

public enum M3AskFirstTransitionEffect: String, Codable, Equatable, Sendable {
    case offer
    case start
    case skip
    case hide
    case finalRetry
    case expireIdle
    case replaceAdjacentRest
    case closeAtNextFocus
    case closeAtTrackingEnd

    var outcomeKind: M3AskFirstOutcomeKind? {
        switch self {
        case .offer, .hide, .finalRetry: nil
        case .start: .started
        case .skip: .skipped
        case .expireIdle: .expiredNoResponse
        case .replaceAdjacentRest, .closeAtNextFocus, .closeAtTrackingEnd:
            .missedNoResponse
        }
    }
}

/// A08 uses one immutable command for Pending, outcome, Actual and runtime
/// revision changes. The repository derives allowed effects from `effect`;
/// callers cannot smuggle arbitrary Actual mutations through this envelope.
public struct M3AskFirstTransitionCommand: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let reading: ClockReading
    public let configurationToken: String
    public let expectedSessionRevision: Int
    public let expectedExecutionID: UUID?
    public let expectedPending: M3PendingPayload?
    public let replacementPending: M3PendingPayload
    public let effect: M3AskFirstTransitionEffect
    /// Required only for Start and next-Focus closure. Offer may supply an
    /// Idle opening when the current state must move into Idle + Pending.
    public let openingActual: M3ActualInterval?
    /// Exact contiguous same-workday Rest occurrences skipped after the
    /// expected Pending. Nil preserves the original single-outcome command.
    public let observedMissedRestOccurrences: [M3AskFirstMissedRestOccurrence]?
    /// Real clock observation when a tracking-end command clamps its effective
    /// reading to the saved Workday end. Nil preserves older command bytes.
    public let observedAt: Date?

    public init(operationID: UUID, reading: ClockReading,
                configurationToken: String, expectedSessionRevision: Int,
                expectedExecutionID: UUID?, expectedPending: M3PendingPayload?,
                replacementPending: M3PendingPayload,
                effect: M3AskFirstTransitionEffect,
                openingActual: M3ActualInterval?,
                observedMissedRestOccurrences: [M3AskFirstMissedRestOccurrence]? = nil,
                observedAt: Date? = nil) {
        self.operationID = operationID
        self.reading = reading
        self.configurationToken = configurationToken
        self.expectedSessionRevision = expectedSessionRevision
        self.expectedExecutionID = expectedExecutionID
        self.expectedPending = expectedPending
        self.replacementPending = replacementPending
        self.effect = effect
        self.openingActual = openingActual
        self.observedMissedRestOccurrences = observedMissedRestOccurrences
        self.observedAt = observedAt
    }

    public var outcomeEventID: UUID? {
        effect.outcomeKind == nil ? nil : Self.namespacedID(
            operationID: operationID, namespace: .outcome
        )
    }

    public var additionalOutcomeEventIDs: [UUID]? {
        guard let observedMissedRestOccurrences, !observedMissedRestOccurrences.isEmpty else {
            return nil
        }
        return observedMissedRestOccurrences.indices.map {
            Self.namespacedID(operationID: operationID, namespace: .additionalOutcome, ordinal: $0 + 1)
        }
    }

    public func missedRestGenerationID(at index: Int) -> UUID {
        Self.missedRestGenerationID(operationID: operationID, index: index)
    }

    static func missedRestGenerationID(operationID: UUID, index: Int) -> UUID {
        namespacedID(operationID: operationID, namespace: .missedRestGeneration, ordinal: index + 1)
    }

    public var pendingEventID: UUID {
        Self.namespacedID(operationID: operationID, namespace: .pending)
    }

    public func validateShape() throws {
        let at = reading.wallTime
        let priorRevision = expectedPending?.revision ?? -1
        guard expectedSessionRevision >= 0, expectedSessionRevision < Int.max,
              !configurationToken.isEmpty,
              at.timeIntervalSinceReferenceDate.isFinite,
              reading.continuousTime.seconds.isFinite,
              priorRevision < Int.max,
              replacementPending.updatedAt == at,
              replacementPending.revision == priorRevision + 1 else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        try expectedPending?.validate()
        try replacementPending.validate()

        if let observedAt {
            guard observedAt.timeIntervalSinceReferenceDate.isFinite,
                  observedAt >= at, effect == .closeAtTrackingEnd else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        if let observedMissedRestOccurrences {
            guard !observedMissedRestOccurrences.isEmpty,
                  effect == .closeAtNextFocus || effect == .closeAtTrackingEnd,
                  Set(observedMissedRestOccurrences.map(\.occurrenceID)).count == observedMissedRestOccurrences.count,
                  Set(observedMissedRestOccurrences.map(\.generationID)).count == observedMissedRestOccurrences.count,
                  observedMissedRestOccurrences.allSatisfy({
                      $0.occurrenceID != expectedPending?.occurrenceID
                          && $0.generationID != expectedPending?.generationID
                  }) else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            try observedMissedRestOccurrences.forEach { try $0.validate() }
        }
        let generatedEventIDs = [pendingEventID]
            + (outcomeEventID.map { [$0] } ?? [])
            + (additionalOutcomeEventIDs ?? [])
        guard Set(generatedEventIDs).count == generatedEventIDs.count,
              !generatedEventIDs.contains(operationID) else {
            throw M3DataRepositoryError.invalidActionEvent
        }

        let expected = expectedPending
        let replacement = replacementPending
        switch effect {
        case .offer:
            guard replacement.status == .awaitingDecision,
                  let details = replacement.askFirst,
                  replacement.occurrenceID != expected?.occurrenceID,
                  expected?.status != .awaitingDecision,
                  expected?.status != nil || replacement.revision == 0,
                  details.initialBoundary == at else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .start:
            try validateClosing(replacement, expected: expected, at: at)
            guard outcomeEventID != nil, let openingActual,
                  openingActual.startedAt == at, openingActual.endedAt == nil,
                  openingActual.plannedOccurrenceID == replacement.occurrenceID,
                  openingActual.kind.rawValue == replacement.askFirst?.targetKind.rawValue else {
                throw M3DataRepositoryError.invalidActualInterval
            }
        case .replaceAdjacentRest:
            guard let expected, expected.status == .awaitingDecision,
                  let before = expected.askFirst,
                  let after = replacement.askFirst,
                  replacement.status == .awaitingDecision,
                  before.targetKind == .rest, after.targetKind == .rest,
                  before.topology == after.topology,
                  before.retryDelay == after.retryDelay,
                  before.continuingFocusExecutionID != nil,
                  before.continuingFocusExecutionID == after.continuingFocusExecutionID,
                  before.occurrenceEndsAt <= at,
                  after.occurrenceStartsAt <= at, at < after.occurrenceEndsAt,
                  after.initialBoundary == at,
                  replacement.generationID != expected.generationID,
                  replacement.occurrenceID != expected.occurrenceID,
                  replacement.createdAt == at,
                  openingActual == nil, outcomeEventID != nil else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .skip, .expireIdle, .closeAtNextFocus, .closeAtTrackingEnd:
            try validateClosing(replacement, expected: expected, at: at)
            guard outcomeEventID != nil else { throw M3DataRepositoryError.invalidTypedPayload }
            switch effect {
            case .skip:
                guard openingActual == nil else { throw M3DataRepositoryError.invalidActualInterval }
            case .expireIdle:
                guard let details = expected?.askFirst,
                      details.continuingFocusExecutionID == nil,
                      details.occurrenceEndsAt == at,
                      openingActual == nil else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .closeAtNextFocus:
                guard let details = expected?.askFirst,
                      details.continuingFocusExecutionID != nil,
                      details.occurrenceEndsAt <= at,
                      let openingActual, openingActual.startedAt == at,
                      openingActual.endedAt == nil, openingActual.kind == .focus,
                      openingActual.plannedOccurrenceID != nil else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .closeAtTrackingEnd:
                guard let details = expected?.askFirst,
                      details.continuingFocusExecutionID != nil,
                      details.occurrenceEndsAt <= at,
                      openingActual == nil else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .replaceAdjacentRest, .start, .hide, .finalRetry, .offer:
                break
            }
        case .hide:
            try validateLiveRevision(replacement, expected: expected, at: at)
            guard let before = expected?.askFirst, let after = replacement.askFirst,
                  openingActual == nil, outcomeEventID == nil,
                  before.finalRetryAt == after.finalRetryAt,
                  before.continuingFocusExecutionID == after.continuingFocusExecutionID,
                  before.promptState != after.promptState,
                  (before.promptState == .visible
                    && (after.promptState == .hiddenUntilFinalRetry
                      || after.promptState == .hiddenAfterFinalRetry)) else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .finalRetry:
            try validateLiveRevision(replacement, expected: expected, at: at)
            guard let before = expected?.askFirst, let after = replacement.askFirst,
                  openingActual == nil, outcomeEventID == nil,
                  before.retryDelay != .off, before.finalRetryAt == nil,
                  after.finalRetryAt == at, after.promptState == .visible else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
    }

    private func validateClosing(_ replacement: M3PendingPayload,
                                 expected: M3PendingPayload?, at: Date) throws {
        guard let expected, expected.status == .awaitingDecision,
              expected.askFirst != nil,
              replacement.generationID == expected.generationID,
              replacement.occurrenceID == expected.occurrenceID,
              replacement.status == .closed,
              replacement.askFirst == expected.askFirst,
              replacement.createdAt == expected.createdAt,
              replacement.updatedAt == at else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }

    private func validateLiveRevision(_ replacement: M3PendingPayload,
                                      expected: M3PendingPayload?, at: Date) throws {
        guard let expected, expected.status == .awaitingDecision,
              let expectedDetails = expected.askFirst,
              replacement.status == .awaitingDecision,
              replacement.generationID == expected.generationID,
              replacement.occurrenceID == expected.occurrenceID,
              replacement.askFirst?.topology == expectedDetails.topology,
              replacement.askFirst?.targetKind == expectedDetails.targetKind,
              replacement.askFirst?.planRevision == expectedDetails.planRevision,
              replacement.askFirst?.occurrenceStartsAt == expectedDetails.occurrenceStartsAt,
              replacement.askFirst?.occurrenceEndsAt == expectedDetails.occurrenceEndsAt,
              replacement.askFirst?.initialBoundary == expectedDetails.initialBoundary,
              replacement.askFirst?.retryDelay == expectedDetails.retryDelay,
              replacement.askFirst?.continuingFocusExecutionID == expectedDetails.continuingFocusExecutionID,
              replacement.createdAt == expected.createdAt,
              replacement.updatedAt == at else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }

    private enum IDNamespace: UInt64 {
        case pending = 4
        case outcome = 5
        case additionalOutcome = 6
        case missedRestGeneration = 7
    }

    private static func namespacedID(
        operationID: UUID,
        namespace: IDNamespace,
        ordinal: Int = 0
    ) -> UUID {
        var bytes = operationID.uuid
        let allBytes = withUnsafeBytes(of: &bytes) { Array($0) }
        let prefix: [UInt8]
        if namespace == .additionalOutcome || namespace == .missedRestGeneration {
            prefix = zip(allBytes.prefix(8), allBytes.suffix(8)).map { $0 ^ $1 }
        } else {
            prefix = Array(allBytes.prefix(8))
        }
        let tailValue = ((UInt64(2) << 62) | (namespace.rawValue << 56) | UInt64(ordinal)).bigEndian
        let tail = withUnsafeBytes(of: tailValue) { Array($0) }
        return UUID(uuid: (
            prefix[0], prefix[1], prefix[2], prefix[3], prefix[4], prefix[5], prefix[6], prefix[7],
            tail[0], tail[1], tail[2], tail[3], tail[4], tail[5], tail[6], tail[7]
        ))
    }
}

public struct M3AskFirstTransitionReceipt: Codable, Equatable, Sendable {
    public let endedExecutionID: UUID?
    public let activeExecutionID: UUID?
    public let pendingGenerationID: UUID
    public let pendingRevision: Int
    public let outcomeEventID: UUID?
    public let additionalOutcomeEventIDs: [UUID]?
    public let sessionRevision: Int

    public init(endedExecutionID: UUID?, activeExecutionID: UUID?,
                pendingGenerationID: UUID, pendingRevision: Int,
                outcomeEventID: UUID?, additionalOutcomeEventIDs: [UUID]? = nil,
                sessionRevision: Int) {
        self.endedExecutionID = endedExecutionID
        self.activeExecutionID = activeExecutionID
        self.pendingGenerationID = pendingGenerationID
        self.pendingRevision = pendingRevision
        self.outcomeEventID = outcomeEventID
        self.additionalOutcomeEventIDs = additionalOutcomeEventIDs
        self.sessionRevision = sessionRevision
    }
}

public struct M3PendingTransition: Codable, Equatable, Sendable {
    public let expected: M3PendingPayload?
    public let replacement: M3PendingPayload?
    /// Stable across retries of the enclosing lifecycle command.
    public let eventID: UUID?

    public init(expected: M3PendingPayload?, replacement: M3PendingPayload?, eventID: UUID?) {
        self.expected = expected
        self.replacement = replacement
        self.eventID = eventID
    }
}

public enum M3LifecycleActualMutation: Codable, Equatable, Sendable {
    case preserve
    /// Ends the current Actual at the boundary and optionally opens one new
    /// interval at that exact instant. `nil` leaves no open Actual.
    case replace(opening: M3ActualInterval?)
}

public enum M3LifecycleIntervalMutation: Codable, Equatable, Sendable {
    case preserve
    /// Inserts or updates the one open Away lifecycle row; a closed value
    /// ends that row at the boundary.
    case upsert(M3LifecycleInterval)
}

public enum M3LifecycleBoundaryKind: Codable, Equatable, Sendable {
    case reasonAdded(M3AwayReason)
    case reasonRemoved(M3AwayReason)
    case reasonsChanged(added: [M3AwayReason], removed: [M3AwayReason])
    case timeContextChanged
    case workdayStarted
    case workdayEnded
}

/// One immutable atomic Away/checkpoint command. The repository validates the
/// expected Actual, lifecycle, Pending and runtime revision inside one write.
public struct M3LifecycleBoundaryCommand: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let eventID: UUID
    public let eventStreamID: UUID
    public let eventOrder: UInt64
    public let sourceEventID: UUID
    public let sourceEventStreamID: UUID
    public let sourceEventOrder: UInt64
    public let reading: ClockReading
    /// Exact persisted configuration bytes used by the plan selector.
    public let configurationToken: String
    public let kind: M3LifecycleBoundaryKind
    public let activeReasons: [M3AwayReason]
    public let expectedSessionRevision: Int
    public let expectedExecutionID: UUID?
    public let expectedLifecycleIntervalID: UUID?
    public let actualMutation: M3LifecycleActualMutation
    public let lifecycleMutation: M3LifecycleIntervalMutation
    public let pendingTransition: M3PendingTransition
    /// Optional so pre-A15 lifecycle commands retain their existing wire shape.
    public let protectedRestTransition: M3ProtectedRestStateTransition?

    public init(operationID: UUID, eventID: UUID, eventStreamID: UUID,
                eventOrder: UInt64, sourceEventID: UUID, sourceEventStreamID: UUID,
                sourceEventOrder: UInt64, reading: ClockReading, configurationToken: String,
                kind: M3LifecycleBoundaryKind,
                activeReasons: [M3AwayReason], expectedSessionRevision: Int,
                expectedExecutionID: UUID?, expectedLifecycleIntervalID: UUID?,
                actualMutation: M3LifecycleActualMutation,
                lifecycleMutation: M3LifecycleIntervalMutation,
                pendingTransition: M3PendingTransition,
                protectedRestTransition: M3ProtectedRestStateTransition? = nil) {
        self.operationID = operationID
        self.eventID = eventID
        self.eventStreamID = eventStreamID
        self.eventOrder = eventOrder
        self.sourceEventID = sourceEventID
        self.sourceEventStreamID = sourceEventStreamID
        self.sourceEventOrder = sourceEventOrder
        self.reading = reading
        self.configurationToken = configurationToken
        self.kind = kind
        self.activeReasons = activeReasons.sorted { $0.rawValue < $1.rawValue }
        self.expectedSessionRevision = expectedSessionRevision
        self.expectedExecutionID = expectedExecutionID
        self.expectedLifecycleIntervalID = expectedLifecycleIntervalID
        self.actualMutation = actualMutation
        self.lifecycleMutation = lifecycleMutation
        self.pendingTransition = pendingTransition
        self.protectedRestTransition = protectedRestTransition
    }

    public func validateShape() throws {
        let at = reading.wallTime
        guard eventOrder > 0, sourceEventOrder > 0, expectedSessionRevision >= 0,
              !configurationToken.isEmpty,
              at.timeIntervalSinceReferenceDate.isFinite,
              reading.continuousTime.seconds.isFinite,
              Set(activeReasons).count == activeReasons.count,
              pendingTransition.expected?.version == nil
                || pendingTransition.expected?.version == M3PendingPayload.currentVersion,
              pendingTransition.replacement?.version == nil
                || pendingTransition.replacement?.version == M3PendingPayload.currentVersion,
              (pendingTransition.expected == pendingTransition.replacement)
                == (pendingTransition.eventID == nil) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        try pendingTransition.expected?.validate()
        try pendingTransition.replacement?.validate()
        if let protectedRestTransition {
            try protectedRestTransition.validateInterruption(at: at)
            guard !activeReasons.isEmpty,
                  protectedRestTransition.eventID != eventID,
                  protectedRestTransition.eventID != operationID,
                  protectedRestTransition.eventID != pendingTransition.eventID else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
        if case let .replace(opening?) = actualMutation {
            guard let workday = opening.workdaySnapshot else {
                throw M3DataRepositoryError.invalidActualInterval
            }
            guard opening.startedAt == at, opening.endedAt == nil,
                  opening.kind != .unavailable, opening.kind != .unknown,
                  workday.startsAt <= at, workday.endsAt > at else {
                throw M3DataRepositoryError.invalidActualInterval
            }
        }
        if case let .upsert(interval) = lifecycleMutation {
            guard interval.kind == .away,
                  interval.startedAt.timeIntervalSinceReferenceDate.isFinite,
                  interval.endedAt == nil || interval.endedAt! > interval.startedAt,
                  let payload = interval.evidencePayload,
                  let evidence = try? JSONDecoder().decode(M3AwayLifecycleEvidence.self, from: payload),
                  evidence.version == M3AwayLifecycleEvidence.currentVersion,
                  evidence.activeReasons == activeReasons,
                  evidence.lastEvent.eventID == sourceEventID,
                  evidence.lastEvent.streamID == sourceEventStreamID,
                  evidence.lastEvent.order == sourceEventOrder,
                  evidence.lastEvent.at == at else {
                throw M3DataRepositoryError.invalidLifecycleInterval
            }
        }
    }
}

public struct M3LifecycleBoundaryReceipt: Codable, Equatable, Sendable {
    public let endedExecutionID: UUID?
    public let activeExecutionID: UUID?
    public let lifecycleIntervalID: UUID?
    public let sessionRevision: Int
    public let protectedStateEventID: UUID?
    public let protectedGenerationID: UUID?
    public let protectedRevision: Int?

    public init(endedExecutionID: UUID?, activeExecutionID: UUID?,
                lifecycleIntervalID: UUID?, sessionRevision: Int,
                protectedStateEventID: UUID? = nil,
                protectedGenerationID: UUID? = nil,
                protectedRevision: Int? = nil) {
        self.endedExecutionID = endedExecutionID
        self.activeExecutionID = activeExecutionID
        self.lifecycleIntervalID = lifecycleIntervalID
        self.sessionRevision = sessionRevision
        self.protectedStateEventID = protectedStateEventID
        self.protectedGenerationID = protectedGenerationID
        self.protectedRevision = protectedRevision
    }
}

public struct M3LifecycleBoundaryCheckpoint: Codable, Equatable, Sendable {
    public static let eventKind = "m3.lifecycle.boundary.v1"
    public let version: Int
    public let eventStreamID: UUID
    public let eventOrder: UInt64
    public let sourceEventID: UUID
    public let sourceEventStreamID: UUID
    public let sourceEventOrder: UInt64
    public let reading: ClockReading
    public let kind: M3LifecycleBoundaryKind
    public let activeReasons: [M3AwayReason]
    public let lifecycleIntervalID: UUID?
    public let pending: M3PendingPayload?

    public init(version: Int = 1, command: M3LifecycleBoundaryCommand,
                lifecycleIntervalID: UUID?, pending: M3PendingPayload?) {
        self.version = version
        eventStreamID = command.eventStreamID
        eventOrder = command.eventOrder
        sourceEventID = command.sourceEventID
        sourceEventStreamID = command.sourceEventStreamID
        sourceEventOrder = command.sourceEventOrder
        reading = command.reading
        kind = command.kind
        activeReasons = command.activeReasons
        self.lifecycleIntervalID = lifecycleIntervalID
        self.pending = pending
    }

    public static func latest(in events: [M3ActionEvent]) throws -> (M3ActionEvent, Self)? {
        return try decoded(in: events).sorted {
            if $0.0.occurredAt != $1.0.occurredAt { return $0.0.occurredAt < $1.0.occurredAt }
            if $0.1.eventOrder != $1.1.eventOrder { return $0.1.eventOrder < $1.1.eventOrder }
            return $0.0.eventID.uuidString < $1.0.eventID.uuidString
        }.last
    }

    public static func sourceOrders(in events: [M3ActionEvent], streamID: UUID) throws -> [UInt64] {
        try decoded(in: events).compactMap { pair in
            pair.1.sourceEventStreamID == streamID ? pair.1.sourceEventOrder : nil
        }
    }

    public static func matchingSourceEvent(
        in events: [M3ActionEvent], eventID: UUID, streamID: UUID, order: UInt64
    ) throws -> (M3ActionEvent, Self)? {
        let matches = try decoded(in: events).filter {
            $0.1.sourceEventID == eventID
                && $0.1.sourceEventStreamID == streamID
                && $0.1.sourceEventOrder == order
        }
        guard matches.count <= 1 else { throw M3DataRepositoryError.invalidActionEvent }
        return matches.first
    }

    private static func decoded(in events: [M3ActionEvent]) throws -> [(M3ActionEvent, Self)] {
        let tagged = events.filter { $0.kind.hasPrefix("m3.lifecycle.boundary.") }
        return try tagged.map { event in
            guard event.kind == eventKind, let payload = event.payload else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let checkpoint: Self
            do { checkpoint = try JSONDecoder().decode(Self.self, from: payload) }
            catch { throw M3DataRepositoryError.invalidTypedPayload }
            guard checkpoint.version == 1, checkpoint.eventOrder > 0,
                  checkpoint.sourceEventOrder > 0,
                  checkpoint.reading.wallTime.timeIntervalSinceReferenceDate.isFinite else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            return (event, checkpoint)
        }
    }
}

public struct M3ActionEvent: Codable, Equatable, Sendable {
    public let eventID: UUID
    public let idempotencyKey: UUID
    public let occurredAt: Date
    public let kind: String
    public let payload: Data?

    public init(
        eventID: UUID,
        idempotencyKey: UUID,
        occurredAt: Date,
        kind: String,
        payload: Data? = nil
    ) {
        self.eventID = eventID
        self.idempotencyKey = idempotencyKey
        self.occurredAt = occurredAt
        self.kind = kind
        self.payload = payload
    }
}

public struct M3DeviceIdentity: Codable, Equatable, Sendable {
    public let deviceID: UUID
    public let createdAt: Date

    public init(deviceID: UUID, createdAt: Date) {
        self.deviceID = deviceID
        self.createdAt = createdAt
    }
}

public struct M3RetentionState: Codable, Equatable, Sendable {
    public let historyClearedBefore: Date
    public let sampledTimeZoneIdentifier: String
    public let configurationRevision: Int
    public let resolutionCode: String

    public init(
        historyClearedBefore: Date,
        sampledTimeZoneIdentifier: String,
        configurationRevision: Int,
        resolutionCode: String
    ) {
        self.historyClearedBefore = historyClearedBefore
        self.sampledTimeZoneIdentifier = sampledTimeZoneIdentifier
        self.configurationRevision = configurationRevision
        self.resolutionCode = resolutionCode
    }
}

public struct M3RuntimeState: Codable, Equatable, Sendable {
    public let deviceID: UUID
    public let configuration: Data
    /// Nil means no durable session has ever been written. This is distinct
    /// from a corrupt or empty payload, both of which are rejected by the
    /// typed adapter before execution can begin.
    public let session: Data?
    public let onboarding: Data?
    public let activeExecutionID: UUID?
    public let sessionRevision: Int

    public init(
        deviceID: UUID,
        configuration: Data,
        session: Data?,
        onboarding: Data?,
        activeExecutionID: UUID?,
        sessionRevision: Int = 0
    ) {
        self.deviceID = deviceID
        self.configuration = configuration
        self.session = session
        self.onboarding = onboarding
        self.activeExecutionID = activeExecutionID
        self.sessionRevision = sessionRevision
    }
}

/// Lossless authored-plan storage. `plannedOccurrences` is the queryable
/// timeline projection; this document remains the round-trippable authority
/// for notes, per-block policy, grace overrides, and deletion lineage.
public struct M3PlanDocument: Codable, Equatable, Sendable {
    public let dateKey: String
    public let payload: Data

    public init(dateKey: String, payload: Data) {
        self.dateKey = dateKey
        self.payload = payload
    }
}

/// Lossless runtime reminder ledger document for one floating-local day.
public struct M3ReminderDocument: Codable, Equatable, Sendable {
    public let dateKey: String
    public let payload: Data

    public init(dateKey: String, payload: Data) {
        self.dateKey = dateKey
        self.payload = payload
    }
}

public struct M3QuarantineRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let sourceName: String
    public let reason: String
    public let payload: Data

    public init(
        id: UUID,
        sourceName: String,
        reason: String,
        payload: Data
    ) {
        self.id = id
        self.sourceName = sourceName
        self.reason = reason
        self.payload = payload
    }
}

public struct M3ActionReceipt: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let requestData: Data
    public let resultData: Data

    public init(operationID: UUID, requestData: Data, resultData: Data) {
        self.operationID = operationID
        self.requestData = requestData
        self.resultData = resultData
    }
}

/// One durable, atomic extension of the currently open Rest execution. The
/// command records the complete extension chain state so a reopened Lab service
/// can recover the effective end without changing Actual identity or storing
/// a speculative compatibility SessionSnapshot.
public struct M3RestExtensionCommand: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let eventKind = "m3.rest-extension.v1"
    public static let format = "m3-rest-extension"
    public static let maximumTotalSeconds = 15 * 60

    static func hasRequestFormatMarker(in data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let payload = object as? [String: Any] else {
            return false
        }
        return payload["format"] as? String == Self.format
    }

    public let format: String
    public let version: Int
    public let operationID: UUID
    public let executionID: UUID
    public let actualStartedAt: Date
    public let plannedOccurrenceID: UUID?
    public let workday: M3WorkdaySnapshot
    public let configurationToken: String
    public let at: Date
    public let addedSeconds: Int
    public let previousOperationID: UUID?
    public let previousTotalSeconds: Int
    public let previousEffectiveEndAt: Date
    public let baseEndAt: Date
    public let totalSeconds: Int
    public let effectiveEndAt: Date

    public init(
        operationID: UUID,
        executionID: UUID,
        actualStartedAt: Date,
        plannedOccurrenceID: UUID?,
        workday: M3WorkdaySnapshot,
        configurationToken: String,
        at: Date,
        addedSeconds: Int,
        previousOperationID: UUID?,
        previousTotalSeconds: Int,
        previousEffectiveEndAt: Date,
        baseEndAt: Date,
        totalSeconds: Int,
        effectiveEndAt: Date,
        version: Int = Self.currentVersion
    ) {
        format = Self.format
        self.version = version
        self.operationID = operationID
        self.executionID = executionID
        self.actualStartedAt = actualStartedAt
        self.plannedOccurrenceID = plannedOccurrenceID
        self.workday = workday
        self.configurationToken = configurationToken
        self.at = at
        self.addedSeconds = addedSeconds
        self.previousOperationID = previousOperationID
        self.previousTotalSeconds = previousTotalSeconds
        self.previousEffectiveEndAt = previousEffectiveEndAt
        self.baseEndAt = baseEndAt
        self.totalSeconds = totalSeconds
        self.effectiveEndAt = effectiveEndAt
    }

    public func validateShape() throws {
        let dates = [
            actualStartedAt, at, previousEffectiveEndAt, baseEndAt,
            effectiveEndAt, workday.startsAt, workday.endsAt,
        ]
        guard format == Self.format,
              version == Self.currentVersion,
              !configurationToken.isEmpty,
              dates.allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }),
              !workday.localDayKey.isEmpty,
              TimeZone(identifier: workday.timeZoneIdentifier) != nil,
              workday.ruleRevision >= 0,
              workday.startsAt < workday.endsAt,
              actualStartedAt >= workday.startsAt,
              actualStartedAt < baseEndAt,
              baseEndAt <= workday.endsAt,
              at >= actualStartedAt,
              at < previousEffectiveEndAt,
              previousTotalSeconds >= 0,
              previousTotalSeconds <= Self.maximumTotalSeconds,
              addedSeconds == 60 || addedSeconds == 5 * 60,
              totalSeconds == previousTotalSeconds + addedSeconds,
              totalSeconds <= Self.maximumTotalSeconds,
              previousEffectiveEndAt == baseEndAt.addingTimeInterval(
                TimeInterval(previousTotalSeconds)
              ),
              effectiveEndAt == baseEndAt.addingTimeInterval(
                TimeInterval(totalSeconds)
              ),
              effectiveEndAt <= workday.endsAt,
              (previousOperationID == nil) == (previousTotalSeconds == 0),
              (previousOperationID == nil) == (
                previousEffectiveEndAt == baseEndAt
              ) else {
            throw M3DataRepositoryError.invalidRestExtension
        }
    }

    public var receipt: M3RestExtensionReceipt {
        M3RestExtensionReceipt(
            operationID: operationID,
            executionID: executionID,
            previousOperationID: previousOperationID,
            addedSeconds: addedSeconds,
            totalSeconds: totalSeconds,
            baseEndAt: baseEndAt,
            effectiveEndAt: effectiveEndAt
        )
    }
}

public struct M3RestExtensionReceipt: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let executionID: UUID
    public let previousOperationID: UUID?
    public let addedSeconds: Int
    public let totalSeconds: Int
    public let baseEndAt: Date
    public let effectiveEndAt: Date

    public init(
        operationID: UUID,
        executionID: UUID,
        previousOperationID: UUID?,
        addedSeconds: Int,
        totalSeconds: Int,
        baseEndAt: Date,
        effectiveEndAt: Date
    ) {
        self.operationID = operationID
        self.executionID = executionID
        self.previousOperationID = previousOperationID
        self.addedSeconds = addedSeconds
        self.totalSeconds = totalSeconds
        self.baseEndAt = baseEndAt
        self.effectiveEndAt = effectiveEndAt
    }
}

struct M3RestExtensionProgress: Equatable, Sendable {
    let command: M3RestExtensionCommand

    var executionID: UUID { command.executionID }
    var totalSeconds: Int { command.totalSeconds }
    var baseEndAt: Date { command.baseEndAt }
    var effectiveEndAt: Date { command.effectiveEndAt }
    var lastOperationID: UUID { command.operationID }
}

enum M3RestExtensionLedger {
    static func commands(in events: [M3ActionEvent]) throws -> [M3RestExtensionCommand] {
        try events.filter { $0.kind == M3RestExtensionCommand.eventKind }.map { event in
            guard let payload = event.payload,
                  let command = try? JSONDecoder().decode(
                    M3RestExtensionCommand.self,
                    from: payload
                  ) else {
                throw M3DataRepositoryError.invalidRestExtension
            }
            try command.validateShape()
            guard event.eventID == command.operationID,
                  event.idempotencyKey == command.operationID,
                  event.occurredAt == command.at else {
                throw M3DataRepositoryError.invalidRestExtension
            }
            return command
        }
    }

    static func progress(
        for executionID: UUID,
        in events: [M3ActionEvent]
    ) throws -> M3RestExtensionProgress? {
        let commands = try commands(in: events).filter {
            $0.executionID == executionID
        }
        guard !commands.isEmpty else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: commands.map { ($0.operationID, $0) })
        guard byID.count == commands.count else {
            throw M3DataRepositoryError.invalidRestExtension
        }
        let roots = commands.filter { $0.previousOperationID == nil }
        guard roots.count == 1 else { throw M3DataRepositoryError.invalidRestExtension }

        var visited: Set<UUID> = []
        var previous: M3RestExtensionCommand?
        var current: M3RestExtensionCommand? = roots[0]
        while let command = current {
            guard visited.insert(command.operationID).inserted,
                  command.executionID == executionID else {
                throw M3DataRepositoryError.invalidRestExtension
            }
            if let previous {
                guard command.previousOperationID == previous.operationID,
                      command.previousTotalSeconds == previous.totalSeconds,
                      command.previousEffectiveEndAt == previous.effectiveEndAt,
                      command.actualStartedAt == previous.actualStartedAt,
                      command.plannedOccurrenceID == previous.plannedOccurrenceID,
                      command.workday == previous.workday,
                      command.configurationToken == previous.configurationToken,
                      command.baseEndAt == previous.baseEndAt,
                      command.at >= previous.at else {
                    throw M3DataRepositoryError.invalidRestExtension
                }
            }
            let children = commands.filter { $0.previousOperationID == command.operationID }
            guard children.count <= 1 else {
                throw M3DataRepositoryError.staleRestExtension
            }
            previous = command
            current = children.first
        }
        guard visited.count == commands.count,
              let latest = previous else {
            throw M3DataRepositoryError.invalidRestExtension
        }
        return M3RestExtensionProgress(command: latest)
    }
}

public struct M3PlanProposalDocument: Codable, Equatable, Sendable {
    public let proposalID: UUID
    public let payload: Data

    public init(proposalID: UUID, payload: Data) {
        self.proposalID = proposalID
        self.payload = payload
    }
}

public struct M3DataSnapshot: Codable, Equatable, Sendable {
    public let plannedOccurrences: [M3PlannedOccurrence]
    public let actualIntervals: [M3ActualInterval]
    public let runtime: M3RuntimeState?
    public let quarantine: [M3QuarantineRecord]
    public let planDocuments: [M3PlanDocument]
    public let reminderDocuments: [M3ReminderDocument]
    public let actionReceipts: [M3ActionReceipt]
    public let lifecycleIntervals: [M3LifecycleInterval]
    public let actionEvents: [M3ActionEvent]
    public let deviceIdentities: [M3DeviceIdentity]
    public let retentionState: M3RetentionState?
    public let planProposals: [M3PlanProposalDocument]

    public init(
        plannedOccurrences: [M3PlannedOccurrence],
        actualIntervals: [M3ActualInterval],
        runtime: M3RuntimeState?,
        quarantine: [M3QuarantineRecord],
        planDocuments: [M3PlanDocument] = [],
        reminderDocuments: [M3ReminderDocument] = [],
        actionReceipts: [M3ActionReceipt] = [],
        lifecycleIntervals: [M3LifecycleInterval] = [],
        actionEvents: [M3ActionEvent] = [],
        deviceIdentities: [M3DeviceIdentity] = [],
        retentionState: M3RetentionState? = nil,
        planProposals: [M3PlanProposalDocument] = []
    ) {
        self.plannedOccurrences = plannedOccurrences
        self.actualIntervals = actualIntervals
        self.runtime = runtime
        self.quarantine = quarantine
        self.planDocuments = planDocuments
        self.reminderDocuments = reminderDocuments
        self.actionReceipts = actionReceipts
        self.lifecycleIntervals = lifecycleIntervals
        self.actionEvents = actionEvents
        self.deviceIdentities = deviceIdentities
        self.retentionState = retentionState
        self.planProposals = planProposals
    }
}

public struct M3StoreMetadata: Equatable, Sendable {
    public let schemaVersion: Int
    public let legacyMigrationCompletedAt: Date?
    public let legacyBackupPath: String?
    public let migrationSessionID: UUID?

    public init(
        schemaVersion: Int,
        legacyMigrationCompletedAt: Date?,
        legacyBackupPath: String?,
        migrationSessionID: UUID?
    ) {
        self.schemaVersion = schemaVersion
        self.legacyMigrationCompletedAt = legacyMigrationCompletedAt
        self.legacyBackupPath = legacyBackupPath
        self.migrationSessionID = migrationSessionID
    }
}

public struct M3ActualStart: Codable, Equatable, Sendable {
    public let executionID: UUID
    public let kind: M3ActualKind
    public let plannedOccurrenceID: UUID?

    public init(
        executionID: UUID,
        kind: M3ActualKind,
        plannedOccurrenceID: UUID?
    ) {
        self.executionID = executionID
        self.kind = kind
        self.plannedOccurrenceID = plannedOccurrenceID
    }
}

public struct M3ActualTransition: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let at: Date
    public let start: M3ActualStart?
    public let runtimeContext: M3RuntimeTransitionContext?

    private enum CodingKeys: String, CodingKey {
        case operationID
        case at
        case start
        case runtimeContext
    }

    public init(
        operationID: UUID,
        at: Date,
        start: M3ActualStart?,
        runtimeContext: M3RuntimeTransitionContext? = nil
    ) {
        self.operationID = operationID
        self.at = at
        self.start = start
        self.runtimeContext = runtimeContext
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        operationID = try values.decode(UUID.self, forKey: .operationID)
        at = try values.decode(Date.self, forKey: .at)
        start = try values.decodeIfPresent(M3ActualStart.self, forKey: .start)
        runtimeContext = try values.decodeIfPresent(
            M3RuntimeTransitionContext.self,
            forKey: .runtimeContext
        )
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(operationID, forKey: .operationID)
        try values.encode(at, forKey: .at)
        try values.encodeIfPresent(start, forKey: .start)
        if let runtimeContext {
            try values.encode(runtimeContext, forKey: .runtimeContext)
        }
    }
}

public struct M3ActualTransitionResult: Codable, Equatable, Sendable {
    public let endedExecutionID: UUID?
    public let activeExecutionID: UUID?

    public init(endedExecutionID: UUID?, activeExecutionID: UUID?) {
        self.endedExecutionID = endedExecutionID
        self.activeExecutionID = activeExecutionID
    }
}

/// The stable, optional authority carried by a native runtime transition.
/// Legacy repository callers leave this nil; nil is omitted from the wire
/// payload so their existing receipt bytes remain replayable.
public enum M3RuntimeRequestKind: String, Codable, Equatable, Sendable {
    case manualSwitch
    case endTemporary
    case syncTrackedState
    case recordLifecycle
    case recoverTrackedState
    case leaveTracking
}

public enum M3RuntimeExpectedPredecessor: Equatable, Sendable, Codable {
    case noOpenActual
    case execution(UUID)

    private enum CodingKeys: String, CodingKey {
        case kind
        case executionID
    }

    private enum Kind: String, Codable {
        case noOpenActual
        case execution
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .kind) {
        case .noOpenActual:
            self = .noOpenActual
        case .execution:
            self = .execution(try values.decode(UUID.self, forKey: .executionID))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .noOpenActual:
            try values.encode(Kind.noOpenActual, forKey: .kind)
        case let .execution(executionID):
            try values.encode(Kind.execution, forKey: .kind)
            try values.encode(executionID, forKey: .executionID)
        }
    }
}

public struct M3RuntimeTransitionContext: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let earlyManualBindingWindowSeconds: TimeInterval = 5

    public let version: Int
    public let requestKind: M3RuntimeRequestKind
    public let targetKind: M3ActualKind?
    public let plannedOccurrenceID: UUID?
    public let expectedPredecessor: M3RuntimeExpectedPredecessor
    public let deviceID: UUID
    /// A base64 token of the exact persisted runtime configuration bytes.
    public let configurationToken: String
    public let dateKey: String
    public let coverageStartAt: Date
    public let coverageEndAt: Date
    public let coverageRuleID: UUID
    public let coverageRuleRevision: Int
    public let coverageLocalDayKey: String
    public let coverageTimeZoneIdentifier: String
    public let coverageUTCOffsetAtStart: Int
    /// A complete immutable fingerprint of the selected occurrence, when one
    /// is bound. Manual nil associations intentionally leave this nil.
    public let boundOccurrence: M3PlannedOccurrence?

    public init(
        version: Int = M3RuntimeTransitionContext.currentVersion,
        requestKind: M3RuntimeRequestKind,
        targetKind: M3ActualKind?,
        plannedOccurrenceID: UUID?,
        expectedPredecessor: M3RuntimeExpectedPredecessor,
        deviceID: UUID,
        configurationToken: String,
        dateKey: String,
        coverageStartAt: Date,
        coverageEndAt: Date,
        coverageRuleID: UUID,
        coverageRuleRevision: Int,
        coverageLocalDayKey: String,
        coverageTimeZoneIdentifier: String,
        coverageUTCOffsetAtStart: Int,
        boundOccurrence: M3PlannedOccurrence?
    ) {
        self.version = version
        self.requestKind = requestKind
        self.targetKind = targetKind
        self.plannedOccurrenceID = plannedOccurrenceID
        self.expectedPredecessor = expectedPredecessor
        self.deviceID = deviceID
        self.configurationToken = configurationToken
        self.dateKey = dateKey
        self.coverageStartAt = coverageStartAt
        self.coverageEndAt = coverageEndAt
        self.coverageRuleID = coverageRuleID
        self.coverageRuleRevision = coverageRuleRevision
        self.coverageLocalDayKey = coverageLocalDayKey
        self.coverageTimeZoneIdentifier = coverageTimeZoneIdentifier
        self.coverageUTCOffsetAtStart = coverageUTCOffsetAtStart
        self.boundOccurrence = boundOccurrence
    }

    static func occurrenceIsEligible(
        _ occurrence: M3PlannedOccurrence,
        at date: Date,
        allowingEarlyManualBinding: Bool
    ) -> Bool {
        guard date.timeIntervalSinceReferenceDate.isFinite,
              occurrence.startsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrence.endsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrence.startsAt < occurrence.endsAt else {
            return false
        }
        if occurrence.startsAt <= date, date < occurrence.endsAt {
            return true
        }
        guard allowingEarlyManualBinding, date < occurrence.startsAt else {
            return false
        }
        return occurrence.startsAt.timeIntervalSince(date)
            <= Self.earlyManualBindingWindowSeconds
    }

    static func isEligibleBoundRestStart(
        _ actual: M3ActualInterval,
        occurrence: M3PlannedOccurrence,
        receipts: [M3ActionReceipt],
        nativeOpenings: [UUID: M3NativeValidatedOpening] = [:]
    ) -> Bool {
        guard actual.kind == .rest,
              actual.plannedOccurrenceID == occurrence.occurrenceID,
              occurrence.kind == .rest,
              actual.workdaySnapshot?.localDayKey == occurrence.dateKey,
              occurrenceIsEligible(
                  occurrence,
                  at: actual.startedAt,
                  allowingEarlyManualBinding: true
              ) else {
            return false
        }
        guard actual.startedAt < occurrence.startsAt else {
            return true
        }

        // Only strict replay's typed opening index admits native early Rest.
        // Never audit recursively or fall back to a legacy child scan.
        if receipts.contains(where: { M3NativeWire.isRoot($0.requestData) }) {
            guard let fact = nativeOpenings[actual.executionID], fact.manual,
                  fact.actual == actual || M3NativeReceiptAuthority.closing(fact.actual, at: actual.endedAt ?? actual.startedAt) == actual,
                  fact.occurrence == occurrence, fact.actual.startedAt < occurrence.startsAt,
                  receipts.contains(where: { $0.operationID == fact.childOperationID }) else { return false }
            return true
        }
        let decoder = JSONDecoder()
        let matchingReceipts = receipts.compactMap {
            receipt -> (M3ActionReceipt, M3ActualTransition)? in
            guard let transition = try? decoder.decode(
                M3ActualTransition.self,
                from: receipt.requestData
            ), transition.start?.executionID == actual.executionID else {
                return nil
            }
            return (receipt, transition)
        }
        guard matchingReceipts.count == 1,
              let (receipt, transition) = matchingReceipts.first,
              receipt.operationID == transition.operationID,
              transition.at == actual.startedAt,
              transition.start?.kind == .rest,
              transition.start?.plannedOccurrenceID == occurrence.occurrenceID,
              actual.provenanceKind == .selectedDayPlan,
              actual.reasonCode == "nativeTransition",
              let runtimeContext = transition.runtimeContext,
              runtimeContext.requestKind == .manualSwitch,
              runtimeContext.targetKind == .rest,
              runtimeContext.plannedOccurrenceID == occurrence.occurrenceID,
              runtimeContext.boundOccurrence == occurrence,
              occurrenceIsEligible(
                  occurrence,
                  at: transition.at,
                  allowingEarlyManualBinding: true
              ),
              (try? runtimeContext.validateShape(for: transition)) != nil,
              let result = try? decoder.decode(
                  M3ActualTransitionResult.self,
                  from: receipt.resultData
              ),
              result.activeExecutionID == actual.executionID else {
            return false
        }
        let expectedEndedExecutionID: UUID?
        switch runtimeContext.expectedPredecessor {
        case .noOpenActual:
            expectedEndedExecutionID = nil
        case let .execution(executionID):
            expectedEndedExecutionID = executionID
        }
        return result.endedExecutionID == expectedEndedExecutionID
            && actual.workdaySnapshot == M3WorkdaySnapshot(
                ruleID: runtimeContext.coverageRuleID,
                ruleRevision: runtimeContext.coverageRuleRevision,
                localDayKey: runtimeContext.coverageLocalDayKey,
                startsAt: runtimeContext.coverageStartAt,
                endsAt: runtimeContext.coverageEndAt,
                timeZoneIdentifier: runtimeContext.coverageTimeZoneIdentifier
            )
    }

    func boundOccurrenceIsEligible(at date: Date) -> Bool {
        guard let boundOccurrence else { return plannedOccurrenceID == nil }
        return Self.occurrenceIsEligible(
            boundOccurrence,
            at: date,
            allowingEarlyManualBinding: requestKind == .manualSwitch
        )
    }

    /// Checks only self-contained payload shape and transition binding. Checks
    /// against the current store are performed inside the repository mutation.
    public func validateShape(for transition: M3ActualTransition) throws {
        guard
            version == Self.currentVersion,
            !configurationToken.isEmpty,
            !dateKey.isEmpty,
            coverageStartAt.timeIntervalSinceReferenceDate.isFinite,
            coverageEndAt.timeIntervalSinceReferenceDate.isFinite,
            coverageStartAt < coverageEndAt,
            coverageRuleRevision >= 0,
            coverageLocalDayKey == dateKey,
            !coverageTimeZoneIdentifier.isEmpty,
            targetKind == transition.start?.kind,
            plannedOccurrenceID == transition.start?.plannedOccurrenceID
        else {
            throw M3DataRepositoryError.invalidRuntimeContext
        }

        switch requestKind {
        case .manualSwitch:
            guard targetKind == .focus || targetKind == .rest,
                  transition.start != nil else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        case .endTemporary:
            guard targetKind == .idle,
                  transition.start?.plannedOccurrenceID == nil,
                  transition.start != nil else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        case .syncTrackedState:
            guard targetKind == .focus || targetKind == .rest || targetKind == .idle,
                  transition.start != nil else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
            if targetKind == .focus || targetKind == .rest {
                guard plannedOccurrenceID != nil else {
                    throw M3DataRepositoryError.invalidRuntimeContext
                }
            }
        case .recordLifecycle:
            guard targetKind == .away || targetKind == .unavailable || targetKind == .unknown,
                  transition.start?.plannedOccurrenceID == nil,
                  transition.start != nil else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        case .recoverTrackedState:
            guard targetKind == .focus || targetKind == .rest || targetKind == .idle,
                  transition.start != nil else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
            if targetKind == .focus || targetKind == .rest {
                guard plannedOccurrenceID != nil else {
                    throw M3DataRepositoryError.invalidRuntimeContext
                }
            }
        case .leaveTracking:
            guard targetKind == nil,
                  plannedOccurrenceID == nil,
                  transition.start == nil else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        }

        if let boundOccurrence {
            guard boundOccurrence.occurrenceID == plannedOccurrenceID,
                  boundOccurrence.dateKey == dateKey,
                  (targetKind == .focus && boundOccurrence.kind == .focus)
                    || (targetKind == .rest && boundOccurrence.kind == .rest),
                  Self.occurrenceIsEligible(
                    boundOccurrence,
                    at: transition.at,
                    allowingEarlyManualBinding: requestKind == .manualSwitch
                  )
            else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        } else if plannedOccurrenceID != nil {
            throw M3DataRepositoryError.invalidRuntimeContext
        }
    }
}

public enum M3DataRepositoryError: Error, Equatable, Sendable {
    case duplicatePlannedOccurrenceID
    case invalidPlannedOccurrence
    case plannedOverlap
    case duplicateExecutionID
    case invalidActualInterval
    case actualOverlap
    case multipleOpenActualIntervals
    case invalidRuntimeLink
    case duplicateOperationID
    case staleRuntimeRevision
    case duplicatePlannedOccurrenceExecution
    case invalidLifecycleInterval
    case invalidActionEvent
    case invalidDeviceIdentity
    case invalidRetentionState
    case invalidTypedPayload
    case inconsistentPlanProjection
    case invalidRuntimeContext
    case staleRuntimeAction
    case staleLifecycleBoundary
    case staleAskFirstTransition
    case invalidProtectedRestTransition
    case staleProtectedRestTransition
    case invalidRestExtension
    case staleRestExtension
    case storeUnavailable
}

/// The stable persistence seam. Business and UI callers depend on this
/// interface and its value types; Core Data remains an adapter detail.
public protocol M3DataRepository: Sendable {
    func loadSnapshot() throws -> M3DataSnapshot
    func install(_ snapshot: M3DataSnapshot) throws
    func transitionActual(
        _ transition: M3ActualTransition
    ) throws -> M3ActualTransitionResult
    func applyDayBoundary(command: M3DayBoundaryCommand) throws -> M3DayBoundaryReceipt
    func applyLifecycleBoundary(
        command: M3LifecycleBoundaryCommand
    ) throws -> M3LifecycleBoundaryReceipt
    func applyAskFirstTransition(
        command: M3AskFirstTransitionCommand
    ) throws -> M3AskFirstTransitionReceipt
    func applyProtectedRestTransition(
        command: M3ProtectedRestTransitionCommand
    ) throws -> M3ProtectedRestTransitionReceipt
    func applyRestExtension(
        command: M3RestExtensionCommand
    ) throws -> M3RestExtensionReceipt
    func validate() throws
}

public extension M3DataRepository {
    func applyDayBoundary(command: M3DayBoundaryCommand) throws -> M3DayBoundaryReceipt {
        throw M3DataRepositoryError.storeUnavailable
    }

    /// Non-Core-Data test adapters must opt in before they can execute an A16
    /// lifecycle mutation. Silent fallback to multiple writes is forbidden.
    func applyLifecycleBoundary(
        command: M3LifecycleBoundaryCommand
    ) throws -> M3LifecycleBoundaryReceipt {
        _ = command
        throw M3DataRepositoryError.storeUnavailable
    }

    func applyAskFirstTransition(
        command: M3AskFirstTransitionCommand
    ) throws -> M3AskFirstTransitionReceipt {
        _ = command
        throw M3DataRepositoryError.storeUnavailable
    }

    func applyProtectedRestTransition(
        command: M3ProtectedRestTransitionCommand
    ) throws -> M3ProtectedRestTransitionReceipt {
        _ = command
        throw M3DataRepositoryError.storeUnavailable
    }

    func applyRestExtension(
        command: M3RestExtensionCommand
    ) throws -> M3RestExtensionReceipt {
        _ = command
        throw M3DataRepositoryError.storeUnavailable
    }
}
