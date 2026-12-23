import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Global policy common recorded readers", .serialized)
struct M3NativeGlobalPolicyReaderTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_READER_MANIFEST"] != nil))
    func recordedReaders() throws {
        let path = try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_READER_MANIFEST"])
        let inputs = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        FileHandle.standardError.write(Data("GLOBAL_LAYOUT: command=\(MemoryLayout<M3NativeSessionCommand>.size) derive=\(MemoryLayout<M3NativeReceiptAuthority.Derivation>.size) globalResult=\(MemoryLayout<M3NativeGlobalEpisode.Result>.size) protectedResult=\(MemoryLayout<M3NativeProtectedRest.Result>.size)\n".utf8))
        #expect(!inputs.isEmpty)
        for path in inputs {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path)), snapshot = try M3NativeWire.decode(M3DataSnapshot.self, bytes)
            let audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
            try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
            #expect(M3NativeRecoveryReader.advice(for: snapshot, at: audit.latest.command.reading) == .recoveryRequired)
            _ = try M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: audit.latest.checkpoint.at, context: audit.context)
            _ = try M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            for actual in snapshot.actualIntervals where actual.kind == .rest { _ = try audit.restNumbers(for: actual.executionID) }
            for event in snapshot.actionEvents where event.kind == M3NativeWire.commitKind {
                let value = try #require(event.payload), commit = try M3NativeWire.decode(M3NativeSessionCommit.self, value)
                #expect(try M3NativeWire.encode(commit) == value)
                if commit.globalPolicy == nil {
                    #expect(!String(decoding: value, as: UTF8.self).contains("expectedPolicyGeneration"))
                    #expect(audit.receipts[commit.command.operationID]?.effects.executionPolicy == nil && audit.receipts[commit.command.operationID]?.effects.globalEpisode == nil)
                }
            }
            if audit.context.globalPolicy == nil {
                #expect(!String(decoding: snapshot.runtime!.configuration, as: UTF8.self).contains("executionPolicy"))
                #expect(try M3NativeWire.encode(M3NativeWire.decode(GentleLoopConfiguration.self, snapshot.runtime!.configuration)) == snapshot.runtime!.configuration)
            } else {
                // In-memory hostile snapshots only; the physical evidence is immutable.
                var config = try M3NativeWire.decode(GentleLoopConfiguration.self, snapshot.runtime!.configuration)
                config.executionPolicy = nil
                let dropped = M3NativeReceiptAuthority.changing(snapshot, configuration: try M3NativeWire.encode(config))
                #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(dropped) }
                let latestID = audit.latest.command.frameID
                let changed = try snapshot.actionEvents.map { event -> M3ActionEvent in
                    guard event.eventID == latestID, let payload = event.payload else { return event }
                    var object = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any]); object.removeValue(forKey: "globalPolicy")
                    return .init(eventID: event.eventID, idempotencyKey: event.idempotencyKey, occurredAt: event.occurredAt,
                        kind: event.kind, payload: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
                }
                #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(M3NativeReceiptAuthority.changing(snapshot, events: changed)) }
            }
            print("GLOBAL_READER_PACKET:\(path)")
        }
    }
}
#if DEBUG
@Suite("Global policy expiry and future-only continuation", .serialized) @MainActor
struct M3NativeGlobalPolicyFrontierTests {
    typealias Rig = M3NativeGlobalPolicyTests.Rig
    @Test("Frozen T settles pre-change Ask; queued lifecycle wins at the same instant", arguments: ["ordinary", "locked", "unproved", "prior-auto"])
    func sharedInstant(_ state: String) throws {
        let x = try Rig(mode: state == "prior-auto" ? .automatic : .ask); defer { x.close() }; try x.at(610)
        if state == "locked" || state == "unproved" { x.life.emitForTesting(added: state == "locked" ? [.locked] : [], interactivity: .unproved, reading: x.f.clock.read()) }
        let count = GlobalPolicySaveCount(), observer = count.observe(x.f.repository.storeURL)
        let value = try x.policy(state == "prior-auto" ? .askFirst : .automatic); NotificationCenter.default.removeObserver(observer)
        #expect(count.count == 1)
        if state == "prior-auto" {
            #expect(M3NativeAskEpisode.current(value.snapshot)?.kind == .rest)
            #expect(try M3NativeAskEpisode.pending(value.snapshot) == nil)
        } else if state == "ordinary" {
            #expect(try x.pending().status == .awaitingDecision && M3NativeAskEpisode.current(value.snapshot)?.kind == .focus)
        } else {
            #expect(try M3NativeAskEpisode.pending(value.snapshot) == nil && value.proof == nil && x.producer.nextWake == nil)
            #expect(state == "locked" ? value.lifecycleState?.mode == .away : value.lifecycleState?.mode == .unproved)
        }
        #expect(x.deliveries.claims.filter { $0.channel == .started }.isEmpty)
        try x.readers("shared-T-" + state)
    }
    @Test("A locked no-Pending protected opportunity never becomes eligible after policy save")
    func lockedDelay() throws {
        let x = try Rig(protected: true); defer { x.close() }; try x.at(610); x.producer.reconcile()
        try x.at(628); x.front?.emitForTesting(bundleIdentifier: "com.example.other", reading: x.f.clock.read()); x.producer.sourceDidChange()
        let before = try #require(try x.audit().context.protection?.episode)
        #expect(before.locked)
        #expect(try M3NativeAskEpisode.pending(x.snapshot()) == nil)
        try x.policy(.automatic); try x.at(628, second: 5); x.producer.reconcile()
        let after = try #require(try x.audit().context.protection?.episode)
        #expect(after.generationID == before.generationID && after.locked)
        #expect(try M3NativeAskEpisode.pending(x.snapshot()) == nil && M3NativeAskEpisode.current(x.snapshot())?.kind == .focus)
        try x.at(640); x.producer.reconcile()
        #expect(try M3ProtectedRestOutcomeEvent.all(in: x.snapshot().actionEvents).map { $0.1.kind } == [.suppressedByProtectedApp])
        try x.readers("locked-no-pending")
    }
    @Test("A normal global Auto opening is not a lifecycle Rest presentation directive")
    func normalRestDirective() throws {
        let x = try Rig(); defer { x.close() }; try x.policy(.automatic); try x.at(610)
        let value = try x.f.owner.reconcileGlobalEpisode()
        #expect(value.proof != nil && value.onScreenRestExecutionID == nil)
        #expect(M3NativeAskEpisode.current(value.snapshot)?.kind == .rest)
        #expect(value.receipt?.effects.globalEpisode?.recoveryRestExecutionID == nil)
        try x.readers("normal-rest-directive")
    }
    @Test("Grandfathered Idle Pending expires once and future Auto does not recreate it")
    func expiry() throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 600), .init(kind: .rest, start: 610, end: 630), .init(kind: .focus, start: 640, end: 660)])
        defer { x.close() }; try x.at(610); x.producer.reconcile(); let pending = try x.pending()
        #expect(pending.askFirst?.continuingFocusExecutionID == nil)
        try x.policy(.automatic); try x.at(631); x.producer.reconcile()
        #expect(try x.pending().status == .closed && M3NativeAskEpisode.current(x.snapshot())?.kind == .idle)
        #expect(try M3AskFirstOutcomeEvent.all(in: x.snapshot().actionEvents).filter { $0.1.generationID == pending.generationID }.count == 1)
        try x.at(640); x.producer.reconcile()
        #expect(x.f.owner.unacknowledgedCommand == nil)
        #expect(x.producer.state == .ready)
        #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus)
        try x.readers("pending-expiry")
    }
    @Test("A whole missed Focus yields only one future reconciliation wake and no backfill")
    func missedFocus() throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 620), .init(kind: .focus, start: 620, end: 630), .init(kind: .focus, start: 640, end: 660)])
        defer { x.close() }; try x.at(610); x.producer.reconcile(); let pending = try x.pending(), actual = try M3NativeAskEpisode.current(x.snapshot())
        try x.policy(.automatic); try x.at(635); x.producer.reconcile()
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        #expect(try M3NativeAskEpisode.current(x.snapshot()) == actual && x.pending().generationID == pending.generationID)
        #expect(x.producer.nextWake?.at == (try SelectedDayPlanTime.instant(on: x.f.first, minute: 640, in: x.f.zone)))
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.f.owner.currentPublication() }
        try x.at(640); x.producer.reconcile()
        #expect(try M3NativeAskEpisode.current(x.snapshot())?.startedAt == x.f.clock.now)
        let snapshot = try x.snapshot(), missedStart = try SelectedDayPlanTime.instant(on: x.f.first, minute: 620, in: x.f.zone)
        let missed = try #require(snapshot.plannedOccurrences.first { $0.startsAt == missedStart })
        #expect(!snapshot.actualIntervals.contains { $0.plannedOccurrenceID == missed.occurrenceID })
        try x.readers("missed-focus-future")
    }
}
#endif
