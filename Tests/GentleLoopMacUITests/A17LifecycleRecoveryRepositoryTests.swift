#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A17 Core Data lifecycle recovery") @MainActor
struct A17LifecycleRecoveryRepositoryTests {
    @Test("evidence event, checkpoint and receipt replay exactly after reopen")
    func evidenceCommitsAtomicallyAndReplays() throws {
        let fixture = try A17RepositoryFixture()
        defer { fixture.remove() }
        let now = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60)
        let command = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: fixture.snapshot,
            at: now,
            state: .running
        )

        let first = try fixture.repository.recordEvidence(command)
        #expect(first.resultingRevision == 1)
        #expect(first.activeExecutionID == fixture.snapshot.runtime?.activeExecutionID)
        #expect(first.closedExecutionID == nil)
        #expect(try fixture.repository.recordEvidence(command) == first)

        try fixture.reopen()
        let reopened = try fixture.repository.loadSnapshot()
        #expect(reopened.runtime?.sessionRevision == 1)
        #expect(try A17LifecycleJournal.latestCheckpoint(in: reopened.actionEvents)?.checkpoint.id
            == first.checkpointID)
        #expect(try A17LifecycleJournal.latestMarkerBytes(in: reopened.actionEvents)
            == markerBytes(from: command))
        #expect(reopened.actionReceipts.contains { $0.operationID == command.operationID })
        #expect(try fixture.repository.recordEvidence(command) == first)
        try fixture.repository.validate()
    }

    @Test("clean exit creates Unavailable history and starts a fresh current Rest")
    func cleanExitRecoversUnavailableAndCurrentRest() throws {
        let fixture = try A17RepositoryFixture()
        defer { fixture.remove() }
        let checkpointAt = A17LifecycleRecoveryLabScenario.initialTime
            .addingTimeInterval(60)
        let running = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: fixture.snapshot,
            at: checkpointAt,
            state: .running
        )
        _ = try fixture.repository.recordEvidence(running)
        try fixture.refresh()

        let cleanAt = checkpointAt.addingTimeInterval(19 * 60)
        let clean = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: fixture.snapshot,
            at: cleanAt,
            state: .cleanExit
        )
        let cleanReceipt = try fixture.repository.recordEvidence(clean)
        #expect(cleanReceipt.closedExecutionID == fixture.snapshot.actualIntervals.first?.executionID)
        #expect(cleanReceipt.activeExecutionID == nil)
        try fixture.refresh()
        #expect(fixture.snapshot.actualIntervals.first?.endedAt == cleanAt)

        try fixture.reopen()
        let now = cleanAt.addingTimeInterval(15 * 60)
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: fixture.snapshot,
            now: now
        )
        let receipt = try fixture.repository.applyRecovery(command)
        #expect(receipt.plan.gapSegments.count == 1)
        #expect(receipt.plan.gapSegments.first?.classification == .unavailable)
        #expect(receipt.plan.currentTarget == .rest(
            occurrenceID: fixture.snapshot.plannedOccurrences.first(where: {
                $0.kind == .rest && $0.dateKey == "2026-09-14"
            })!.occurrenceID,
            workday: try #require(fixture.snapshot.actualIntervals.first?.workdaySnapshot)
        ))
        #expect(receipt.openedExecutionID != nil)

        let recovered = try fixture.repository.loadSnapshot()
        let unavailable = try #require(recovered.actualIntervals.first(where: {
            $0.kind == .unavailable
        }))
        let rest = try #require(recovered.actualIntervals.first(where: {
            $0.executionID == receipt.openedExecutionID
        }))
        #expect(unavailable.startedAt == cleanAt)
        #expect(unavailable.endedAt == now)
        #expect(rest.kind == .rest)
        #expect(rest.startedAt == now)
        #expect(rest.reasonCode == "a17.recovered.rest.onScreen")
        #expect(recovered.runtime?.activeExecutionID == rest.executionID)
        try fixture.repository.validate()
    }

    @Test("malformed marker bytes remain auditable through bounded Unknown recovery")
    func malformedMarkerBytesArePreservedInRecovery() throws {
        let fixture = try A17RepositoryFixture()
        defer { fixture.remove() }
        let checkpointAt = A17LifecycleRecoveryLabScenario.initialTime
            .addingTimeInterval(60)
        let checkpoint = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: fixture.snapshot,
            at: checkpointAt,
            state: .running
        )
        _ = try fixture.repository.recordEvidence(checkpoint)
        try fixture.refresh()

        let malformedBytes = Data([0x7B, 0x00, 0xFF, 0x7D])
        let corruption = try A17LifecycleRecoveryLabScenario.makeMarkerBytesCommand(
            from: fixture.snapshot,
            at: checkpointAt.addingTimeInterval(60),
            bytes: malformedBytes
        )
        _ = try fixture.repository.recordEvidence(corruption)
        try fixture.refresh()

        let now = checkpointAt.addingTimeInterval(20 * 60)
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: fixture.snapshot,
            now: now
        )
        let receipt = try fixture.repository.applyRecovery(command)
        #expect(receipt.plan.gapSegments.count == 1)
        #expect(receipt.plan.gapSegments.first?.classification == .unknown)
        #expect(receipt.preservedMarkerBytes == malformedBytes)

        let recovered = try fixture.repository.loadSnapshot()
        let originalMarkerEvent = try #require(recovered.actionEvents.first {
            $0.eventID == corruption.markerEventID
        })
        let originalPayload = try #require(originalMarkerEvent.payload)
        let originalEnvelope = try JSONDecoder().decode(
            A17LifecycleMarkerEnvelope.self,
            from: originalPayload
        )
        #expect(originalEnvelope.markerBytes == malformedBytes)
        #expect(recovered.actualIntervals.filter { $0.kind == .unknown }.count == 1)
        try fixture.repository.validate()
    }

    @Test("unclean recovery splits Unknown by historical Workday and subtracts Away")
    func unknownRecoveryUsesCapturedDaysAndAway() throws {
        let (snapshot, focusID, awayRange, now) = try unknownAwaySnapshot()
        let fixture = try A17RepositoryFixture(seed: snapshot)
        defer { fixture.remove() }
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: fixture.snapshot,
            now: now
        )

        let receipt = try fixture.repository.applyRecovery(command)
        #expect(receipt.closedExecutionID == focusID)
        #expect(receipt.plan.gapSegments.count == 3)
        #expect(receipt.plan.gapSegments.allSatisfy { $0.classification == .unknown })
        #expect(receipt.plan.currentTarget == .focus(
            occurrenceID: try #require(fixture.snapshot.plannedOccurrences.first {
                $0.dateKey == "2026-09-15" && $0.kind == .focus
            }?.occurrenceID),
            workday: try #require(receipt.plan.gapSegments.last?.workday)
        ))

        let recovered = try fixture.repository.loadSnapshot()
        let priorFocus = try #require(recovered.actualIntervals.first {
            $0.executionID == focusID
        })
        #expect(priorFocus.endedAt == A17LifecycleRecoveryLabScenario.initialTime)
        let unknownActuals = recovered.actualIntervals.filter { $0.kind == .unknown }
        #expect(unknownActuals.count == 3)
        #expect(unknownActuals.allSatisfy { actual in
            guard let end = actual.endedAt else { return false }
            return end <= awayRange.lowerBound || actual.startedAt >= awayRange.upperBound
        })
        #expect(recovered.actualIntervals.filter { $0.kind == .away }.count == 1)
        #expect(recovered.actualIntervals.first {
            $0.executionID == receipt.openedExecutionID
        }?.startedAt == now)
        #expect(recovered.lifecycleIntervals.filter { $0.kind == .unknown }.count == 3)
        #expect(recovered.lifecycleIntervals.allSatisfy { interval in
            guard interval.kind == .unknown, let end = interval.endedAt else { return true }
            return end <= awayRange.lowerBound || interval.startedAt >= awayRange.upperBound
        })
        #expect(receipt.preservedMarkerBytes == command.expectedMarkerBytes)
        try fixture.repository.validate()
    }

    @Test("stale configuration, stale predecessor and Pending all fail closed")
    func staleContextAndPendingAreRejected() throws {
        let fixture = try A17RepositoryFixture()
        defer { fixture.remove() }
        let checkpoint = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: fixture.snapshot,
            at: A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60),
            state: .running
        )
        _ = try fixture.repository.recordEvidence(checkpoint)
        try fixture.refresh()

        let now = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(10 * 60)
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: fixture.snapshot,
            now: now
        )
        let staleConfiguration = copy(
            command,
            expectedConfiguration: Data([0x01, 0x02])
        )
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) {
            try fixture.repository.applyRecovery(staleConfiguration)
        }
        let stalePredecessor = copy(
            command,
            expectedOpenExecutionID: UUID(),
            expectedOpenKind: .focus
        )
        #expect(throws: M3DataRepositoryError.staleLifecycleBoundary) {
            try fixture.repository.applyRecovery(stalePredecessor)
        }

        let pendingFixture = try A17RepositoryFixture(
            focusWithPending: true
        )
        defer { pendingFixture.remove() }
        let pendingCommand = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: pendingFixture.snapshot,
            now: now
        )
        #expect(throws: A17LifecycleRecoveryStoreError.pendingStatePresent) {
            try pendingFixture.repository.applyRecovery(pendingCommand)
        }
        #expect(try pendingFixture.repository.loadSnapshot() == pendingFixture.snapshot)
    }

    @Test("missing checkpoint records no duration and synchronizes only the current Actual")
    func missingCheckpointDoesNotInventDuration() throws {
        let fixture = try A17RepositoryFixture(includeInitialFocus: false)
        defer { fixture.remove() }
        let now = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60)
        let currentDay = try #require(A17HistoricalSnapshotBuilder.capture(
            from: fixture.snapshot,
            at: now
        ).first(where: { $0.workday.localDayKey == "2026-09-14" }))
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: fixture.snapshot,
            now: now
        )

        let receipt = try fixture.repository.applyRecovery(command)
        #expect(receipt.plan.gapSegments.isEmpty)
        #expect(receipt.plan.currentTarget == .focus(
            occurrenceID: try #require(fixture.snapshot.plannedOccurrences.first(where: {
                $0.kind == .focus && $0.startsAt <= now && now < $0.endsAt
            })?.occurrenceID),
            workday: currentDay.workday
        ))
        #expect(receipt.insertedActualExecutionIDs.count == 1)
        #expect(receipt.openedExecutionID != nil)
        #expect(receipt.activeExecutionID == receipt.openedExecutionID)
        let recovered = try fixture.repository.loadSnapshot()
        #expect(recovered.actualIntervals.count == 1)
        #expect(recovered.actualIntervals.first?.kind == .focus)
        #expect(recovered.actualIntervals.first?.startedAt == now)
        #expect(recovered.actualIntervals.first?.endedAt == nil)
        #expect(recovered.lifecycleIntervals.isEmpty)
        #expect(recovered.runtime?.activeExecutionID == receipt.activeExecutionID)
        #expect(try A17LifecycleJournal.latestCheckpoint(in: recovered.actionEvents)?
            .checkpoint.at == now)
        try fixture.repository.validate()
    }

    @Test("fault rollback survives reopen and the exact retry commits once")
    func recoveryFailureRollsBackAndExactRetryCommitsOnce() throws {
        let fixture = try A17RepositoryFixture()
        defer { fixture.remove() }
        let checkpoint = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: fixture.snapshot,
            at: A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60),
            state: .running
        )
        _ = try fixture.repository.recordEvidence(checkpoint)
        try fixture.refresh()
        let now = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(30 * 60)
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: fixture.snapshot,
            now: now
        )
        let before = fixture.snapshot

        fixture.repository.failNextA17RecoveryForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try fixture.repository.applyRecovery(command)
        }
        #expect(try fixture.repository.loadSnapshot() == before)
        try fixture.reopen()
        #expect(try fixture.repository.loadSnapshot() == before)

        let committed = try fixture.repository.applyRecovery(command)
        let afterSuccessfulRetry = try fixture.repository.loadSnapshot()
        try fixture.reopen()
        #expect(try fixture.repository.applyRecovery(command) == committed)
        let after = try fixture.repository.loadSnapshot()
        #expect(after == afterSuccessfulRetry)
        #expect(after.actionReceipts.filter { $0.operationID == command.operationID }.count == 1)
        try fixture.repository.validate()

        var tampered = committed
        tampered = A17LifecycleRecoveryReceipt(
            operationID: tampered.operationID,
            resultingRevision: tampered.resultingRevision + 1,
            closedExecutionID: tampered.closedExecutionID,
            insertedLifecycleIntervalIDs: tampered.insertedLifecycleIntervalIDs,
            insertedActualExecutionIDs: tampered.insertedActualExecutionIDs,
            openedExecutionID: tampered.openedExecutionID,
            activeExecutionID: tampered.activeExecutionID,
            activeKind: tampered.activeKind,
            markerEventID: tampered.markerEventID,
            checkpointID: tampered.checkpointID,
            plan: tampered.plan,
            preservedMarkerBytes: tampered.preservedMarkerBytes
        )
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) {
            try A17LifecycleReceiptValidator.validate(
                command,
                receipt: tampered,
                receiptOperationID: tampered.operationID,
                events: after.actionEvents,
                actualIntervals: after.actualIntervals,
                lifecycleIntervals: after.lifecycleIntervals
            )
        }
    }
}

@MainActor
private final class A17RepositoryFixture {
    let root: URL
    let storeURL: URL
    var repository: CoreDataM3DataRepository
    var snapshot: M3DataSnapshot

    convenience init(
        focusWithPending: Bool = false,
        includeInitialFocus: Bool = true
    ) throws {
        let seed = try A17LifecycleRecoveryLabScenario.makeSeedSnapshot(
            identity: UUID(),
            focusWithPending: focusWithPending,
            includeInitialFocus: includeInitialFocus
        )
        try self.init(seed: seed)
    }

    init(seed: M3DataSnapshot) throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a17-coredata-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storeURL = root.appending(path: "store.sqlite")
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        try repository.install(seed)
        snapshot = try repository.loadSnapshot()
    }

    func refresh() throws {
        snapshot = try repository.loadSnapshot()
    }

    func reopen() throws {
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        snapshot = try repository.loadSnapshot()
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

}

private func markerBytes(from command: A17LifecycleEvidenceCommand) throws -> Data? {
    guard case let .checkpoint(marker, _) = command.write else { return nil }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(marker)
}

private func copy(
    _ command: A17LifecycleRecoveryCommand,
    expectedConfiguration: Data? = nil,
    expectedOpenExecutionID: UUID? = nil,
    expectedOpenKind: M3ActualKind? = nil
) -> A17LifecycleRecoveryCommand {
    A17LifecycleRecoveryCommand(
        operationID: command.operationID,
        expectedRevision: command.expectedRevision,
        expectedDeviceID: command.expectedDeviceID,
        expectedConfiguration: expectedConfiguration ?? command.expectedConfiguration,
        expectedOpenExecutionID: expectedOpenExecutionID ?? command.expectedOpenExecutionID,
        expectedOpenKind: expectedOpenKind ?? command.expectedOpenKind,
        expectedCheckpointID: command.expectedCheckpointID,
        expectedMarkerBytes: command.expectedMarkerBytes,
        recoverySessionID: command.recoverySessionID,
        recoveryMarkerEventID: command.recoveryMarkerEventID,
        recoveryCheckpointID: command.recoveryCheckpointID,
        now: command.now
    )
}

private func unknownAwaySnapshot() throws -> (
    snapshot: M3DataSnapshot,
    focusID: UUID,
    awayRange: Range<Date>,
    now: Date
) {
    let identity = UUID()
    var snapshot = try A17LifecycleRecoveryLabScenario.makeSeedSnapshot(
        identity: identity,
        includeInitialFocus: false
    )
    guard let runtime = snapshot.runtime,
          let focusPlan = snapshot.plannedOccurrences.first(where: {
              $0.dateKey == "2026-09-14" && $0.kind == .focus
          }) else {
        throw A17LifecycleRecoveryStoreError.recoveryBlocked
    }
    let checkpointAt = A17LifecycleRecoveryLabScenario.initialTime
    let days = try A17HistoricalSnapshotBuilder.capture(from: snapshot, at: checkpointAt)
    guard let firstDay = days.first(where: { $0.workday.localDayKey == "2026-09-14" }) else {
        throw A17LifecycleRecoveryStoreError.invalidCheckpoint
    }
    let focusID = UUID()
    let awayActualID = UUID()
    let awayStart = checkpointAt.addingTimeInterval(2 * 60 * 60)
    let awayEnd = awayStart.addingTimeInterval(30 * 60)
    let checkpointID = UUID()
    let sessionID = UUID()
    let marker = A17LifecycleMarker(
        sessionID: sessionID,
        state: .running,
        changedAt: checkpointAt
    )
    let checkpoint = A17LastValidCheckpoint(
        id: checkpointID,
        sessionID: sessionID,
        storeRevision: 1,
        at: checkpointAt,
        openExecutionID: focusID,
        openKind: .focus,
        historicalDays: days
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let markerBytes = try encoder.encode(marker)
    let originEvent = try #require(snapshot.actionEvents.first {
        $0.kind == A17LifecycleEventKind.labOrigin
    })
    let markerEventID = UUID()
    let markerEvent = M3ActionEvent(
        eventID: markerEventID,
        idempotencyKey: markerEventID,
        occurredAt: checkpointAt,
        kind: A17LifecycleEventKind.marker,
        payload: try encoder.encode(A17LifecycleMarkerEnvelope(
            storeRevision: 1,
            markerBytes: markerBytes
        ))
    )
    let checkpointEvent = M3ActionEvent(
        eventID: checkpointID,
        idempotencyKey: checkpointID,
        occurredAt: checkpointAt,
        kind: A17LifecycleEventKind.checkpoint,
        payload: try encoder.encode(checkpoint)
    )
    snapshot = M3DataSnapshot(
        plannedOccurrences: snapshot.plannedOccurrences,
        actualIntervals: [
            M3ActualInterval(
                executionID: focusID,
                kind: .focus,
                startedAt: TemporalLabFoundationSample.start.addingTimeInterval(15 * 60),
                endedAt: awayStart,
                plannedOccurrenceID: focusPlan.occurrenceID,
                reasonCode: "a17.test.pre-gap-focus",
                workdaySnapshot: firstDay.workday
            ),
            M3ActualInterval(
                executionID: awayActualID,
                kind: .away,
                startedAt: awayStart,
                endedAt: awayEnd,
                plannedOccurrenceID: nil,
                reasonCode: "away.machineSleeping",
                workdaySnapshot: firstDay.workday
            ),
        ],
        runtime: M3RuntimeState(
            deviceID: runtime.deviceID,
            configuration: runtime.configuration,
            session: nil,
            onboarding: nil,
            activeExecutionID: nil,
            sessionRevision: 1
        ),
        quarantine: snapshot.quarantine,
        planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments,
        actionReceipts: [],
        lifecycleIntervals: [
            M3LifecycleInterval(
                intervalID: UUID(),
                kind: .away,
                startedAt: awayStart,
                endedAt: awayEnd,
                reasonCode: "away.machineSleeping"
            ),
        ],
        actionEvents: [originEvent, markerEvent, checkpointEvent],
        deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals
    )
    let nextDayStart = TemporalLabFoundationSample.start.addingTimeInterval(24 * 60 * 60)
    return (
        snapshot,
        focusID,
        awayStart..<awayEnd,
        nextDayStart.addingTimeInterval(30 * 60)
    )
}
#endif
