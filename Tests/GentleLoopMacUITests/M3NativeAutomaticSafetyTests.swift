#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native automatic authority and atomicity", .serialized) @MainActor
struct M3NativeAutomaticSafetyTests {
    let base = M3NativeAskEpisodeTests()
    let auto = M3NativeAutomaticTests()
    @Test("Every derived child rolls back original bytes and IDs before exact retry", arguments: ["adjacent", "late", "early", "temporary", "headsup", "B02", "whole-workday"])
    func rollback(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f)
        if mode == "early" || mode == "headsup" { try base.at(f, 610); _ = try f.owner.reconcileAutomaticEpisode() }
        if mode == "B02" { try base.at(f, 1020); _ = try f.owner.reconcileAutomaticEpisode(); f.clock.now = try SelectedDayPlanTime.instant(on: f.second, minute: 600, in: f.zone); f.clock.seconds += 86400 }
        else if mode == "whole-workday" { f.clock.now = try SelectedDayPlanTime.instant(on: f.second, minute: 600, in: f.zone); f.clock.seconds += 86400 }
        else { try base.at(f, mode == "early" ? 619 : mode == "temporary" ? 601 : mode == "headsup" ? 615 : mode == "late" ? 621 : 610, second: mode == "early" ? 56 : 0) }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) {
            if mode == "early" || mode == "temporary" { _ = try f.owner.automaticManual(.manualRest) }
            else if mode == "headsup" {
                let a = try #require(try M3NativeReceiptAuthority.audit(before)), token = try #require(try M3NativeAutomaticEpisode.reminder(before, audit: a, at: f.clock.now, generation: 0))
                _ = try f.owner.claimAutomaticHeadsUp(token)
            } else { _ = try f.owner.reconcileAutomaticEpisode() }
        }
        let c = try #require(f.owner.unacknowledgedCommand), a = try #require(try M3NativeReceiptAuthority.audit(before))
        let d = try M3NativeReceiptAuthority.derive(c, origin: a.origin, before: before, prior: a.latest)
        try f.recordPreservation(before, bytes: bytes, name: "auto-fault-" + mode + "-before", command: c)
        for child in d.receipt.effects.children {
            f.repository.failNativeSessionForTesting(.afterOwnedChild(child.operationID))
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
            #expect(f.owner.unacknowledgedCommand == c)
            try f.recordPreservation(before, bytes: bytes, name: "auto-fault-" + mode + "-" + child.operationID.uuidString, command: c)
        }
        f.repository.failNativeSessionForTesting(.beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
        try f.recordPreservation(before, bytes: bytes, name: "auto-fault-" + mode + "-save", command: c)
        let receipt = try #require(try f.owner.retry().receipt)
        #expect(receipt == d.receipt && f.owner.unacknowledgedCommand == nil)
        for claim in try M3NativeAskEpisode.claims(f.repository.loadSnapshot()) { #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("Retry resent") }) }
        try auto.readers(f, "fault-" + mode)
    }
    @Test("Started outside synchronous producer ACK, lost ACK and reopen never record", arguments: ["fresh", "E", "source", "scope", "later-root", "lost", "reopen"])
    func started(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; let source = try base.enroll(f); try base.at(f, 610)
        if mode == "lost" { f.repository.failNativeSessionForTesting(.afterCommit); #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileAutomaticEpisode() }; _ = try f.owner.retry() }
        else { _ = try f.owner.reconcileAutomaticEpisode() }
        let s = try f.repository.loadSnapshot(), claim = try #require(try M3NativeAskEpisode.claims(s).first { $0.channel == .started })
        #expect(claim.eligibleUntil == claim.opening?.occurrence.endsAt)
        if mode == "E" { try base.at(f, 630) }
        if mode == "source" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
        if mode == "scope" { f.owner.holdClockForTesting { .init(wallTime: f.clock.now, continuousTime: .init(scopeID: UUID(), seconds: f.clock.seconds)) } }
        if mode == "later-root" { try base.at(f, 611); _ = try f.owner.automaticManual(.manualFocus) }
        if mode == "reopen" { try f.reopen(); _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(); var callbacks = 0
        let dispatched = (try? f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }) ?? false
        #expect(!dispatched && callbacks == 0)
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        try f.recordPreservation(before, bytes: bytes, name: "auto-started-" + mode)
        try auto.readers(f, "started-" + mode)
    }
    @Test("Retained source and final clock refuse nil Actual, queued facts and scope changes", arguments: ["nil-source", "nil-final", "queued", "scope", "away", "unproved"])
    func source(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 610, end: 640)], start: mode.hasPrefix("nil") ? 530 : 600)
        defer { f.close() }; let source = try base.enroll(f)
        let p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if mode == "scope" { f.owner.holdClockForTesting { .init(wallTime: f.clock.now, continuousTime: .init(scopeID: UUID(), seconds: f.clock.seconds)) } }
        else if mode == "nil-final" {
            let box = AutoOnce()
            f.owner.holdClockForTesting { if !box.used { box.used = true; source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }; return f.clock.read() }
        } else { source.emitForTesting(added: mode == "unproved" ? [] : [.locked], interactivity: .unproved, reading: f.clock.read()) }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.automaticObservation() }
        if mode == "away" || mode == "unproved" { p.sourceDidChange(); #expect(p.state == .noninteractive); try f.record(f.repository.loadSnapshot(), name: "auto-source-" + mode) }
        else { p.reconcile(); #expect(p.state == .blocked && p.nextWake == nil); try f.recordPreservation(before, bytes: bytes, name: "auto-source-" + mode) }
    }
    @Test("Late lifecycle fact uses exact Auto E and Unknown gap", arguments: ["away", "unproved"])
    func lateLifecycle(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 620)])
        defer { f.close() }; let source = try base.enroll(f); try base.at(f, 601); _ = try f.owner.automaticManual(.manualRest); _ = try f.owner.automaticManual(.manualFocus)
        let a = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try base.at(f, 612); source.emitForTesting(added: mode == "away" ? [.locked] : [], interactivity: .unproved, reading: f.clock.read())
        _ = try f.owner.receiveLifecycle()
        let s = try f.repository.loadSnapshot(), end = try SelectedDayPlanTime.instant(on: f.first, minute: 610, in: f.zone)
        #expect(s.actualIntervals.first { $0.executionID == a.executionID }?.endedAt == end)
        #expect(s.actualIntervals.contains { $0.kind == .unknown && $0.startedAt == end && $0.endedAt == f.clock.now })
        try auto.readers(f, "late-lifecycle-" + mode)
    }
    @Test("Owned cancellation prevents due work and manual; scheduler return stop cancels late handle", arguments: ["due", "manual", "return", "clock"])
    func stop(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f); let scheduler = AutomaticScheduler(), p = try auto.producer(f, scheduler: scheduler); defer { p.stop() }; p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), old = try #require(p.nextWake)
        if mode == "return" { scheduler.onSchedule = { _ in p.stop() }; try base.at(f, 601); p.reconcile() }
        else if mode == "clock" { f.owner.holdClockForTesting { p.stop(); return f.clock.read() }; try base.at(f, 601); p.reconcile() }
        else { scheduler.handles.last?.onCancel = { p.stop() }; try base.at(f, mode == "due" ? 610 : 601)
            if mode == "manual" { #expect(throws: M3NativeSessionError.unsupportedMutation) { try p.manual(.manualRest) } } else { p.deadlineFired(old) }
        }
        #expect(p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
        p.reconcile(); p.deadlineFired(old); p.retry(); p.sourceDidChange()
        try f.recordPreservation(before, bytes: bytes, name: "auto-stop-" + mode)
    }
    @Test("Canonical early opening is strict across all readers; forged index/child/window/profile refuses", arguments: ["child", "window", "predecessor", "profile", "claim", "operation"])
    func forged(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f); try base.at(f, 619, second: 56); _ = try f.owner.automaticManual(.manualRest)
        let s = try f.repository.loadSnapshot(); var receipts = s.actionReceipts; var events = s.actionEvents
        if mode == "claim" {
            let id = UUID(), event = M3ActionEvent(eventID: id, idempotencyKey: id, occurredAt: f.clock.now,
                kind: M3NativeDeliveryClaim.eventKind, payload: Data("{\"channel\":\"unknown\"}".utf8))
            events.append(event)
            #expect(throws: (any Error).self) { _ = try M3NativeAskEpisode.claims(M3NativeReceiptAuthority.changing(s, events: events)) }
        } else if mode == "operation" {
            let i = try #require(receipts.firstIndex { (try? M3NativeWire.decode(M3NativeSessionCommand.self, $0.requestData))?.reading.wallTime == f.clock.now })
            var value = try #require(try JSONSerialization.jsonObject(with: receipts[i].requestData) as? [String: Any])
            value["operation"] = ["automaticEpisode": ["_0": ["unknown": [:]]]]
            receipts[i] = .init(operationID: receipts[i].operationID, requestData: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), resultData: receipts[i].resultData)
        } else if mode == "profile" {
            let i = try #require(events.firstIndex { $0.kind == M3NativeWire.commitKind && $0.occurredAt == f.clock.now })
            var value = try #require(try JSONSerialization.jsonObject(with: events[i].payload!) as? [String: Any]); value["automaticProfile"] = "unknown"
            events[i] = .init(eventID: events[i].eventID, idempotencyKey: events[i].idempotencyKey, occurredAt: events[i].occurredAt, kind: events[i].kind, payload: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
        } else {
            let i = try #require(receipts.firstIndex { (try? M3NativeWire.decode(M3ActualTransition.self, $0.requestData))?.at == f.clock.now })
            var value = try #require(try JSONSerialization.jsonObject(with: receipts[i].requestData) as? [String: Any])
            if mode == "child" { value["operationID"] = UUID().uuidString }
            else if mode == "window" { value["at"] = f.clock.now.addingTimeInterval(-3).timeIntervalSinceReferenceDate }
            else { var context = value["runtimeContext"] as! [String: Any]; context["expectedPredecessor"] = ["kind": "noOpenActual"]; value["runtimeContext"] = context }
            receipts[i] = .init(operationID: receipts[i].operationID, requestData: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), resultData: receipts[i].resultData)
        }
        let bad = M3NativeReceiptAuthority.changing(s, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: f.clock.read()) {} else { Issue.record("forged reader admitted") }
        try f.record(bad, name: "auto-bad-" + mode)
        try auto.readers(f, "forged-source-" + mode)
    }
    @Test("Recorder stop/source changes retain durable ACK and do not write a stale result", arguments: ["stop", "source", "final-read", "expiry"])
    func callbackFence(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; let source = try base.enroll(f)
        let box = AutomaticCallbackBox(), scheduler = AutomaticScheduler()
        let p = try auto.producer(f, scheduler: scheduler) { claim in
            box.calls += 1
            if mode == "stop" { box.producer?.stop() }
            if mode == "expiry" { f.clock.now.addTimeInterval(20 * 60); f.clock.seconds += 20 * 60 }
            if mode == "source" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()); box.producer?.sourceDidChange() }
            return .init(claimID: claim.claimID, notification: .accepted, companion: .recorded)
        }
        box.producer = p; defer { p.stop() }
        if mode == "final-read" {
            f.owner.holdClockForTesting {
                if box.armed { box.reads += 1 }
                if box.armed && box.reads == 7 { p.stop() }
                return f.clock.read()
            }
        }
        p.reconcile(); try base.at(f, 610); box.armed = true; p.deadlineFired(try #require(p.nextWake))
        let snapshot = try f.repository.loadSnapshot()
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(try M3NativeAskEpisode.claims(snapshot).filter { $0.channel == .started }.count == 1)
        #expect(!snapshot.actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind })
        if mode == "source" { #expect(box.calls == 1 && p.state == .noninteractive) }
        else if mode == "expiry" { #expect(box.calls == 1 && p.state == .ready && M3NativeAskEpisode.current(snapshot)?.kind == .idle) }
        else { #expect(p.state == .stopped && scheduler.activeCount == 0 && box.calls == (mode == "stop" ? 1 : 0)) }
        try auto.readers(f, "callback-" + mode)
    }
    @Test("All recorder results are canonical Auto diagnostics", arguments: ["accepted", "denied", "permissionNotRequested", "failed"])
    func diagnostic(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f)
        let p = try auto.producer(f) { .init(claimID: $0.claimID, notification: M3NativeDeliveryResult.Notification(rawValue: mode)!, companion: .recorded) }
        defer { p.stop() }; p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let s = try f.repository.loadSnapshot(), result = try #require(s.actionEvents.first { $0.kind == M3NativeDeliveryResult.eventKind })
        #expect(try M3NativeWire.decode(M3NativeDeliveryResult.self, result.payload!).notification.rawValue == mode)
        try auto.readers(f, "diagnostic-" + mode)
    }

    @Test("Producer exact lost ACK resumes one wake without old started delivery or new frame")
    func producerRetry() throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f); let box = AutomaticCallbackBox(), scheduler = AutomaticScheduler()
        let p = try auto.producer(f, scheduler: scheduler) { claim in box.calls += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile(); f.repository.failNativeSessionForTesting(.afterCommit); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let command = try #require(f.owner.unacknowledgedCommand), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(p.state == .blocked && box.calls == 0)
        p.retry(); #expect(p.state == .ready && p.nextWake != nil && scheduler.activeCount == 1 && f.owner.unacknowledgedCommand == nil && box.calls == 0)
        p.retry(); #expect(box.calls == 0)
        try f.recordPreservation(before, bytes: bytes, name: "auto-producer-exact-ACK", command: command)
        try auto.readers(f, "producer-exact-ACK")
    }

    @Test("Bound Auto start and its owned started diagnostic use one physical outer save")
    func oneSave() throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f); try base.at(f, 610)
        let counter = AutomaticSaveCount(), url = f.repository.storeURL
        let observer = NotificationCenter.default.addObserver(forName: NSManagedObjectContext.willSaveObjectsNotification, object: nil, queue: nil) { note in
            if let context = note.object as? NSManagedObjectContext, context.persistentStoreCoordinator?.persistentStores.first?.url == url { counter.increment() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let receipt = try #require(try f.owner.reconcileAutomaticEpisode().receipt)
        #expect(counter.value == 1 && receipt.effects.revisionOwners.count == 2)
        let claim = try #require(try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).first { $0.channel == .started })
        #expect(claim.parentOperationID == receipt.operationID && claim.opening?.commitID == receipt.commitID)
        try auto.readers(f, "one-save")
    }

}
private final class AutomaticSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
@MainActor private final class AutomaticCallbackBox { var producer: M3NativeAskProducer?; var calls = 0; var reads = 0; var armed = false }
@MainActor private final class AutoOnce { var used = false }
#endif
