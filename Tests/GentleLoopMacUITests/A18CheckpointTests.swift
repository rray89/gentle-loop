#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A18 atomic tracking-end checkpoint")
struct A18CheckpointTests {
    @Test("native end closes once with marker, checkpoint and receipt in the same revision")
    func atomicCloseAndReopen() throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let before = try fixture.repository.loadSnapshot()
        let command = try fixture.prepare()
        let receipt = try fixture.service.apply(command)
        let after = try fixture.repository.loadSnapshot()
        #expect(after.actualIntervals.count == before.actualIntervals.count)
        #expect(after.actualIntervals.first?.endedAt == A18Fixture.end)
        #expect(after.runtime?.activeExecutionID == nil)
        #expect(after.runtime?.sessionRevision == before.runtime!.sessionRevision + 1)
        #expect(after.actionReceipts.count == before.actionReceipts.count + 1)
        #expect(after.actionEvents.count == before.actionEvents.count + 2)
        #expect(try A17LifecycleJournal.latestCheckpoint(in: after.actionEvents)?.checkpoint == command.checkpoint)
        #expect(command.checkpoint.openExecutionID == nil)
        #expect(command.checkpoint.historicalDays.count == 2)
        #expect(command.marker.state == .running)
        try fixture.reopen()
        #expect(try fixture.repository.loadSnapshot() == after)
        #expect(try fixture.service.apply(command) == receipt)
        #expect(try fixture.repository.loadSnapshot() == after)
    }

    @Test("pre-mutation and prepared pre-save failure retain the last committed checkpoint",
          arguments: [A18CheckpointFault.beforeMutation, .beforeSave])
    func rollback(fault: A18CheckpointFault) throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let command = try fixture.prepare()
        let before = try fixture.repository.loadSnapshot()
        #expect(throws: (any Error).self) { try fixture.service.apply(command, fault: fault) }
        #expect(try fixture.repository.loadSnapshot() == before)
        try fixture.reopen()
        #expect(try fixture.repository.loadSnapshot() == before)
        let receipt = try fixture.service.apply(command)
        #expect(receipt.checkpointID == command.checkpoint.id)
        #expect(try fixture.repository.loadSnapshot().actionReceipts.filter { $0.operationID == command.operationID }.count == 1)
    }

    @Test("unknown post-commit acknowledgement replays exact bytes after real reopen")
    func acknowledgementLoss() throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let command = try fixture.prepare()
        #expect(throws: A18CheckpointError.acknowledgementLost) {
            try fixture.service.apply(command, fault: .afterCommitAcknowledgement)
        }
        let committed = try fixture.repository.loadSnapshot()
        try fixture.reopen()
        let replay = try fixture.service.apply(command)
        #expect(replay.operationID == command.operationID)
        #expect(try fixture.repository.loadSnapshot() == committed)
        let changed: A18TrackingEndCommand = try changedJSON(command) { json in
            var reading = json["reading"] as! [String: Any]
            var continuous = reading["continuousTime"] as! [String: Any]
            continuous["seconds"] = 100_000.0
            reading["continuousTime"] = continuous
            json["reading"] = reading
        }
        #expect(throws: M3DataRepositoryError.duplicateOperationID) { try fixture.service.apply(changed) }
        #expect(try fixture.repository.loadSnapshot() == committed)
    }

    @Test("tracking-end recovery has no overnight gap; next-day recovery intersects captured tracking",
          arguments: [false, true])
    func sameStoreRecovery(nextDay: Bool) throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let close = try fixture.prepare()
        let closeReceipt = try fixture.service.apply(close)
        let closed = try fixture.repository.loadSnapshot()
        let now = nextDay ? A18Fixture.nextDay : A18Fixture.afterEnd
        let recovery = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(from: closed, now: now)
        try fixture.reopen()
        let receipt = try fixture.repository.applyRecovery(recovery)
        let recovered = try fixture.repository.loadSnapshot()
        if nextDay {
            #expect(receipt.plan.gapSegments.count == 1)
            #expect(receipt.plan.gapSegments.first?.startAt == TemporalLabFoundationSample.start.addingTimeInterval(86400))
            #expect(receipt.plan.gapSegments.first?.endAt == now)
            #expect(receipt.plan.gapSegments.first?.classification == .unknown)
            #expect(recovered.actualIntervals.count == 3)
            #expect(recovered.actualIntervals.first(where: { $0.endedAt == nil })?.startedAt == now)
            #expect(recovered.actualIntervals.first(where: { $0.endedAt == nil })?.kind == .focus)
        } else {
            #expect(receipt.plan.gapSegments.isEmpty)
            #expect(recovered.actualIntervals.count == 1)
            #expect(recovered.runtime?.activeExecutionID == nil)
        }
        #expect(closed.actionEvents.allSatisfy { recovered.actionEvents.contains($0) })
        try fixture.reopen()
        #expect(try fixture.repository.applyRecovery(recovery) == receipt)
        // Original close is replayed even after recovery changes the revision.
        #expect(try fixture.service.apply(close) == closeReceipt)
        #expect(try fixture.repository.loadSnapshot() == recovered)
    }

    @Test("recovery failure preserves original checkpoint; exact retry records once")
    func recoveryRollback() throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        _ = try fixture.service.apply(fixture.prepare())
        let before = try fixture.repository.loadSnapshot()
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(from: before, now: A18Fixture.nextDay)
        fixture.repository.failNextA17RecoveryForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try fixture.repository.applyRecovery(command) }
        try fixture.reopen()
        #expect(try fixture.repository.loadSnapshot() == before)
        let result = try fixture.repository.applyRecovery(command)
        let after = try fixture.repository.loadSnapshot()
        try fixture.reopen()
        #expect(try fixture.repository.applyRecovery(command) == result)
        #expect(try fixture.repository.loadSnapshot() == after)
    }

    @Test("caller-supplied history and configuration are independently checked")
    func forgedProofIsRejected() throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let command = try fixture.prepare()
        let before = try fixture.repository.loadSnapshot()
        let history: A18TrackingEndCommand = try changedJSON(command) { json in
            var checkpoint = json["checkpoint"] as! [String: Any]
            checkpoint["historicalDays"] = []
            checkpoint["workdaySnapshotIDs"] = []
            json["checkpoint"] = checkpoint
        }
        #expect(throws: (any Error).self) { try fixture.service.apply(history) }
        let config: A18TrackingEndCommand = try changedJSON(command) { json in
            var transition = json["transition"] as! [String: Any]
            var context = transition["runtimeContext"] as! [String: Any]
            context["configurationToken"] = Data("{}".utf8).base64EncodedString()
            transition["runtimeContext"] = context
            json["transition"] = transition
        }
        #expect(throws: (any Error).self) { try fixture.service.apply(config) }
        #expect(try fixture.repository.loadSnapshot() == before)
    }

    @Test("missing checkpoint is rejected without inventing recovery evidence")
    func missingCheckpoint() throws {
        let fixture = try A18Fixture(initialEvidence: false)
        defer { fixture.remove() }
        let before = try fixture.repository.loadSnapshot()
        #expect(throws: A18CheckpointError.unsupportedState) { try fixture.prepare() }
        try fixture.reopen()
        #expect(try fixture.repository.loadSnapshot() == before)
    }

    @Test("Pending history remains unsupported without mutation", arguments: [M3PendingPayload.Status.awaitingDecision, .interruptedByAway])
    func pendingFailsClosed(status: M3PendingPayload.Status) throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let command = try fixture.prepare()
        let before = try fixture.repository.loadSnapshot()
        let pending = M3PendingPayload(generationID: UUID(), occurrenceID: before.plannedOccurrences[0].occurrenceID,
            status: status, revision: 0, createdAt: A18Fixture.start, updatedAt: A18Fixture.start)
        let eventID = UUID()
        let modified = replacingEvents(before, before.actionEvents + [M3ActionEvent(
            eventID: eventID, idempotencyKey: eventID, occurredAt: A18Fixture.start,
            kind: M3PendingPayload.eventKind, payload: try JSONEncoder().encode(pending))])
        try fixture.repository.install(modified)
        let persisted = try fixture.repository.loadSnapshot()
        #expect(throws: A17LifecycleRecoveryStoreError.pendingStatePresent) { try fixture.service.apply(command) }
        #expect(try fixture.repository.loadSnapshot() == persisted)
    }

    @Test("foreign provenance and clock rollback fail closed")
    func provenanceAndTimeGuards() throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let command = try fixture.prepare()
        let before = try fixture.repository.loadSnapshot()
        let events = try before.actionEvents.map { event -> M3ActionEvent in
            guard event.kind == A17LifecycleEventKind.labOrigin, let bytes = event.payload else { return event }
            let origin = try JSONDecoder().decode(A17LifecycleLabOrigin.self, from: bytes)
            let foreign = A17LifecycleLabOrigin(originID: origin.originID, deviceID: UUID(), scenarioID: origin.scenarioID)
            return M3ActionEvent(eventID: event.eventID, idempotencyKey: event.idempotencyKey,
                occurredAt: event.occurredAt, kind: event.kind, payload: try A18CheckpointCodec.encode(foreign))
        }
        let modified = replacingEvents(before, events)
        try fixture.repository.install(modified)
        let persisted = try fixture.repository.loadSnapshot()
        #expect(throws: A17LifecycleRecoveryStoreError.recoveryBlocked) { try fixture.service.apply(command) }
        #expect(try fixture.repository.loadSnapshot() == persisted)
        try fixture.repository.install(before)
        _ = try fixture.service.apply(command)
        let closed = try fixture.repository.loadSnapshot()
        let recovery = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(from: closed, now: A18Fixture.end.addingTimeInterval(-60))
        #expect(throws: (any Error).self) { try fixture.repository.applyRecovery(recovery) }
        #expect(try fixture.repository.loadSnapshot() == closed)
    }

    @Test("receipt tampering cannot survive snapshot installation")
    func receiptValidation() throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let command = try fixture.prepare()
        _ = try fixture.service.apply(command)
        let before = try fixture.repository.loadSnapshot()
        let changed: M3DataSnapshot = try changedJSON(before) { json in
            var receipts = json["actionReceipts"] as! [[String: Any]]
            let i = receipts.firstIndex { $0["operationID"] as? String == command.operationID.uuidString }!
            let original = Data(base64Encoded: receipts[i]["resultData"] as! String)!
            var receipt = try JSONSerialization.jsonObject(with: original) as! [String: Any]
            receipt["closedExecutionID"] = UUID().uuidString
            receipts[i]["resultData"] = try JSONSerialization.data(withJSONObject: receipt).base64EncodedString()
            json["actionReceipts"] = receipts
        }
        #expect(throws: (any Error).self) { try fixture.repository.install(changed) }
        #expect(try fixture.repository.loadSnapshot() == before)
    }

    @Test("two repository handles replay one committed end")
    func twoHandles() async throws {
        let fixture = try A18Fixture()
        defer { fixture.remove() }
        let second = try CoreDataM3DataRepository.open(storeURL: fixture.url)
        defer { try? second.shutdown() }
        let command = try fixture.prepare()
        let first = fixture.repository
        async let a = first.applyA18TrackingEnd(command)
        async let b = second.applyA18TrackingEnd(command)
        let (one, two) = try await (a, b)
        #expect(one == two)
        #expect(try first.loadSnapshot().actionReceipts.filter { $0.operationID == command.operationID }.count == 1)
    }

    @MainActor @Test("real isolated session keeps identities across lost acknowledgements and reopen")
    func sessionCaller() throws {
        let session = try A18CheckpointLabSession.openIsolated()
        let url = URL(fileURLWithPath: session.storePath)
        defer { try? session.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(session.canCloseTracking)
        #expect(throws: A18CheckpointError.acknowledgementLost) { try session.closeTracking(fault: .afterCommitAcknowledgement) }
        #expect(!session.canRecover)
        #expect(session.hasCloseCommand)
        #expect(session.currentDate == A18CheckpointLabSession.trackingEnd)
        let committed = session.snapshot
        try session.replayClose()
        #expect(session.snapshot == committed)
        #expect(session.canRecover)
        #expect(throws: A18CheckpointError.acknowledgementLost) {
            try session.reopenAndRecover(nextDay: true, fault: .afterCommitAcknowledgement)
        }
        #expect(session.hasRecoveryCommand)
        #expect(!session.canRecover)
        #expect(session.currentDate == A18CheckpointLabSession.nextDayRecoveryAt)
        let recovered = session.snapshot
        try session.replayRecovery()
        #expect(session.snapshot == recovered)
        #expect(session.storePath == url.path)
        #expect(session.currentDate == A18CheckpointLabSession.nextDayRecoveryAt)
        try session.replayClose()
        #expect(session.snapshot == recovered)
        #expect(session.currentDate == A18CheckpointLabSession.nextDayRecoveryAt)
        try session.close()
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(throws: A18CheckpointError.closed) { try session.replayRecovery() }
    }
}

private final class A18Fixture {
    static let start = A17LifecycleRecoveryLabScenario.initialTime
    static let end = TemporalLabFoundationSample.start.addingTimeInterval(8 * 3600)
    static let afterEnd = end.addingTimeInterval(300)
    static let nextDay = TemporalLabFoundationSample.start.addingTimeInterval(86400 + 35 * 60)
    let url: URL
    var repository: CoreDataM3DataRepository
    var service: A18TrackingEndService { A18TrackingEndService(repository: repository) }

    init(initialEvidence: Bool = true) throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a18-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        url = root.appending(path: "store.sqlite")
        repository = try CoreDataM3DataRepository.open(storeURL: url)
        try repository.install(A17LifecycleRecoveryLabScenario.makeSeedSnapshot(identity: UUID()))
        if initialEvidence {
            _ = try repository.recordEvidence(A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                from: repository.loadSnapshot(), at: Self.start, state: .running))
        }
    }

    func prepare() throws -> A18TrackingEndCommand {
        try service.prepare(at: .init(wallTime: Self.end, continuousTime: .init(scopeID: UUID(), seconds: 27000)))
    }

    func reopen() throws {
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: url)
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

private func changedJSON<T: Codable>(_ value: T, _ edit: (inout [String: Any]) throws -> Void) throws -> T {
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
    try edit(&json)
    return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json))
}

private func replacingEvents(_ snapshot: M3DataSnapshot, _ events: [M3ActionEvent]) -> M3DataSnapshot {
    M3DataSnapshot(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
        runtime: snapshot.runtime, quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments, actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: events,
        deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals)
}
#endif
