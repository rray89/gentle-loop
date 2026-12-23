#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native lifecycle closure", .serialized) @MainActor
struct M3NativeLifecycleTests {
    func enroll(_ f: NativeSessionFixture, reasons: [M3AwayReason] = [], interactivity: M3NativeInteractivity = .confirmed) throws -> M3NativeLifecycleSource {
        _ = try f.owner.beginOrRecover()
        let source = try f.owner.makeLifecycleSourceForTesting(reasons: reasons, interactivity: interactivity)
        _ = try f.owner.receiveLifecycle(); return source
    }
    func advance(_ f: NativeSessionFixture, _ seconds: Double) { f.clock.now.addTimeInterval(seconds); f.clock.seconds += seconds }

    @Test("All four definite causes fence normal execution and return only at capture", arguments: M3AwayReason.allCases)
    func causes(reason: M3AwayReason) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f), held = try #require(try f.owner.currentPublication().proof)
        advance(f, 10)
        source.emitForTesting(added: [reason], interactivity: .unproved, reading: f.clock.read())
        #expect(try !held.admits(snapshot: f.repository.loadSnapshot(), storeURL: f.repository.storeURL))
        let away = try f.owner.receiveLifecycle()
        #expect(away.proof == nil && away.lifecycleState?.mode == .away)
        let raw = try #require(away.snapshot.lifecycleIntervals.first { $0.endedAt == nil })
        #expect(away.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .away)
        let before = away.snapshot, bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualRest) }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.advanceAutomaticBoundary() }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.cleanClose() }
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-away-refusal-\(reason.rawValue)")
        advance(f, 10); let observedEnd = f.clock.read()
        source.emitForTesting(removed: [reason], interactivity: .confirmed, reading: observedEnd)
        advance(f, 30)
        let returned = try f.owner.receiveLifecycle()
        #expect(returned.lifecycleState?.mode == .interactive && returned.proof != nil)
        #expect(returned.snapshot.lifecycleIntervals.first { $0.intervalID == raw.intervalID }?.endedAt == observedEnd.wallTime)
        #expect(returned.snapshot.actualIntervals.first { $0.endedAt == nil }?.startedAt == f.clock.now)
        #expect(returned.snapshot.actualIntervals.contains { $0.kind == .unknown && $0.startedAt == observedEnd.wallTime && $0.endedAt == f.clock.now })
        #expect(returned.receipt?.effects.revisionOwners.count == 1 && returned.receipt?.effects.children.count == 1)
        try f.repository.validate(); try f.record(returned.snapshot, name: "lifecycle-cause-\(reason.rawValue)")
    }

    @Test("Nested causes keep one raw row; reliable final end commits unproved plus Unknown")
    func nestedUnproved() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        let first = try f.owner.receiveLifecycle(), rawID = try #require(first.lifecycleState?.lifecycleIntervalID)
        advance(f, 5); source.emitForTesting(added: [.machineSleeping], interactivity: .unproved, reading: f.clock.read())
        _ = try f.owner.receiveLifecycle()
        advance(f, 5); source.emitForTesting(removed: [.locked], interactivity: .unproved, reading: f.clock.read())
        let nested = try f.owner.receiveLifecycle()
        #expect(nested.lifecycleState?.lifecycleIntervalID == rawID && nested.lifecycleState?.activeReasons == [.machineSleeping])
        advance(f, 5); let end = f.clock.now
        source.emitForTesting(removed: [.machineSleeping], interactivity: .unproved, reading: f.clock.read())
        advance(f, 25)
        let unproved = try f.owner.receiveLifecycle(), checkpoint = f.clock.now
        #expect(unproved.lifecycleState?.mode == .unproved && unproved.lifecycleState?.reliableCauseEnd == end)
        #expect(unproved.proof == nil && unproved.snapshot.runtime?.activeExecutionID == nil)
        #expect(unproved.snapshot.lifecycleIntervals.first { $0.intervalID == rawID }?.endedAt == end)
        #expect(unproved.snapshot.actualIntervals.contains { $0.kind == .unknown && $0.startedAt == end && $0.endedAt == checkpoint })
        #expect(try f.owner.currentPublication().proof == nil)
        advance(f, 30); source.emitForTesting(interactivity: .confirmed, reading: f.clock.read())
        advance(f, 20); let returned = try f.owner.receiveLifecycle()
        #expect(returned.snapshot.actualIntervals.contains { $0.kind == .unknown && $0.startedAt == checkpoint && $0.endedAt == f.clock.now })
        #expect(returned.snapshot.lifecycleIntervals.filter { $0.kind == .away }.count == 1)
        try f.repository.validate(); try f.record(returned.snapshot, name: "lifecycle-nested-unproved-return")
    }

    @Test("Same-instant committed Actual and raw lifecycle points stay separately reserved")
    func immediatePoints() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f)
        source.emitForTesting(added: [.displaySleeping], interactivity: .unproved, reading: f.clock.read())
        let away = try f.owner.receiveLifecycle(), raw = try #require(away.snapshot.lifecycleIntervals.first { $0.kind == .away })
        let actual = try #require(away.snapshot.actualIntervals.first { $0.kind == .away })
        source.emitForTesting(removed: [.displaySleeping], interactivity: .confirmed, reading: f.clock.read())
        let returned = try f.owner.receiveLifecycle(), audit = try #require(try M3NativeReceiptAuthority.audit(returned.snapshot))
        #expect(returned.proof != nil && audit.retiredPoints[actual.executionID]?.original == actual)
        #expect(audit.retiredLifecyclePoints[raw.intervalID]?.original == raw)
        #expect(audit.retiredLifecyclePoints[raw.intervalID]?.checkpointCommitID == away.receipt?.commitID)
        #expect(!returned.snapshot.lifecycleIntervals.contains { $0.intervalID == raw.intervalID })
        #expect(returned.snapshot.actualIntervals.allSatisfy { $0.endedAt == nil || $0.startedAt < $0.endedAt! })
        try f.repository.validate(); try f.record(returned.snapshot, name: "lifecycle-actual-and-raw-points")
    }

    @Test("Queued interruption-return is conservative and newly derived empty rows are omitted")
    func queuedFacts() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read())
        advance(f, 20)
        let returned = try f.owner.receiveLifecycle()
        #expect(returned.proof != nil && returned.snapshot.lifecycleIntervals.allSatisfy { $0.kind != .away })
        #expect(returned.receipt?.effects.lifecycle?.retiredLifecyclePoints.isEmpty == true)
        #expect(returned.snapshot.actualIntervals.first { $0.endedAt == nil }?.startedAt == f.clock.now)
        try f.record(returned.snapshot, name: "lifecycle-queued-empty-intersection")
    }

    @Test("Rollback preserves exact bytes and command IDs", arguments: [CoreDataM3DataRepository.NativeSessionFault.beforeMutation, .afterChild, .beforeSave])
    func rollback(phase: CoreDataM3DataRepository.NativeSessionFault) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        source.emitForTesting(added: [.machineSleeping], interactivity: .unproved, reading: f.clock.read())
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(phase)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.receiveLifecycle() }
        let c = try #require(f.owner.unacknowledgedCommand)
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-rollback-\(phase)", command: c)
        let p = try f.owner.retry()
        #expect(p.receipt?.operationID == c.operationID && p.receipt?.commitID == c.frameID)
        #expect(source.queuedFactsForTesting.isEmpty && f.owner.unacknowledgedCommand == nil)
        try f.record(p.snapshot, name: "lifecycle-rollback-retried-\(phase)")
    }

    @Test("Revoked uncommitted command is frozen; revoked durable ACK still returns original receipt", arguments: [false, true])
    func revokedPending(committed: Bool) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        f.repository.failNativeSessionForTesting(committed ? .afterCommit : .beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.receiveLifecycle() }
        let c = try #require(f.owner.unacknowledgedCommand), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        source.revokeForTesting()
        if committed {
            let p = try f.owner.retry()
            #expect(p.receipt?.operationID == c.operationID && p.proof == nil && f.owner.unacknowledgedCommand == nil)
        } else {
            #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.retry() }
            #expect(f.owner.unacknowledgedCommand == c)
            #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed) }
        }
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-revoked-\(committed)", command: c)
    }

    @Test("Source changes during save revoke proof and retain next immutable fact")
    func saveDelivery() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f), held = try #require(try f.owner.currentPublication().proof)
        advance(f, 10); let reading = f.clock.read(), gate = NativeLifecycleOnce()
        let observer = NotificationCenter.default.addObserver(forName: NSManagedObjectContext.willSaveObjectsNotification, object: nil, queue: nil) { _ in
            gate.once { source.emitForTesting(added: [.switchedAwayFromThisSession], interactivity: .unproved, reading: reading) }
        }
        let p = try f.owner.transitionActual(.manualRest)
        NotificationCenter.default.removeObserver(observer)
        #expect(gate.count == 1 && p.proof == nil && source.queuedFactsForTesting.count == 1)
        #expect(try !held.admits(snapshot: p.snapshot, storeURL: f.repository.storeURL))
        let away = try f.owner.receiveLifecycle()
        #expect(away.lifecycleState?.mode == .away && source.queuedFactsForTesting.isEmpty)
        try f.record(away.snapshot, name: "lifecycle-save-delivery-fence")
    }

    @Test("Stale/contradictory/out-of-order observations and bare decoded source command are preserved", arguments: ["stale", "duplicate", "missing", "contradiction", "bare"])
    func refusedFacts(mode: String) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        if mode == "stale" { source.emitForTesting(added: [.locked], interactivity: .unproved,
            reading: .init(wallTime: f.clock.now.addingTimeInterval(-30), continuousTime: f.clock.read().continuousTime)) }
        else if mode == "duplicate" {
            source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
            source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        } else if mode == "missing" { source.emitForTesting(removed: [.locked], interactivity: .unproved, reading: f.clock.read()) }
        else if mode == "contradiction" { source.emitForTesting(added: [.locked], interactivity: .confirmed, reading: f.clock.read()) }
        else { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if mode == "bare" {
            let admission = try f.admission.bindNativeSession(repository: f.repository), audit = try M3NativeReceiptAuthority.audit(before)
            let c = try M3NativeSessionCommand(operationID: UUID(), operation: .lifecycle, binding: admission,
                reading: f.clock.read(), snapshot: before, audit: audit, lifecycleRequest: source.freeze(includeFacts: true))
            let decoded = try M3NativeWire.decode(M3NativeSessionCommand.self, M3NativeWire.encode(c))
            #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.repository.applyNativeSession(decoded, binding: admission, currentReading: f.clock.read()) }
            try f.recordPreservation(before, bytes: bytes, name: "lifecycle-bare-decoded", command: c)
        } else {
            #expect(throws: (any Error).self) { _ = try f.owner.receiveLifecycle() }
            let c = try #require(f.owner.unacknowledgedCommand)
            try f.recordPreservation(before, bytes: bytes, name: "lifecycle-refused-\(mode)", command: c)
            #expect(throws: (any Error).self) { _ = try f.owner.retry() }; #expect(f.owner.unacknowledgedCommand == c)
        }
    }

    @Test("Saved current/next daily projections cross off-hours, DST and exact exhaustion", arguments: [SelectedDayPlanDate(year: 2027, month: 3, day: 13), .init(year: 2027, month: 11, day: 6)], [false, true])
    func dailyCoverage(date: SelectedDayPlanDate, full: Bool) throws {
        let f = try NativeSessionFixture(first: date, startMinute: full ? 1410 : 990, workdayStart: full ? 0 : 540, workdayEnd: full ? 1440 : 1020)
        defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        let p = try f.owner.receiveLifecycle(), rawID = try #require(p.lifecycleState?.lifecycleIntervalID)
        f.clock.now = f.midnight.addingTimeInterval(full ? 0 : 8 * 3600); f.clock.seconds += 100000
        let off = try f.owner.receiveLifecycle()
        #expect(off.proof == nil && off.lifecycleState?.mode == .away)
        if !full {
            #expect(off.snapshot.runtime?.activeExecutionID == nil)
            #expect(try f.owner.currentPublication().proof == nil)
            let obs = try M3NativeDayBoundarySource.observe(snapshot: off.snapshot, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(off.snapshot))
            #expect(obs.deferral == .lifecycleOwned && !obs.shouldAdvance)
        }
        f.clock.now = f.end; f.clock.seconds += 100000
        let terminal = try f.owner.receiveLifecycle()
        #expect(terminal.proof == nil && terminal.coverageExhausted && terminal.snapshot.runtime?.activeExecutionID == nil)
        #expect(terminal.lifecycleState?.lifecycleIntervalID == rawID)
        #expect(try f.owner.currentPublication().coverageExhausted)
        let away = terminal.snapshot.actualIntervals.filter { $0.kind == .away }
        #expect(away.count == 2 && away.allSatisfy { $0.endedAt! <= $0.workdaySnapshot!.endsAt && $0.startedAt >= $0.workdaySnapshot!.startsAt })
        let before = terminal.snapshot, bytes = try f.bytes(); advance(f, 1)
        #expect(throws: (any Error).self) { _ = try f.owner.receiveLifecycle() }
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-horizon-\(date.storageKey)-\(full)")
        try f.record(terminal.snapshot, name: "lifecycle-dst-terminal-\(date.storageKey)-\(full)")
    }

    @Test("Current-time Focus/Rest/Idle/none return; Rest is only an On-screen directive", arguments: ["focus", "rest", "idle", "none"])
    func returnTargets(target: String) throws {
        let f = try NativeSessionFixture(startMinute: 600, kind: target == "rest" ? .rest : .focus,
            plan: target != "idle", enabled: target != "none")
        defer { f.close() }
        let source = try enroll(f, reasons: [.locked], interactivity: .unproved); advance(f, 10)
        source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read())
        advance(f, 10); let p = try f.owner.receiveLifecycle(), open = p.snapshot.actualIntervals.first { $0.endedAt == nil }
        #expect(p.proof != nil && p.lifecycleState?.mode == .interactive)
        #expect(open?.kind.rawValue == (target == "none" ? nil : target))
        #expect(p.onScreenRestExecutionID == (target == "rest" ? open?.executionID : nil))
        #expect(open?.startedAt == (target == "none" ? nil : f.clock.now))
        try f.record(p.snapshot, name: "lifecycle-return-\(target)")
    }

    @Test("New owner cannot use old begin/manual/B02; explicit baseline retires same-instant raw point", arguments: [false, true])
    func stickyRecovery(unproved: Bool) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f, reasons: [.locked], interactivity: .unproved)
        if unproved {
            advance(f, 10); source.emitForTesting(removed: [.locked], interactivity: .unproved, reading: f.clock.read())
            advance(f, 10); _ = try f.owner.receiveLifecycle()
        }
        let before = try f.repository.loadSnapshot()
        try f.reopen()
        let bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.beginOrRecover() }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualFocus) }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.advanceAutomaticBoundary() }
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-sticky-owner-\(unproved)")
        advance(f, 30)
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let p = try f.owner.receiveLifecycle(), audit = try #require(try M3NativeReceiptAuthority.audit(p.snapshot))
        let oldSession = try M3NativeReceiptAuthority.audit(before)?.latest.marker.sessionID
        #expect(p.proof != nil && p.receipt?.sessionID != oldSession)
        if !unproved { #expect(audit.retiredLifecyclePoints.count == 1) }
        else { #expect(p.snapshot.lifecycleIntervals.filter { $0.kind == .away }.first?.endedAt == before.lifecycleIntervals.first { $0.kind == .away }?.endedAt) }
        try f.record(p.snapshot, name: "lifecycle-sticky-baseline-\(unproved)")
    }
}
private final class NativeLifecycleOnce: @unchecked Sendable {
    private let lock = NSLock(); private var calls = 0
    var count: Int { lock.withLock { calls } }
    func once(_ action: () -> Void) { let run = lock.withLock { if calls != 0 { return false }; calls = 1; return true }; if run { action() } }
}
#endif

#if DEBUG
extension M3NativeLifecycleTests {
    @Test("New facts before an uncommitted retry cannot replace its frozen request")
    func pendingAdvance() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f); advance(f, 10)
        source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.receiveLifecycle() }
        let c = try #require(f.owner.unacknowledgedCommand), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        source.emitForTesting(added: [.displaySleeping], interactivity: .unproved, reading: f.clock.read())
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == c && source.queuedFactsForTesting.count == 2)
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-pending-source-advance", command: c)
    }

    @Test("Only one physical save; reentrant root or bare lifecycle child cannot borrow admission")
    func oneSaveReentry() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f), snapshot = try f.repository.loadSnapshot()
        advance(f, 10); source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        let binding = try f.admission.bindNativeSession(repository: f.repository), reading = f.clock.read()
        let c = try M3NativeSessionCommand(operationID: UUID(), operation: .lifecycle, binding: binding,
            reading: reading, snapshot: snapshot, audit: M3NativeReceiptAuthority.audit(snapshot), lifecycleRequest: source.freeze(includeFacts: true))
        let admission = source.admission(for: try #require(c.lifecycleRequest)), repo = f.repository
        let gate = NativeLifecycleReentry()
        let observer = NotificationCenter.default.addObserver(forName: NSManagedObjectContext.willSaveObjectsNotification, object: nil, queue: nil) { _ in
            gate.check { _ = try repo.applyNativeSession(c, binding: binding, currentReading: reading, lifecycleAdmission: admission) }
        }
        let receipt = try repo.applyNativeSession(c, binding: binding, currentReading: reading, lifecycleAdmission: admission)
        NotificationCenter.default.removeObserver(observer)
        #expect(gate.calls == 1 && gate.refusals == 1)
        #expect(receipt.effects.children.count == 1 && receipt.effects.revisionOwners == receipt.effects.children.map(\.operationID))
        let saved = try repo.loadSnapshot(), bytes = try f.bytes()
        let legacy = M3LifecycleBoundaryCommand(operationID: receipt.effects.children[0].operationID,
            eventID: UUID(), eventStreamID: UUID(), eventOrder: 1, sourceEventID: UUID(), sourceEventStreamID: UUID(),
            sourceEventOrder: 1, reading: reading, configurationToken: saved.runtime!.configuration.base64EncodedString(),
            kind: .timeContextChanged, activeReasons: [.locked], expectedSessionRevision: saved.runtime!.sessionRevision,
            expectedExecutionID: saved.runtime!.activeExecutionID,
            expectedLifecycleIntervalID: receipt.effects.lifecycle?.state.lifecycleIntervalID,
            actualMutation: .preserve, lifecycleMutation: .preserve,
            pendingTransition: .init(expected: nil, replacement: nil, eventID: nil))
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try repo.applyLifecycleBoundary(command: legacy) }
        try f.recordPreservation(saved, bytes: bytes, name: "lifecycle-bare-child-reentry", command: c)
    }

    @Test("Sticky state removal, forged point/source cursor, unknown child and isolated provenance tampering fail all readers", arguments: ["state", "request", "point", "cursor", "child", "provenance"])
    func strictHistory(mode: String) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f, reasons: [.locked], interactivity: .unproved)
        source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read())
        let p = try f.owner.receiveLifecycle(), a = try #require(try M3NativeReceiptAuthority.audit(p.snapshot))
        var events = p.snapshot.actionEvents, receipts = p.snapshot.actionReceipts
        let index = try #require(events.firstIndex { $0.eventID == a.latest.command.frameID }), event = events[index]
        if mode == "point" || mode == "child" {
            let ri = try #require(receipts.firstIndex { $0.operationID == a.latest.command.operationID })
            var json = try #require(try JSONSerialization.jsonObject(with: receipts[ri].resultData) as? [String: Any])
            var effects = json["effects"] as! [String: Any]
            if mode == "point" { var lifecycle = effects["lifecycle"] as! [String: Any]; lifecycle["retiredLifecyclePoints"] = []; effects["lifecycle"] = lifecycle }
            else { effects["children"] = [] }
            json["effects"] = effects
            receipts[ri] = .init(operationID: receipts[ri].operationID, requestData: receipts[ri].requestData,
                resultData: try JSONSerialization.data(withJSONObject: json, options: .sortedKeys))
        } else {
            let payload = try #require(event.payload)
            var json = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
            if mode == "state" { json.removeValue(forKey: "lifecycleState") }
            else {
                var command = json["command"] as! [String: Any]
                if mode == "request" { command.removeValue(forKey: "lifecycleRequest") }
                else {
                    var request = command["lifecycleRequest"] as! [String: Any]
                    if mode == "cursor" { var facts = request["facts"] as! [[String: Any]]; facts[0]["sequence"] = 88; request["facts"] = facts }
                    else { var registration = request["registration"] as! [String: Any]; registration["provenance"] = "production"; request["registration"] = registration }
                    command["lifecycleRequest"] = request
                }
                json["command"] = command
            }
            events[index] = .init(eventID: event.eventID, idempotencyKey: event.idempotencyKey, occurredAt: event.occurredAt,
                kind: event.kind, payload: try JSONSerialization.data(withJSONObject: json, options: .sortedKeys))
        }
        let bad = M3NativeReceiptAuthority.changing(p.snapshot, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: a.latest.command.reading) {} else { Issue.record("Forged lifecycle history admitted") }
        #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: bad, reading: a.latest.command.reading, storeURL: f.repository.storeURL, context: f.context(p.snapshot)) }
        #expect(throws: (any Error).self) { _ = try M3RetentionSupportedAuthority.inspect(bad, cutoff: f.clock.now, phase: .beforeClear) }
        try f.record(bad, name: "lifecycle-bad-\(mode)")
        try f.record(p.snapshot, name: "lifecycle-good-for-\(mode)")
    }

    @Test("Lifecycle values cannot enroll a production-domain origin; older absent extensions stay byte-identical")
    func isolatedAndCompatibility() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let p = try f.owner.beginOrRecover(), a = try #require(try M3NativeReceiptAuthority.audit(p.snapshot))
        for event in p.snapshot.actionEvents {
            if event.kind == M3NativeWire.commitKind {
                let bytes = try #require(event.payload), decoded = try M3NativeWire.decode(M3NativeSessionCommit.self, bytes)
                #expect(try M3NativeWire.encode(decoded) == bytes)
                #expect(!String(decoding: bytes, as: UTF8.self).contains("lifecycleState"))
            }
        }
        for receipt in p.snapshot.actionReceipts {
            let decoded = try M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)
            #expect(try M3NativeWire.encode(decoded) == receipt.resultData)
            #expect(!String(decoding: receipt.requestData, as: UTF8.self).contains("lifecycleRequest"))
        }
        let source = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let binding = try f.admission.bindNativeSession(repository: f.repository)
        var c = try M3NativeSessionCommand(operationID: UUID(), operation: .lifecycle, binding: binding,
            reading: f.clock.read(), snapshot: p.snapshot, audit: a, lifecycleRequest: source.freeze(includeFacts: true))
        var cj = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(c)) as? [String: Any]); cj["domain"] = "production"
        c = try M3NativeWire.decode(M3NativeSessionCommand.self, JSONSerialization.data(withJSONObject: cj, options: .sortedKeys))
        var oj = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(a.origin)) as? [String: Any]); oj["domain"] = "production"
        let production = try M3NativeWire.decode(M3NativeSessionOrigin.self, JSONSerialization.data(withJSONObject: oj, options: .sortedKeys))
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try M3NativeReceiptAuthority.derive(c, origin: production, before: p.snapshot, prior: a.latest) }
        let bytes = try f.bytes(); try f.recordPreservation(p.snapshot, bytes: bytes, name: "lifecycle-production-value-refusal", command: c)
        try f.record(p.snapshot, name: "lifecycle-old-absent-bytes")
    }

    @Test("Natural helper exit then same-store new source baseline; no reseed/signals", arguments: ["away", "unproved"])
    func naturalReopen(mode: String) throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        let bundle = try #require(Bundle(for: NativeLifecycleBundle.self).executableURL)
        func run(_ stage: String) throws -> NativeLifecycleProcessEvidence {
            let log = scope.directory.appending(path: "lifecycle-\(stage).log")
            let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
                "--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeLifecycleProcessEntry/run"
            ], environment: ["GL_NATIVE_LIFECYCLE_SCOPE": scope.directory.path, "GL_NATIVE_LIFECYCLE_STAGE": stage], log: log)
            #expect(child.join())
            let out = try child.capturedOutput(), err = try child.capturedErrors()
            #expect(child.status == 0, "\(String(decoding: out, as: UTF8.self)) \(String(decoding: err, as: UTF8.self))")
            return try M3NativeWire.decode(NativeLifecycleProcessEvidence.self, Data(contentsOf: scope.directory.appending(path: "lifecycle-\(stage).json")))
        }
        let old = try run(mode), new = try run("recover")
        #expect(old.process != new.process && old.sessionID != new.sessionID && old.clock != new.clock)
        #expect(old.root == new.root && old.lineage == new.lineage && old.inode == new.inode)
        #expect(new.revision == old.revision + 1 && new.mode == .interactive)
        #expect(new.rawEnd == old.checkpoint || new.rawEnd == old.rawEnd)
        #expect(mode != "away" || new.rawPoints == 1)
        print("NATIVE_LIFECYCLE_PROCESS_EVIDENCE:\(scope.directory.path)")
    }
}
private final class NativeLifecycleReentry: @unchecked Sendable {
    private let lock = NSLock(); private var state = (0, 0)
    var calls: Int { lock.withLock { state.0 } }; var refusals: Int { lock.withLock { state.1 } }
    func check(_ action: () throws -> Void) {
        lock.withLock { state.0 += 1 }
        do { try action(); Issue.record("Reentrant write acknowledged") }
        catch M3NativeSessionError.unsupportedMutation { lock.withLock { state.1 += 1 } }
        catch { Issue.record("Unexpected reentry rejection \(error)") }
    }
}
private final class NativeLifecycleBundle: NSObject {}
private struct NativeLifecycleProcessEvidence: Codable {
    let process: String; let sessionID: UUID; let clock: UUID; let root: M3NativeRootIdentity; let lineage: UUID
    let inode: UInt64; let revision: Int; let checkpoint: Date; let mode: M3NativeLifecycleMode
    let rawEnd: Date?; let rawPoints: Int
}
@Suite("Private lifecycle natural-exit helper")
struct NativeLifecycleProcessEntry {
    @Test @MainActor func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_LIFECYCLE_SCOPE"], let stage = env["GL_NATIVE_LIFECYCLE_STAGE"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot), date = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
        let zone = TimeZone(identifier: "America/Vancouver")!, start = try SelectedDayPlanTime.instant(on: date, minute: 600, in: zone)
        let now = start.addingTimeInterval(stage == "recover" ? 120 : 0)
        let rootOwner = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repo = try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: zone, makeID: UUID.init, admission: rootOwner).repository
        defer { try? repo.shutdown(); try? rootOwner.close() }
        if stage != "recover" { try NativeSessionFixture.seed(repo, first: date, zone: zone, authoredAt: start.addingTimeInterval(-3 * 86400)) }
        let owner = try M3NativeSessionOwner(admission: admission, repository: repo), clock = NativeSessionClock(now)
        owner.holdClockForTesting { clock.read() }
        if stage != "recover" { _ = try owner.beginOrRecover() }
        else { #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try owner.beginOrRecover() } }
        let source = try owner.makeLifecycleSourceForTesting(reasons: stage == "recover" ? [] : [.locked], interactivity: stage == "recover" ? .confirmed : .unproved)
        var p = try owner.receiveLifecycle()
        if stage == "unproved" {
            clock.now.addTimeInterval(10); clock.seconds += 10
            source.emitForTesting(removed: [.locked], interactivity: .unproved, reading: clock.read())
            clock.now.addTimeInterval(10); clock.seconds += 10; p = try owner.receiveLifecycle()
        }
        let a = try #require(try M3NativeReceiptAuthority.audit(p.snapshot)), attrs = try FileManager.default.attributesOfItem(atPath: repo.storeURL.path)
        try repo.validate()
        let e = NativeLifecycleProcessEvidence(process: a.latest.command.process, sessionID: a.latest.marker.sessionID,
            clock: a.latest.command.reading.continuousTime.scopeID, root: a.origin.root, lineage: a.origin.lineageID,
            inode: (attrs[.systemFileNumber] as! NSNumber).uint64Value, revision: p.snapshot.runtime!.sessionRevision,
            checkpoint: a.latest.checkpoint.at, mode: a.latest.lifecycleState!.mode,
            rawEnd: p.snapshot.lifecycleIntervals.first { $0.kind == .away }?.endedAt, rawPoints: a.retiredLifecyclePoints.count)
        try M3NativeWire.encode(e).write(to: scope.directory.appending(path: "lifecycle-\(stage).json"))
        try M3NativeWire.encode(p.snapshot).write(to: scope.directory.appending(path: "lifecycle-\(stage)-snapshot.json"))
        print("NATIVE_LIFECYCLE_HELPER_NATURAL_EXIT:\(stage):\(a.latest.command.process)")
    }
}
#endif
#if DEBUG
extension M3NativeLifecycleTests {
    @Test("Interactive enrollment stays sticky through manual, B02 and clean frames")
    func interactiveFrames() throws {
        let f = try NativeSessionFixture(); defer { f.close() }
        let source = try enroll(f), state = try #require(try f.owner.currentPublication().lifecycleState)
        advance(f, 10); let manual = try f.owner.transitionActual(.manualRest)
        #expect(manual.lifecycleState == state && manual.proof != nil)
        f.clock.now = f.midnight; f.clock.seconds += 5000
        let boundary = try f.owner.advanceAutomaticBoundary()
        #expect(boundary.lifecycleState == state && boundary.proof != nil)
        advance(f, 10); let clean = try f.owner.cleanClose()
        #expect(clean.lifecycleState == state && clean.proof == nil)
        #expect(source.queuedFactsForTesting.isEmpty)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.beginOrRecover() }
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .unproved)
        advance(f, 10); let baseline = try f.owner.receiveLifecycle()
        #expect(baseline.lifecycleState?.mode == .unproved && baseline.proof == nil && baseline.snapshot.runtime?.activeExecutionID == nil)
        #expect(baseline.snapshot.actualIntervals.contains { $0.kind == .unavailable })
        try f.record(baseline.snapshot, name: "lifecycle-interactive-sticky-frames")
    }

    @Test("Disabled next day has raw Away but no projection or normal proof")
    func disabledNextDay() throws {
        let f = try NativeSessionFixture(startMinute: 1410, plan: false); defer { f.close() }
        let service = FutureWorkdayService(repository: f.repository, clock: { f.authoredAt }, timeZone: f.zone)
        try service.save(.init(isEnabled: false, startMinute: 0, endMinute: 1440), replacing: service.load(for: f.second))
        let source = try enroll(f, reasons: [.locked], interactivity: .unproved)
        f.clock.now = f.midnight.addingTimeInterval(12 * 3600); f.clock.seconds += 100000
        let away = try f.owner.receiveLifecycle()
        #expect(away.proof == nil && away.snapshot.runtime?.activeExecutionID == nil)
        #expect(away.snapshot.actualIntervals.filter { $0.kind == .away }.count == 1)
        source.emitForTesting(removed: [.locked], interactivity: .unproved, reading: f.clock.read())
        advance(f, 10); let unproved = try f.owner.receiveLifecycle()
        #expect(unproved.proof == nil && unproved.snapshot.runtime?.activeExecutionID == nil)
        #expect(unproved.snapshot.actualIntervals.allSatisfy { $0.workdaySnapshot?.localDayKey != f.second.storageKey })
        try f.record(unproved.snapshot, name: "lifecycle-disabled-next-day")
    }

    @Test("Lost interactive return ACK with revoked source emits no proof")
    func interactiveRevokedACK() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f, reasons: [.locked], interactivity: .unproved)
        advance(f, 10); source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read())
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.receiveLifecycle() }
        let c = try #require(f.owner.unacknowledgedCommand), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        source.revokeForTesting(); advance(f, 10)
        let p = try f.owner.retry()
        #expect(p.lifecycleState?.mode == .interactive && p.proof == nil && p.receipt?.operationID == c.operationID)
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualRest) }
        try f.recordPreservation(before, bytes: bytes, name: "lifecycle-interactive-revoked-ack", command: c)
        try f.record(p.snapshot, name: "lifecycle-interactive-revoked-ack")
    }

    @Test("Facts observed during publication read stay queued and prevent fresh proof")
    func publicationDelivery() throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f, reasons: [.locked], interactivity: .unproved)
        advance(f, 10); source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read())
        let reading = f.clock.read(), counter = NativeLifecycleReadDelivery(source: source, reading: reading)
        f.owner.holdClockForTesting { counter.read() }
        let p = try f.owner.receiveLifecycle()
        #expect(counter.reads == 2 && p.lifecycleState?.mode == .interactive && p.proof == nil)
        #expect(source.queuedFactsForTesting.count == 1)
        f.attachClock(); let away = try f.owner.receiveLifecycle()
        #expect(away.lifecycleState?.mode == .away && away.proof == nil)
        try f.record(away.snapshot, name: "lifecycle-publication-read-delivery")
    }
}
private final class NativeLifecycleReadDelivery: @unchecked Sendable {
    private let lock = NSLock(); private let source: M3NativeLifecycleSource; private let reading: ClockReading
    private var count = 0
    init(source: M3NativeLifecycleSource, reading: ClockReading) { self.source = source; self.reading = reading }
    var reads: Int { lock.withLock { count } }
    func read() -> ClockReading {
        let emit = lock.withLock { count += 1; return count == 2 }
        if emit { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: reading) }
        return reading
    }
}
#endif
#if DEBUG
extension M3NativeLifecycleTests {
    @Test("Review repair: current publication requalifies queued/revoked source after fresh clock read", arguments: ["queued", "revoked"])
    func currentPublicationSourceChange(mode: String) throws {
        let f = try NativeSessionFixture(startMinute: 600); defer { f.close() }
        let source = try enroll(f), held = try #require(try f.owner.currentPublication().proof)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let original = try #require(try M3NativeReceiptAuthority.audit(before))
        let pending = f.owner.unacknowledgedCommand, reading = f.clock.read()
        let delivery = NativeLifecycleCurrentReadDelivery(source: source, reading: reading, revoke: mode == "revoked")
        f.owner.holdClockForTesting { delivery.read() }
        var returned: M3NativeSessionOwner.Publication?
        #expect(throws: M3NativeSessionError.invalidAuthority) { returned = try f.owner.currentPublication() }
        let queued = source.queuedFactsForTesting
        let heldAdmits = try held.admits(snapshot: before, storeURL: f.repository.storeURL)
        let returnedAdmits = try returned?.proof?.admits(snapshot: before, storeURL: f.repository.storeURL) ?? false
        #expect(returned == nil && !heldAdmits && !returnedAdmits && delivery.reads == 1)
        #expect(queued.count == (mode == "queued" ? 1 : 0))
        #expect(f.owner.unacknowledgedCommand == pending)
        f.attachClock()
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualRest) }
        #expect(source.queuedFactsForTesting == queued && f.owner.unacknowledgedCommand == pending)
        let after = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(after))
        #expect(audit.latest.command.operationID == original.latest.command.operationID)
        #expect(audit.latest.command.frameID == original.latest.command.frameID && audit.latest.marker.sessionID == original.latest.marker.sessionID)
        #expect(audit.latest.lifecycleState == original.latest.lifecycleState)
        try f.recordPreservation(before, bytes: bytes, name: "review-current-read-\(mode)")
        let record = NativeLifecycleCurrentReadEvidence(mode: mode, scope: f.scope.directory.path,
            reading: reading, clockReads: delivery.reads, publicationReturned: returned != nil,
            proofReturned: returned?.proof != nil, returnedProofAdmits: returnedAdmits, heldProofAdmits: heldAdmits,
            queuedFacts: queued, retainedFacts: source.queuedFactsForTesting,
            originalOperationID: original.latest.command.operationID, originalCommitID: original.latest.command.frameID,
            originalSessionID: original.latest.marker.sessionID, state: original.latest.lifecycleState!,
            snapshotEqual: before == after, bytesEqual: try f.bytes() == bytes, pendingEqual: f.owner.unacknowledgedCommand == pending)
        let path = f.scope.directory.appending(path: "review-current-\(mode).json")
        try M3NativeWire.encode(record).write(to: path)
        print("NATIVE_CURRENT_READ_REPAIR_EVIDENCE:\(path.path)")
    }
}
private final class NativeLifecycleCurrentReadDelivery: @unchecked Sendable {
    private let lock = NSLock(); private let source: M3NativeLifecycleSource
    private let reading: ClockReading; private let revoke: Bool; private var count = 0
    init(source: M3NativeLifecycleSource, reading: ClockReading, revoke: Bool) {
        self.source = source; self.reading = reading; self.revoke = revoke
    }
    var reads: Int { lock.withLock { count } }
    func read() -> ClockReading {
        let deliver = lock.withLock { count += 1; return count == 1 }
        if deliver {
            if revoke { source.revokeForTesting() }
            else { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: reading) }
        }
        return reading
    }
}
private struct NativeLifecycleCurrentReadEvidence: Codable {
    let mode: String; let scope: String; let reading: ClockReading; let clockReads: Int
    let publicationReturned: Bool; let proofReturned: Bool; let returnedProofAdmits: Bool; let heldProofAdmits: Bool
    let queuedFacts: [M3NativeLifecycleFact]; let retainedFacts: [M3NativeLifecycleFact]
    let originalOperationID: UUID; let originalCommitID: UUID; let originalSessionID: UUID
    let state: M3NativeLifecycleState
    let snapshotEqual: Bool; let bytesEqual: Bool; let pendingEqual: Bool
}
#endif
