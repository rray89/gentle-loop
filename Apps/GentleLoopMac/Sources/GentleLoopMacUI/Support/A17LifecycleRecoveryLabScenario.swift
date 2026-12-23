#if DEBUG
import Foundation

import GentleLoopCore

enum A17LifecycleRecoveryLabScenario {
    static let initialTime = TemporalLabFoundationSample.start.addingTimeInterval(30 * 60)

    static func makeSeedSnapshot(
        identity: UUID,
        scenarioID: UUID = UUID(),
        focusWithPending: Bool = false,
        includeInitialFocus: Bool = true
    ) throws -> M3DataSnapshot {
        let base = try M3RuntimeActionService.makeAwayLifecycleLabSnapshot(
            identity: identity,
            focusWithPending: focusWithPending
        )
        guard let runtime = base.runtime,
              let focus = base.plannedOccurrences.first(where: { $0.kind == .focus }) else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        let days = try A17HistoricalSnapshotBuilder.capture(from: base, at: initialTime)
        guard let day = days.first(where: { $0.workday.localDayKey == focus.dateKey }) else {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }
        let executionID = includeInitialFocus ? UUID() : nil
        let actuals: [M3ActualInterval]
        if let executionID {
            actuals = [M3ActualInterval(
                executionID: executionID,
                kind: .focus,
                startedAt: TemporalLabFoundationSample.start.addingTimeInterval(15 * 60),
                endedAt: nil,
                plannedOccurrenceID: focus.occurrenceID,
                reasonCode: "a17.lab.seed.focus",
                workdaySnapshot: day.workday
            )]
        } else {
            actuals = []
        }
        let origin = A17LifecycleLabOrigin(
            originID: UUID(),
            deviceID: identity,
            scenarioID: scenarioID
        )
        let originEvent = M3ActionEvent(
            eventID: origin.originID,
            idempotencyKey: origin.originID,
            occurredAt: TemporalLabFoundationSample.start,
            kind: A17LifecycleEventKind.labOrigin,
            payload: try Self.encoder.encode(origin)
        )
        let updatedRuntime = M3RuntimeState(
            deviceID: runtime.deviceID,
            configuration: runtime.configuration,
            session: nil,
            onboarding: nil,
            activeExecutionID: executionID,
            sessionRevision: 0
        )
        return M3DataSnapshot(
            plannedOccurrences: base.plannedOccurrences,
            actualIntervals: actuals,
            runtime: updatedRuntime,
            quarantine: base.quarantine,
            planDocuments: base.planDocuments,
            reminderDocuments: base.reminderDocuments,
            actionReceipts: base.actionReceipts,
            lifecycleIntervals: base.lifecycleIntervals,
            actionEvents: [originEvent] + base.actionEvents,
            deviceIdentities: base.deviceIdentities,
            retentionState: base.retentionState,
            planProposals: base.planProposals
        )
    }

    static func makeEvidenceCommand(
        from snapshot: M3DataSnapshot,
        at now: Date,
        state: A17LifecycleMarker.State
    ) throws -> A17LifecycleEvidenceCommand {
        guard let runtime = snapshot.runtime else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        let open = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let historicalDays = try A17HistoricalSnapshotBuilder.capture(from: snapshot, at: now)
        let markerSessionID = UUID()
        let marker = A17LifecycleMarker(
            sessionID: markerSessionID,
            state: state,
            changedAt: now
        )
        let checkpoint = A17LastValidCheckpoint(
            id: UUID(),
            sessionID: markerSessionID,
            storeRevision: runtime.sessionRevision + 1,
            at: now,
            openExecutionID: state == .running ? open?.executionID : nil,
            openKind: state == .running ? open?.kind : nil,
            historicalDays: historicalDays
        )
        return A17LifecycleEvidenceCommand(
            operationID: UUID(),
            expectedRevision: runtime.sessionRevision,
            expectedDeviceID: runtime.deviceID,
            expectedConfiguration: runtime.configuration,
            expectedOpenExecutionID: open?.executionID,
            expectedOpenKind: open?.kind,
            expectedCheckpointID: try A17LifecycleJournal.latestCheckpoint(in: snapshot.actionEvents)?.checkpoint.id,
            expectedMarkerBytes: try A17LifecycleJournal.latestMarkerBytes(in: snapshot.actionEvents),
            markerEventID: UUID(),
            write: .checkpoint(marker: marker, value: checkpoint),
            now: now
        )
    }

    static func makeMarkerBytesCommand(
        from snapshot: M3DataSnapshot,
        at now: Date,
        bytes: Data?
    ) throws -> A17LifecycleEvidenceCommand {
        guard let runtime = snapshot.runtime else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        let open = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        return A17LifecycleEvidenceCommand(
            operationID: UUID(),
            expectedRevision: runtime.sessionRevision,
            expectedDeviceID: runtime.deviceID,
            expectedConfiguration: runtime.configuration,
            expectedOpenExecutionID: open?.executionID,
            expectedOpenKind: open?.kind,
            expectedCheckpointID: try A17LifecycleJournal.latestCheckpoint(in: snapshot.actionEvents)?.checkpoint.id,
            expectedMarkerBytes: try A17LifecycleJournal.latestMarkerBytes(in: snapshot.actionEvents),
            markerEventID: UUID(),
            write: .markerBytes(bytes),
            now: now
        )
    }

    static func makeRecoveryCommand(
        from snapshot: M3DataSnapshot,
        now: Date
    ) throws -> A17LifecycleRecoveryCommand {
        guard let runtime = snapshot.runtime else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        let open = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        return A17LifecycleRecoveryCommand(
            operationID: UUID(),
            expectedRevision: runtime.sessionRevision,
            expectedDeviceID: runtime.deviceID,
            expectedConfiguration: runtime.configuration,
            expectedOpenExecutionID: open?.executionID,
            expectedOpenKind: open?.kind,
            expectedCheckpointID: try A17LifecycleJournal.latestCheckpoint(in: snapshot.actionEvents)?.checkpoint.id,
            expectedMarkerBytes: try A17LifecycleJournal.latestMarkerBytes(in: snapshot.actionEvents),
            recoverySessionID: UUID(),
            recoveryMarkerEventID: UUID(),
            recoveryCheckpointID: UUID(),
            now: now
        )
    }

    private static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
}
#endif
