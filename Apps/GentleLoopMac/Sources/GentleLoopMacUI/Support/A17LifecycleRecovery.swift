#if DEBUG
import Foundation
import GentleLoopCore

struct A17LifecycleLabOrigin: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let originID: UUID
    let deviceID: UUID
    let scenarioID: UUID

    init(
        version: Int = Self.currentVersion,
        originID: UUID,
        deviceID: UUID,
        scenarioID: UUID
    ) {
        self.version = version
        self.originID = originID
        self.deviceID = deviceID
        self.scenarioID = scenarioID
    }
}

/// Captures only the Workday and plan projection already present in the
/// synthetic Core Data snapshot. The repository independently compares this
/// content before accepting a checkpoint write.
enum A17HistoricalSnapshotBuilder {
    static func capture(
        from snapshot: M3DataSnapshot,
        at instant: Date,
        makeID: () -> UUID = UUID.init
    ) throws -> [A17HistoricalDaySnapshot] {
        guard instant.timeIntervalSinceReferenceDate.isFinite,
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil else {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }
        let configuration: GentleLoopConfiguration
        do {
            configuration = try JSONDecoder().decode(
                GentleLoopConfiguration.self,
                from: runtime.configuration
            )
            try configuration.validate()
        } catch {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }
        let fallbackIdentifier = snapshot.plannedOccurrences.first?.anchorTimeZoneIdentifier ?? "GMT"
        let zoneIdentifier = configuration.workdayCalendar?.anchorTimeZoneIdentifier
            ?? fallbackIdentifier
        guard let zone = TimeZone(identifier: zoneIdentifier) else {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }
        var dayKeys = Set(snapshot.planDocuments.map(\.dateKey))
        dayKeys.insert(WorkdayCalendar.date(at: instant, in: zone).storageKey)

        var days: [A17HistoricalDaySnapshot] = []
        for dateKey in dayKeys.sorted() {
            guard let date = SelectedDayPlanDate(iso8601Date: dateKey),
                  date.storageKey == dateKey else {
                throw A17LifecycleRecoveryStoreError.invalidCheckpoint
            }
            guard let window = try configuration.workWindow(on: date, fallbackTimeZone: zone) else {
                continue
            }
            let workday = M3WorkdaySnapshot(
                ruleID: window.ruleID,
                ruleRevision: window.ruleRevision,
                localDayKey: window.localDayKey,
                startsAt: window.startAt,
                endsAt: window.endAt,
                timeZoneIdentifier: window.timeZoneIdentifier
            )
            let occurrences = snapshot.plannedOccurrences.filter { $0.dateKey == dateKey }
            days.append(A17HistoricalDaySnapshot(
                id: makeID(),
                workday: workday,
                plannedOccurrences: occurrences
            ))
        }
        guard A17RecoveryPlanner.areUsableHistoricalDays(days) else {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }
        return days.sorted { $0.workday.startsAt < $1.workday.startsAt }
    }

    static func sameScheduleContent(
        _ lhs: [A17HistoricalDaySnapshot],
        _ rhs: [A17HistoricalDaySnapshot]
    ) -> Bool {
        let left = lhs.sorted { $0.workday.startsAt < $1.workday.startsAt }
        let right = rhs.sorted { $0.workday.startsAt < $1.workday.startsAt }
        return left.count == right.count && zip(left, right).allSatisfy {
            $0.workday == $1.workday && $0.plannedOccurrences == $1.plannedOccurrences
        }
    }
}

/// Immutable request for one atomic recovery transaction. The command binds
/// the caller's observed store context and exact evidence bytes; the adapter
/// must reload the checkpoint, Away history and current schedule, then derive
/// the recovery plan inside its transaction. A proposed plan is intentionally
/// not accepted from the caller.
struct A17LifecycleRecoveryCommand: Codable, Equatable, Sendable {
    let operationID: UUID
    let expectedRevision: Int
    let expectedDeviceID: UUID
    let expectedConfiguration: Data
    let expectedOpenExecutionID: UUID?
    let expectedOpenKind: M3ActualKind?
    let expectedCheckpointID: UUID?
    let expectedMarkerBytes: Data?
    let recoverySessionID: UUID
    let recoveryMarkerEventID: UUID
    let recoveryCheckpointID: UUID
    let now: Date

    func validateShape() throws {
        guard expectedRevision >= 0,
              !expectedConfiguration.isEmpty,
              ((expectedOpenExecutionID == nil) == (expectedOpenKind == nil)),
              expectedRevision < Int.max,
              recoverySessionID != operationID,
              recoverySessionID != recoveryMarkerEventID,
              recoverySessionID != recoveryCheckpointID,
              recoveryMarkerEventID != recoveryCheckpointID,
              recoveryMarkerEventID != operationID,
              recoveryCheckpointID != operationID,
              recoveryCheckpointID != expectedCheckpointID,
              now.timeIntervalSinceReferenceDate.isFinite else {
            throw A17LifecycleRecoveryCommandError.invalidShape
        }
    }

    /// Stable bytes for the store's operation receipt. The exact lifecycle
    /// marker remains embedded without decoding or normalizing it.
    func receiptRequestData() throws -> Data {
        try validateShape()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// Persisted with the same transaction as all recovery intervals, the final
/// current-time Actual and the new runtime checkpoint.
struct A17LifecycleRecoveryReceipt: Codable, Equatable, Sendable {
    let operationID: UUID
    let resultingRevision: Int
    let closedExecutionID: UUID?
    let insertedLifecycleIntervalIDs: [UUID]
    let insertedActualExecutionIDs: [UUID]
    let openedExecutionID: UUID?
    let activeExecutionID: UUID?
    let activeKind: M3ActualKind?
    let markerEventID: UUID
    let checkpointID: UUID
    let plan: A17RecoveryPlan
    let preservedMarkerBytes: Data?
}

/// Event-driven checkpoint and lifecycle marker write. A clean boundary closes
/// the active Actual at `now`; a running checkpoint carries its exact open
/// predecessor. Both event payloads and the operation receipt share one store
/// transaction.
enum A17LifecycleEvidenceWrite: Codable, Equatable, Sendable {
    case checkpoint(marker: A17LifecycleMarker, value: A17LastValidCheckpoint)
    /// Lab-only loss/corruption simulation. The envelope is still validated;
    /// these bytes are kept opaque and are never decoded or normalized here.
    case markerBytes(Data?)
}

struct A17LifecycleEvidenceCommand: Codable, Equatable, Sendable {
    let operationID: UUID
    let expectedRevision: Int
    let expectedDeviceID: UUID
    let expectedConfiguration: Data
    let expectedOpenExecutionID: UUID?
    let expectedOpenKind: M3ActualKind?
    let expectedCheckpointID: UUID?
    let expectedMarkerBytes: Data?
    let markerEventID: UUID
    let write: A17LifecycleEvidenceWrite
    let now: Date

    func validateShape() throws {
        guard expectedRevision >= 0,
              expectedRevision < Int.max,
              !expectedConfiguration.isEmpty,
              ((expectedOpenExecutionID == nil) == (expectedOpenKind == nil)),
              now.timeIntervalSinceReferenceDate.isFinite,
              markerEventID != operationID else {
            throw A17LifecycleRecoveryCommandError.invalidShape
        }
        switch write {
        case let .checkpoint(marker, checkpoint):
            let isRunning = marker.state == .running
            guard marker.version == A17LifecycleMarker.currentVersion,
                  marker.changedAt == now,
                  checkpoint.isUsable(),
                  checkpoint.storeRevision == expectedRevision + 1,
                  checkpoint.id != markerEventID,
                  checkpoint.id != operationID,
                  checkpoint.sessionID == marker.sessionID,
                  checkpoint.at == now,
                  (isRunning
                    ? checkpoint.openExecutionID == expectedOpenExecutionID
                        && checkpoint.openKind == expectedOpenKind
                    : checkpoint.openExecutionID == nil && checkpoint.openKind == nil) else {
                throw A17LifecycleRecoveryCommandError.invalidShape
            }
        case .markerBytes:
            break
        }
    }

    func receiptRequestData() throws -> Data {
        try validateShape()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

struct A17LifecycleEvidenceReceipt: Codable, Equatable, Sendable {
    let operationID: UUID
    let resultingRevision: Int
    let markerEventID: UUID
    let activeExecutionID: UUID?
    let checkpointID: UUID?
    let closedExecutionID: UUID?
}

struct A17RecoverySegmentEvidence: Codable, Equatable, Sendable {
    let version: Int
    let checkpointID: UUID
    let classification: A17EvidenceClass
    let reason: A17EvidenceReason
}

enum A17LifecycleReceiptValidator {
    private static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
    private static let decoder = JSONDecoder()

    static func validate(
        _ command: A17LifecycleEvidenceCommand,
        receipt: A17LifecycleEvidenceReceipt,
        receiptOperationID: UUID,
        events: [M3ActionEvent],
        actualIntervals: [M3ActualInterval]
    ) throws {
        try command.validateShape()
        guard command.operationID == receiptOperationID,
              receipt.operationID == command.operationID,
              receipt.resultingRevision == command.expectedRevision + 1,
              receipt.markerEventID == command.markerEventID else {
            throw M3DataRepositoryError.invalidTypedPayload
        }

        switch command.write {
        case let .checkpoint(marker, checkpoint):
            let bytes = try encoder.encode(marker)
            try requireEvent(
                command.markerEventID,
                kind: A17LifecycleEventKind.marker,
                at: command.now,
                payload: try encoder.encode(A17LifecycleMarkerEnvelope(
                    storeRevision: receipt.resultingRevision,
                    markerBytes: bytes
                )),
                in: events
            )
            try requireEvent(
                checkpoint.id,
                kind: A17LifecycleEventKind.checkpoint,
                at: command.now,
                payload: try encoder.encode(checkpoint),
                in: events
            )
            let expectedActive = marker.state == .running
                ? command.expectedOpenExecutionID : nil
            let expectedClosed = marker.state == .running
                ? nil : command.expectedOpenExecutionID
            guard receipt.activeExecutionID == expectedActive,
                  receipt.closedExecutionID == expectedClosed,
                  receipt.checkpointID == checkpoint.id else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            if let expectedExecutionID = expectedActive {
                guard let actual = actualIntervals.first(where: {
                    $0.executionID == expectedExecutionID
                }), actual.kind == command.expectedOpenKind,
                actual.startedAt <= command.now,
                actual.endedAt.map({ $0 >= command.now }) ?? true else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
            if let expectedExecutionID = expectedClosed {
                guard actualIntervals.first(where: {
                    $0.executionID == expectedExecutionID
                })?.endedAt == command.now else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        case let .markerBytes(bytes):
            try requireEvent(
                command.markerEventID,
                kind: A17LifecycleEventKind.marker,
                at: command.now,
                payload: try encoder.encode(A17LifecycleMarkerEnvelope(
                    storeRevision: receipt.resultingRevision,
                    markerBytes: bytes
                )),
                in: events
            )
            guard receipt.activeExecutionID == command.expectedOpenExecutionID,
                  receipt.closedExecutionID == nil,
                  receipt.checkpointID == command.expectedCheckpointID else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            var activeBoundary = command.now
            if let checkpointID = command.expectedCheckpointID {
                guard let checkpointEvent = events.first(where: {
                    $0.eventID == checkpointID && $0.kind == A17LifecycleEventKind.checkpoint
                }), let payload = checkpointEvent.payload,
                let checkpoint = try? decoder.decode(A17LastValidCheckpoint.self, from: payload),
                checkpoint.id == checkpointID else {
                    throw A17LifecycleRecoveryStoreError.invalidCheckpoint
                }
                activeBoundary = checkpoint.at
            }
            if let expectedExecutionID = command.expectedOpenExecutionID {
                guard let actual = actualIntervals.first(where: {
                    $0.executionID == expectedExecutionID
                }), actual.startedAt <= activeBoundary,
                actual.endedAt.map({ $0 >= activeBoundary }) ?? true else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        }
    }

    static func validate(
        _ command: A17LifecycleRecoveryCommand,
        receipt: A17LifecycleRecoveryReceipt,
        receiptOperationID: UUID,
        events: [M3ActionEvent],
        actualIntervals: [M3ActualInterval],
        lifecycleIntervals: [M3LifecycleInterval]
    ) throws {
        try command.validateShape()
        guard command.operationID == receiptOperationID,
              receipt.operationID == command.operationID,
              receipt.resultingRevision == command.expectedRevision + 1,
              receipt.markerEventID == command.recoveryMarkerEventID,
              receipt.checkpointID == command.recoveryCheckpointID,
              receipt.preservedMarkerBytes == command.expectedMarkerBytes,
              receipt.plan.preservesMarkerBytes == command.expectedMarkerBytes,
              Set(receipt.insertedLifecycleIntervalIDs).count == receipt.insertedLifecycleIntervalIDs.count,
              Set(receipt.insertedActualExecutionIDs).count == receipt.insertedActualExecutionIDs.count,
              receipt.insertedLifecycleIntervalIDs.count == receipt.plan.gapSegments.count,
              receipt.insertedActualExecutionIDs.count
                == receipt.plan.gapSegments.count + (receipt.openedExecutionID == nil ? 0 : 1) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }

        let marker = A17LifecycleMarker(
            sessionID: command.recoverySessionID,
            state: .running,
            changedAt: command.now
        )
        try requireEvent(
            command.recoveryMarkerEventID,
            kind: A17LifecycleEventKind.marker,
            at: command.now,
            payload: try encoder.encode(A17LifecycleMarkerEnvelope(
                storeRevision: receipt.resultingRevision,
                markerBytes: try encoder.encode(marker)
            )),
            in: events
        )
        guard let checkpointEvent = events.first(where: {
            $0.eventID == command.recoveryCheckpointID
        }),
        checkpointEvent.kind == A17LifecycleEventKind.checkpoint,
        checkpointEvent.idempotencyKey == command.recoveryCheckpointID,
        checkpointEvent.occurredAt == command.now,
        let payload = checkpointEvent.payload,
        let checkpoint = try? decoder.decode(A17LastValidCheckpoint.self, from: payload),
        checkpoint.id == command.recoveryCheckpointID,
        checkpoint.sessionID == command.recoverySessionID,
        checkpoint.storeRevision == receipt.resultingRevision,
        checkpoint.at == command.now,
        checkpoint.openExecutionID == receipt.activeExecutionID,
        checkpoint.openKind == receipt.activeKind,
        checkpoint.isUsable() else {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }

        let priorEvents = try journalEvents(
            in: events,
            throughRevision: command.expectedRevision
        )
        let priorCheckpoint = try A17LifecycleJournal.latestCheckpoint(in: priorEvents)?.checkpoint
        guard priorCheckpoint?.id == command.expectedCheckpointID,
              try A17LifecycleJournal.latestMarkerBytes(in: priorEvents)
                == command.expectedMarkerBytes else {
            throw A17LifecycleRecoveryStoreError.staleCheckpoint
        }
        let assessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: command.expectedMarkerBytes,
            checkpoint: priorCheckpoint,
            now: command.now
        )
        let expectedPlan = try A17RecoveryPlanner.makePlan(
            assessment: assessment,
            checkpoint: priorCheckpoint,
            now: command.now,
            currentSchedule: nil,
            lifecycleIntervals: lifecycleIntervals
        )
        guard expectedPlan.gapSegments == receipt.plan.gapSegments else {
            throw M3DataRepositoryError.invalidTypedPayload
        }

        if let priorCheckpoint, !receipt.plan.gapSegments.isEmpty {
            let evidence = try encoder.encode(A17RecoverySegmentEvidence(
                version: 1,
                checkpointID: priorCheckpoint.id,
                classification: assessment.classification,
                reason: assessment.reason
            ))
            for index in receipt.plan.gapSegments.indices {
                let segment = receipt.plan.gapSegments[index]
                let actualID = receipt.insertedActualExecutionIDs[index]
                let lifecycleID = receipt.insertedLifecycleIntervalIDs[index]
                let actualKind: M3ActualKind = segment.classification == .unknown
                    ? .unknown : .unavailable
                let lifecycleKind: M3LifecycleKind = segment.classification == .unknown
                    ? .unknown : .unavailable
                let reasonCode = segment.classification == .unknown
                    ? "a17.lifecycle.unknown" : "a17.lifecycle.unavailable"
                guard let actual = actualIntervals.first(where: { $0.executionID == actualID }),
                      actual.kind == actualKind,
                      actual.startedAt == segment.startAt,
                      actual.endedAt == segment.endAt,
                      actual.plannedOccurrenceID == nil,
                      actual.reasonCode == reasonCode,
                      actual.evidencePayload == evidence,
                      actual.workdaySnapshot == segment.workday,
                      let lifecycle = lifecycleIntervals.first(where: { $0.intervalID == lifecycleID }),
                      lifecycle.kind == lifecycleKind,
                      lifecycle.startedAt == segment.startAt,
                      lifecycle.endedAt == segment.endAt,
                      lifecycle.reasonCode == reasonCode,
                      lifecycle.evidencePayload == evidence else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        } else if !receipt.plan.gapSegments.isEmpty {
            throw M3DataRepositoryError.invalidTypedPayload
        }

        let expectedClosedExecutionID = priorCheckpoint?.openKind == .away
            ? nil : priorCheckpoint?.openExecutionID
        guard receipt.closedExecutionID == expectedClosedExecutionID else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        if let expectedClosedExecutionID {
            guard let closed = actualIntervals.first(where: {
                $0.executionID == expectedClosedExecutionID
            }), closed.endedAt == priorCheckpoint?.at,
            closed.startedAt < command.now else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }

        switch receipt.plan.currentTarget {
        case .focus:
            guard receipt.openedExecutionID != nil,
                  receipt.activeExecutionID == receipt.openedExecutionID,
                  receipt.activeKind == .focus else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .rest:
            guard receipt.openedExecutionID != nil,
                  receipt.activeExecutionID == receipt.openedExecutionID,
                  receipt.activeKind == .rest else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .idle:
            guard receipt.openedExecutionID != nil,
                  receipt.activeExecutionID == receipt.openedExecutionID,
                  receipt.activeKind == .idle else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .none(.knownAway):
            guard receipt.openedExecutionID == nil,
                  (receipt.activeExecutionID == nil && receipt.activeKind == nil)
                    || receipt.activeKind == .away else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        case .none(.outsideWorkday), .none(.noUsableCheckpoint):
            guard receipt.openedExecutionID == nil,
                  receipt.activeExecutionID == nil,
                  receipt.activeKind == nil else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        if let closedExecutionID = receipt.closedExecutionID {
            let priorEvents = events.filter { $0.eventID != command.recoveryCheckpointID }
            let priorCheckpoint = try A17LifecycleJournal.latestCheckpoint(in: priorEvents)?.checkpoint
            guard closedExecutionID == command.expectedOpenExecutionID
                    || closedExecutionID == priorCheckpoint?.openExecutionID else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        if let openedExecutionID = receipt.openedExecutionID {
            guard receipt.insertedActualExecutionIDs.last == openedExecutionID,
                  let actual = actualIntervals.first(where: {
                      $0.executionID == openedExecutionID
                  }),
                  actual.startedAt == command.now,
                  actual.endedAt.map({ $0 > command.now }) ?? true else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            switch receipt.plan.currentTarget {
            case let .focus(occurrenceID, workday):
                guard actual.kind == .focus,
                      actual.plannedOccurrenceID == occurrenceID,
                      actual.workdaySnapshot == workday,
                      actual.reasonCode == "a17.recovered.focus" else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case let .rest(occurrenceID, workday):
                guard actual.kind == .rest,
                      actual.plannedOccurrenceID == occurrenceID,
                      actual.workdaySnapshot == workday,
                      actual.reasonCode == "a17.recovered.rest.onScreen" else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case let .idle(workday):
                guard actual.kind == .idle,
                      actual.plannedOccurrenceID == nil,
                      actual.workdaySnapshot == workday,
                      actual.reasonCode == "a17.recovered.idle" else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .none:
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        if case .none(.knownAway) = receipt.plan.currentTarget {
            guard receipt.openedExecutionID == nil,
                  let activeExecutionID = receipt.activeExecutionID,
                  let active = actualIntervals.first(where: {
                      $0.executionID == activeExecutionID
                  }), active.kind == .away,
                  active.startedAt <= command.now,
                  active.endedAt.map({ $0 > command.now }) ?? true else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
    }

    private static func journalEvents(
        in events: [M3ActionEvent],
        throughRevision revision: Int
    ) throws -> [M3ActionEvent] {
        try events.compactMap { event in
            switch event.kind {
            case A17LifecycleEventKind.labOrigin:
                return event
            case A17LifecycleEventKind.marker:
                guard let payload = event.payload,
                      let envelope = try? decoder.decode(A17LifecycleMarkerEnvelope.self, from: payload) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                return envelope.storeRevision <= revision ? event : nil
            case A17LifecycleEventKind.checkpoint:
                guard let payload = event.payload,
                      let checkpoint = try? decoder.decode(A17LastValidCheckpoint.self, from: payload) else {
                    throw A17LifecycleRecoveryStoreError.invalidCheckpoint
                }
                return checkpoint.storeRevision <= revision ? event : nil
            default:
                return nil
            }
        }
    }

    private static func requireEvent(
        _ id: UUID,
        kind: String,
        at: Date,
        payload: Data,
        in events: [M3ActionEvent]
    ) throws {
        guard let event = events.first(where: { $0.eventID == id }),
              event.idempotencyKey == id,
              event.kind == kind,
              event.occurredAt == at,
              event.payload == payload else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }
}

enum A17LifecycleRecoveryCommandError: Error, Equatable {
    case invalidShape
}

/// One required commit seam for the Core Data adapter. Implementors must
/// receipt-check before stale-state checks and commit the whole command
/// in one transaction; default multi-write fallbacks are not provided.
protocol A17LifecycleRecoveryApplying: Sendable {
    func recordEvidence(
        _ command: A17LifecycleEvidenceCommand
    ) throws -> A17LifecycleEvidenceReceipt

    func applyRecovery(
        _ command: A17LifecycleRecoveryCommand
    ) throws -> A17LifecycleRecoveryReceipt
}
#endif
