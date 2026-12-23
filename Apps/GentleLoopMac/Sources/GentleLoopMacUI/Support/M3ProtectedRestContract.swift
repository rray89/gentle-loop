import Foundation

import GentleLoopCore

public enum M3ProtectedRestPhase: String, Codable, Equatable, Sendable {
    case delayed
    case suppressionLocked
    case releasedToAsk
    case resolved
    case interruptedByAway
}

public enum M3ProtectedRestStrategy: Codable, Equatable, Sendable {
    case askFirst(topology: M3AskFirstTopology, retryDelay: M3AskFirstRetryDelay)
    case autoStart
}

/// Durable, privacy-minimal state for one scheduled Rest decision. Revisions
/// are monotonic across all generations in the repository's Protected stream.
public struct M3ProtectedRestState: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let eventKind = "m3.protectedRest.state.v1"

    public let version: Int
    public let generationID: UUID
    public let revision: Int
    public let occurrenceID: UUID
    public let planRevision: Int
    public let occurrenceStartsAt: Date
    public let occurrenceEndsAt: Date
    public let workday: M3WorkdaySnapshot
    public let originExecutionID: UUID
    public let originKind: M3ActualKind
    public let strategy: M3ProtectedRestStrategy
    public let firstDelayedAt: Date
    public let updatedAt: Date
    public let protectedBundleIdentifier: String?
    public let protectionReason: String?
    public let phase: M3ProtectedRestPhase

    public init(
        version: Int = currentVersion,
        generationID: UUID,
        revision: Int,
        occurrenceID: UUID,
        planRevision: Int,
        occurrenceStartsAt: Date,
        occurrenceEndsAt: Date,
        workday: M3WorkdaySnapshot,
        originExecutionID: UUID,
        originKind: M3ActualKind,
        strategy: M3ProtectedRestStrategy,
        firstDelayedAt: Date,
        updatedAt: Date,
        protectedBundleIdentifier: String?,
        protectionReason: String?,
        phase: M3ProtectedRestPhase
    ) {
        self.version = version
        self.generationID = generationID
        self.revision = revision
        self.occurrenceID = occurrenceID
        self.planRevision = planRevision
        self.occurrenceStartsAt = occurrenceStartsAt
        self.occurrenceEndsAt = occurrenceEndsAt
        self.workday = workday
        self.originExecutionID = originExecutionID
        self.originKind = originKind
        self.strategy = strategy
        self.firstDelayedAt = firstDelayedAt
        self.updatedAt = updatedAt
        self.protectedBundleIdentifier = protectedBundleIdentifier
        self.protectionReason = protectionReason
        self.phase = phase
    }

    public var ownsDelay: Bool {
        phase == .delayed || phase == .suppressionLocked
    }

    public var isUnresolved: Bool {
        phase == .delayed || phase == .suppressionLocked || phase == .releasedToAsk
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              revision >= 0,
              planRevision >= 0,
              occurrenceStartsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrenceEndsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrenceStartsAt < occurrenceEndsAt,
              firstDelayedAt.timeIntervalSinceReferenceDate.isFinite,
              updatedAt.timeIntervalSinceReferenceDate.isFinite,
              updatedAt >= firstDelayedAt,
              workday.startsAt <= occurrenceStartsAt,
              occurrenceEndsAt <= workday.endsAt,
              originKind == .focus || originKind == .idle,
              protectedBundleIdentifier.map({ !$0.isEmpty }) ?? true,
              protectionReason.map({ !$0.isEmpty }) ?? true else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
    }

    public static func all(in events: [M3ActionEvent]) throws -> [(M3ActionEvent, Self)] {
        try events.filter { $0.kind.hasPrefix("m3.protectedRest.state.") }.map { event in
            guard event.kind == eventKind, let payload = event.payload else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            let state: Self
            do { state = try JSONDecoder().decode(Self.self, from: payload) }
            catch { throw M3DataRepositoryError.invalidProtectedRestTransition }
            try state.validate()
            guard event.idempotencyKey == event.eventID,
                  event.occurredAt == state.updatedAt else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            return (event, state)
        }
    }

    public static func current(in events: [M3ActionEvent]) throws -> Self? {
        let values = try all(in: events)
        guard Set(values.map { $0.1.revision }).count == values.count else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        return values.max(by: { $0.1.revision < $1.1.revision })?.1
    }
}

public enum M3ProtectedRestOutcomeKind: String, Codable, Equatable, Sendable {
    case started
    case suppressedByProtectedApp
}

public enum M3ProtectedRestStartSource: String, Codable, Equatable, Sendable {
    case autoAfterStableClear
    case restNowOverride
}

public struct M3ProtectedRestOutcomeEvent: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let eventKind = "m3.protectedRest.outcome.v1"

    public let version: Int
    public let generationID: UUID
    public let occurrenceID: UUID
    public let planRevision: Int
    public let occurrenceStartsAt: Date
    public let occurrenceEndsAt: Date
    public let originExecutionID: UUID
    public let originKind: M3ActualKind
    public let workday: M3WorkdaySnapshot
    public let kind: M3ProtectedRestOutcomeKind
    public let resolvedAt: Date
    public let startSource: M3ProtectedRestStartSource?
    public let startedExecutionID: UUID?

    public init(
        version: Int = currentVersion,
        generationID: UUID,
        occurrenceID: UUID,
        planRevision: Int,
        occurrenceStartsAt: Date,
        occurrenceEndsAt: Date,
        originExecutionID: UUID,
        originKind: M3ActualKind,
        workday: M3WorkdaySnapshot,
        kind: M3ProtectedRestOutcomeKind,
        resolvedAt: Date,
        startSource: M3ProtectedRestStartSource?,
        startedExecutionID: UUID?
    ) {
        self.version = version
        self.generationID = generationID
        self.occurrenceID = occurrenceID
        self.planRevision = planRevision
        self.occurrenceStartsAt = occurrenceStartsAt
        self.occurrenceEndsAt = occurrenceEndsAt
        self.originExecutionID = originExecutionID
        self.originKind = originKind
        self.workday = workday
        self.kind = kind
        self.resolvedAt = resolvedAt
        self.startSource = startSource
        self.startedExecutionID = startedExecutionID
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              planRevision >= 0,
              occurrenceStartsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrenceEndsAt.timeIntervalSinceReferenceDate.isFinite,
              resolvedAt.timeIntervalSinceReferenceDate.isFinite,
              occurrenceStartsAt < occurrenceEndsAt,
              workday.startsAt <= occurrenceStartsAt,
              occurrenceEndsAt <= workday.endsAt,
              originKind == .focus || originKind == .idle else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        switch kind {
        case .started:
            guard occurrenceStartsAt <= resolvedAt,
                  resolvedAt < occurrenceEndsAt,
                  startSource != nil,
                  startedExecutionID != nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        case .suppressedByProtectedApp:
            guard resolvedAt >= occurrenceEndsAt,
                  startSource == nil,
                  startedExecutionID == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
    }

    public static func all(in events: [M3ActionEvent]) throws -> [(M3ActionEvent, Self)] {
        let legacy = try events.filter { $0.kind.hasPrefix("m3.protectedRest.outcome.") }.map { event in
            guard event.kind == eventKind, let payload = event.payload else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            let value: Self
            do { value = try JSONDecoder().decode(Self.self, from: payload) }
            catch { throw M3DataRepositoryError.invalidProtectedRestTransition }
            try value.validate()
            guard event.idempotencyKey == event.eventID,
                  event.occurredAt >= value.resolvedAt else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            return (event, value)
        }
        return legacy + (try M3NativeProtectedRest.outcomes(events)).compactMap { event, packet in
            packet.protected.map { (event, $0) }
        }
    }
}

public enum M3ProtectedRestTransitionEffect: Codable, Equatable, Sendable {
    case beginDelay
    case lockSuppression
    case releaseToAsk
    case startRest(source: M3ProtectedRestStartSource)
    case suppressAtIdleExpiry
    case suppressAtNextFocus
    case suppressAtTrackingEnd
}

public struct M3ProtectedRestStateTransition: Codable, Equatable, Sendable {
    public let expected: M3ProtectedRestState
    public let replacement: M3ProtectedRestState
    public let eventID: UUID

    public init(expected: M3ProtectedRestState, replacement: M3ProtectedRestState, eventID: UUID) {
        self.expected = expected
        self.replacement = replacement
        self.eventID = eventID
    }

    public func validateInterruption(at date: Date) throws {
        try expected.validate()
        try replacement.validate()
        guard expected.isUnresolved, expected.revision < Int.max,
              replacement == M3ProtectedRestState(
                version: expected.version,
                generationID: expected.generationID,
                revision: expected.revision + 1,
                occurrenceID: expected.occurrenceID,
                planRevision: expected.planRevision,
                occurrenceStartsAt: expected.occurrenceStartsAt,
                occurrenceEndsAt: expected.occurrenceEndsAt,
                workday: expected.workday,
                originExecutionID: expected.originExecutionID,
                originKind: expected.originKind,
                strategy: expected.strategy,
                firstDelayedAt: expected.firstDelayedAt,
                updatedAt: date,
                protectedBundleIdentifier: expected.protectedBundleIdentifier,
                protectionReason: expected.protectionReason,
                phase: .interruptedByAway
              ) else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
    }
}

public struct M3ProtectedRestTransitionReceipt: Codable, Equatable, Sendable {
    public let endedExecutionID: UUID?
    public let activeExecutionID: UUID?
    public let sessionRevision: Int
    public let generationID: UUID
    public let protectedRevision: Int
    public let protectedStateEventID: UUID
    public let pendingEventID: UUID?
    public let pendingRevision: Int?
    public let outcomeEventID: UUID?

    public init(
        endedExecutionID: UUID?,
        activeExecutionID: UUID?,
        sessionRevision: Int,
        generationID: UUID,
        protectedRevision: Int,
        protectedStateEventID: UUID,
        pendingEventID: UUID?,
        pendingRevision: Int?,
        outcomeEventID: UUID?
    ) {
        self.endedExecutionID = endedExecutionID
        self.activeExecutionID = activeExecutionID
        self.sessionRevision = sessionRevision
        self.generationID = generationID
        self.protectedRevision = protectedRevision
        self.protectedStateEventID = protectedStateEventID
        self.pendingEventID = pendingEventID
        self.pendingRevision = pendingRevision
        self.outcomeEventID = outcomeEventID
    }
}

public struct M3ProtectedRestTransitionCommand: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let requestFormat = "m3.protectedRest.transition.v1"

    public let format: String
    public let version: Int
    public let operationID: UUID
    public let reading: ClockReading
    public let observedAt: Date?
    public let configurationToken: String
    public let expectedSessionRevision: Int
    public let expectedExecutionID: UUID?
    public let expectedProtectedState: M3ProtectedRestState?
    public let expectedPending: M3PendingPayload?
    public let effect: M3ProtectedRestTransitionEffect
    public let replacementProtectedState: M3ProtectedRestState
    public let pendingTransition: M3PendingTransition?
    public let openingActual: M3ActualInterval?

    public init(
        format: String = requestFormat,
        version: Int = currentVersion,
        operationID: UUID,
        reading: ClockReading,
        observedAt: Date? = nil,
        configurationToken: String,
        expectedSessionRevision: Int,
        expectedExecutionID: UUID?,
        expectedProtectedState: M3ProtectedRestState?,
        expectedPending: M3PendingPayload?,
        effect: M3ProtectedRestTransitionEffect,
        replacementProtectedState: M3ProtectedRestState,
        pendingTransition: M3PendingTransition? = nil,
        openingActual: M3ActualInterval? = nil
    ) {
        self.format = format
        self.version = version
        self.operationID = operationID
        self.reading = reading
        self.observedAt = observedAt
        self.configurationToken = configurationToken
        self.expectedSessionRevision = expectedSessionRevision
        self.expectedExecutionID = expectedExecutionID
        self.expectedProtectedState = expectedProtectedState
        self.expectedPending = expectedPending
        self.effect = effect
        self.replacementProtectedState = replacementProtectedState
        self.pendingTransition = pendingTransition
        self.openingActual = openingActual
    }

    public var stateEventID: UUID { Self.namespacedID(operationID, namespace: 1) }
    public var outcomeEventID: UUID? {
        switch effect {
        case .startRest, .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
            Self.namespacedID(operationID, namespace: 2)
        case .beginDelay, .lockSuppression, .releaseToAsk:
            nil
        }
    }
    public var pendingEventID: UUID? {
        guard pendingTransition?.expected != pendingTransition?.replacement else { return nil }
        return Self.pendingEventIdentifier(for: operationID)
    }

    static func pendingEventIdentifier(for operationID: UUID) -> UUID {
        namespacedID(operationID, namespace: 3)
    }

    public static func hasRequestFormatMarker(in data: Data) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return value["format"] as? String == requestFormat
    }

    public func validateShape() throws {
        let at = reading.wallTime
        guard format == Self.requestFormat,
              version == Self.currentVersion,
              expectedSessionRevision >= 0,
              expectedSessionRevision < Int.max,
              !configurationToken.isEmpty,
              at.timeIntervalSinceReferenceDate.isFinite,
              reading.continuousTime.seconds.isFinite,
              expectedProtectedState.map({ $0.revision < Int.max }) ?? true,
              replacementProtectedState.revision == (expectedProtectedState?.revision ?? -1) + 1,
              replacementProtectedState.updatedAt == at,
              replacementProtectedState.occurrenceID == expectedProtectedState?.occurrenceID
                || expectedProtectedState == nil
                || expectedProtectedState?.phase == .resolved
                || expectedProtectedState?.phase == .interruptedByAway,
              (pendingTransition == nil || pendingTransition?.expected == expectedPending),
              (pendingTransition?.expected == pendingTransition?.replacement)
                == (pendingEventID == nil),
              (pendingEventID != stateEventID),
              outcomeEventID != stateEventID,
              outcomeEventID == nil || pendingEventID == nil || outcomeEventID != pendingEventID,
              operationID != stateEventID,
              operationID != pendingEventID,
              operationID != outcomeEventID else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        try expectedProtectedState?.validate()
        try replacementProtectedState.validate()
        try expectedPending?.validate()
        try pendingTransition?.expected?.validate()
        try pendingTransition?.replacement?.validate()
        if let observedAt {
            guard observedAt.timeIntervalSinceReferenceDate.isFinite,
                  observedAt >= at else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
        switch effect {
        case .beginDelay:
            guard replacementProtectedState.phase == .delayed,
                  replacementProtectedState.protectedBundleIdentifier != nil,
                  replacementProtectedState.occurrenceStartsAt <= at,
                  at < replacementProtectedState.occurrenceEndsAt,
                  replacementProtectedState.updatedAt >= replacementProtectedState.firstDelayedAt,
                  openingActual == nil,
                  outcomeEventID == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        case .lockSuppression:
            guard expectedProtectedState?.phase == .delayed,
                  replacementProtectedState.phase == .suppressionLocked,
                  replacementProtectedState.generationID == expectedProtectedState?.generationID,
                  replacementProtectedState.occurrenceID == expectedProtectedState?.occurrenceID,
                  replacementProtectedState.updatedAt < replacementProtectedState.occurrenceEndsAt,
                  replacementProtectedState.occurrenceEndsAt.timeIntervalSince(at) < 180,
                  pendingTransition == nil,
                  openingActual == nil,
                  outcomeEventID == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        case .releaseToAsk:
            guard expectedProtectedState?.phase == .delayed,
                  replacementProtectedState.phase == .releasedToAsk,
                  replacementProtectedState.generationID == expectedProtectedState?.generationID,
                  replacementProtectedState.occurrenceID == expectedProtectedState?.occurrenceID,
                  replacementProtectedState.occurrenceEndsAt.timeIntervalSince(at) >= 180,
                  openingActual == nil,
                  outcomeEventID == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        case let .startRest(source):
            guard replacementProtectedState.phase == .resolved,
                  replacementProtectedState.generationID == expectedProtectedState?.generationID,
                  replacementProtectedState.occurrenceID == expectedProtectedState?.occurrenceID,
                  replacementProtectedState.occurrenceStartsAt <= at,
                  at < replacementProtectedState.occurrenceEndsAt,
                  let openingActual,
                  openingActual.kind == .rest,
                  openingActual.plannedOccurrenceID == replacementProtectedState.occurrenceID,
                  openingActual.startedAt == at,
                  openingActual.endedAt == nil,
                  outcomeEventID != nil,
                  (source != .autoAfterStableClear
                    || (expectedProtectedState?.phase == .delayed
                      && replacementProtectedState.strategy == .autoStart
                      && replacementProtectedState.occurrenceEndsAt.timeIntervalSince(at) >= 180)) else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            if source == .restNowOverride, let expectedProtectedState {
                guard expectedProtectedState.isUnresolved else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
        case .suppressAtIdleExpiry:
            guard replacementProtectedState.phase == .resolved,
                  replacementProtectedState.occurrenceEndsAt == at,
                  replacementProtectedState.originKind == .idle,
                  openingActual == nil,
                  outcomeEventID != nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        case .suppressAtNextFocus:
            guard replacementProtectedState.phase == .resolved,
                  at >= replacementProtectedState.occurrenceEndsAt,
                  replacementProtectedState.originKind == .focus,
                  let openingActual,
                  openingActual.kind == .focus,
                  openingActual.plannedOccurrenceID != nil,
                  openingActual.startedAt == at,
                  openingActual.endedAt == nil,
                  outcomeEventID != nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        case .suppressAtTrackingEnd:
            guard replacementProtectedState.phase == .resolved,
                  at == replacementProtectedState.workday.endsAt,
                  replacementProtectedState.occurrenceEndsAt <= at,
                  openingActual == nil,
                  outcomeEventID != nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
    }

    private static func namespacedID(_ operationID: UUID, namespace: UInt8) -> UUID {
        var bytes = operationID.uuid
        let source = withUnsafeBytes(of: &bytes) { Array($0) }
        let tail = ((UInt64(2) << 62) | (UInt64(namespace) << 56) | 0xA15).bigEndian
        let tailBytes = withUnsafeBytes(of: tail) { Array($0) }
        return UUID(uuid: (
            source[0], source[1], source[2], source[3], source[4], source[5], source[6], source[7],
            tailBytes[0], tailBytes[1], tailBytes[2], tailBytes[3], tailBytes[4], tailBytes[5],
            tailBytes[6], tailBytes[7]
        ))
    }
}

public enum M3ScheduledRestResolution {
    public enum Winner: Equatable, Sendable {
        case askFirst(M3AskFirstOutcomeEvent)
        case protected(M3ProtectedRestOutcomeEvent)
    }

    public static func winners(in events: [M3ActionEvent]) throws -> [UUID: Winner] {
        let ask = try M3AskFirstOutcomeEvent.all(in: events)
        let protected = try M3ProtectedRestOutcomeEvent.all(in: events)
        var result: [UUID: Winner] = [:]
        for (_, value) in ask {
            guard result[value.generationID] == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            result[value.generationID] = .askFirst(value)
        }
        for (_, value) in protected {
            guard result[value.generationID] == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            result[value.generationID] = .protected(value)
        }
        return result
    }

    public static func hasFinalizedDecision(
        for occurrenceID: UUID,
        in events: [M3ActionEvent]
    ) throws -> Bool {
        try winners(in: events).values.contains { winner in
            switch winner {
            case let .askFirst(value): value.occurrenceID == occurrenceID
            case let .protected(value): value.occurrenceID == occurrenceID
            }
        }
    }

    public static func winner(
        for generationID: UUID,
        in events: [M3ActionEvent]
    ) throws -> Winner? {
        try winners(in: events)[generationID]
    }
}
