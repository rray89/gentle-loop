#if DEBUG
import Foundation
import GentleLoopCore

/// One bounded native close. It is intentionally not a generic recovery or
/// backup-adoption capability. All state claims are rechecked under the lease.
struct A18TrackingEndCommand: Codable, Equatable, Sendable {
    let version: Int
    let transition: M3ActualTransition
    let expectedRevision: Int
    let expectedCheckpointID: UUID
    let expectedMarkerBytes: Data
    let reading: ClockReading
    let markerEventID: UUID
    let marker: A17LifecycleMarker
    let checkpoint: A17LastValidCheckpoint

    var operationID: UUID { transition.operationID }

    func validateShape() throws {
        guard version == 1,
              expectedRevision >= 0, expectedRevision < Int.max,
              let context = transition.runtimeContext,
              case .execution = context.expectedPredecessor,
              context.requestKind == .leaveTracking, transition.start == nil,
              transition.at == context.coverageEndAt,
              reading.wallTime == transition.at,
              reading.wallTime.timeIntervalSinceReferenceDate.isFinite,
              reading.continuousTime.seconds.isFinite,
              reading.continuousTime.seconds >= 0,
              !expectedMarkerBytes.isEmpty,
              marker.version == A17LifecycleMarker.currentVersion,
              marker.state == .running, marker.changedAt == transition.at,
              checkpoint.isUsable(), checkpoint.at == transition.at,
              checkpoint.storeRevision == expectedRevision + 1,
              checkpoint.sessionID == marker.sessionID,
              checkpoint.openExecutionID == nil, checkpoint.openKind == nil,
              Set([operationID, markerEventID, checkpoint.id, expectedCheckpointID]).count == 4
        else { throw A18CheckpointError.invalidCommand }
        try context.validateShape(for: transition)
    }

    func requestData() throws -> Data {
        try validateShape()
        return try A18CheckpointCodec.encode(self)
    }
}

struct A18TrackingEndReceipt: Codable, Equatable, Sendable {
    let operationID: UUID
    let resultingRevision: Int
    let closedExecutionID: UUID
    let markerEventID: UUID
    let checkpointID: UUID
}

enum A18CheckpointError: Error, Equatable {
    case invalidCommand
    case unsupportedState
    case closed
    case injectedBeforeMutation
    case injectedBeforeSave
    case acknowledgementLost
}

/// Synthetic, Debug-only fault points. The post-commit case deliberately throws
/// outside performMutation: the durable result must survive an unknown ack.
enum A18CheckpointFault: Sendable {
    case none, beforeMutation, beforeSave, afterCommitAcknowledgement
}

enum A18CheckpointCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}

enum A18TrackingEndReceiptValidator {
    static func validate(_ command: A18TrackingEndCommand,
                         receipt: A18TrackingEndReceipt, receiptOperationID: UUID,
                         events: [M3ActionEvent], actualIntervals: [M3ActualInterval]) throws {
        try command.validateShape()
        guard let context = command.transition.runtimeContext,
              case let .execution(predecessor) = context.expectedPredecessor,
              receiptOperationID == command.operationID,
              receipt.operationID == command.operationID,
              receipt.resultingRevision == command.expectedRevision + 1,
              receipt.closedExecutionID == predecessor,
              receipt.markerEventID == command.markerEventID,
              receipt.checkpointID == command.checkpoint.id,
              let closed = actualIntervals.first(where: { $0.executionID == predecessor }),
              closed.kind == .focus,
              closed.startedAt >= context.coverageStartAt,
              closed.startedAt < command.transition.at,
              closed.endedAt == command.transition.at else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        let markerPayload = try A18CheckpointCodec.encode(A17LifecycleMarkerEnvelope(
            storeRevision: receipt.resultingRevision,
            markerBytes: A18CheckpointCodec.encode(command.marker)
        ))
        for (id, kind, payload) in [
            (command.markerEventID, A17LifecycleEventKind.marker, markerPayload),
            (command.checkpoint.id, A17LifecycleEventKind.checkpoint,
             try A18CheckpointCodec.encode(command.checkpoint))
        ] {
            guard let event = events.first(where: { $0.eventID == id }),
                  event.idempotencyKey == id, event.kind == kind,
                  event.occurredAt == command.transition.at, event.payload == payload else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
    }
}

struct A18TrackingEndService {
    let repository: CoreDataM3DataRepository

    func prepare(at reading: ClockReading, operationID: UUID = UUID()) throws -> A18TrackingEndCommand {
        let snapshot = try repository.loadSnapshot()
        guard let runtime = snapshot.runtime,
              runtime.sessionRevision < Int.max,
              let prior = try A17LifecycleJournal.latestCheckpoint(in: snapshot.actionEvents)?.checkpoint,
              let markerBytes = try A17LifecycleJournal.latestMarkerBytes(in: snapshot.actionEvents),
              let marker = try? JSONDecoder().decode(A17LifecycleMarker.self, from: markerBytes),
              marker.state == .running else { throw A18CheckpointError.unsupportedState }
        let native = M3RuntimeActionService(repository: repository, admission: Self.admission)
        let action = try native.prepare(.leaveTracking, operationID: operationID, at: reading.wallTime)
        let nextMarker = A17LifecycleMarker(sessionID: marker.sessionID, state: .running,
                                           changedAt: reading.wallTime)
        let checkpoint = A17LastValidCheckpoint(
            id: UUID(), sessionID: marker.sessionID, storeRevision: runtime.sessionRevision + 1,
            at: reading.wallTime, openExecutionID: nil, openKind: nil,
            historicalDays: try A17HistoricalSnapshotBuilder.capture(from: snapshot, at: reading.wallTime)
        )
        let command = A18TrackingEndCommand(
            version: 1, transition: action.transition, expectedRevision: runtime.sessionRevision,
            expectedCheckpointID: prior.id, expectedMarkerBytes: markerBytes, reading: reading,
            markerEventID: UUID(), marker: nextMarker, checkpoint: checkpoint
        )
        try command.validateShape()
        return command
    }

    func apply(_ command: A18TrackingEndCommand,
               fault: A18CheckpointFault = .none) throws -> A18TrackingEndReceipt {
        try repository.applyA18TrackingEnd(command, fault: fault)
    }

    private static let admission: M3RuntimeScenarioAdmissionProvider = { snapshot in
        guard let runtime = snapshot.runtime, runtime.session == nil, runtime.onboarding == nil else {
            throw A18CheckpointError.unsupportedState
        }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        try configuration.validate()
        guard let zoneID = configuration.workdayCalendar?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: zoneID) else { throw A18CheckpointError.unsupportedState }
        let windows = try snapshot.planDocuments.map { document in
            guard let day = SelectedDayPlanDate(iso8601Date: document.dateKey),
                  let window = try configuration.workWindow(on: day, fallbackTimeZone: zone) else {
                throw A18CheckpointError.unsupportedState
            }
            return window
        }
        guard !windows.isEmpty else { throw A18CheckpointError.unsupportedState }
        return M3RuntimeScenarioAdmission(coverages: windows.sorted { $0.startAt < $1.startAt })
    }
}
#endif
