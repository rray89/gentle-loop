#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Auto independent review repairs", .serialized) @MainActor
struct M3NativeAutomaticReviewRepairTests {
    let base = M3NativeAskEpisodeTests(), auto = M3NativeAutomaticTests()
    func fixture(_ mode: String = "current") throws -> NativeSessionFixture {
        try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)], start: mode == "nil" ? 530 : mode == "gap" ? 614 : 600)
    }
    @Test("First current, gap and nil Auto entry durably enrolls without restarting or recording", arguments: ["current", "gap", "nil"])
    func entry(_ mode: String) throws {
        let f = try fixture(mode); defer { f.close() }; _ = try base.enroll(f)
        let before = try f.repository.loadSnapshot(); var callbacks = 0
        let p = try auto.producer(f) { claim in callbacks += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded) }; defer { p.stop() }
        #expect(try p.state == .blocked && p.nextWake == nil && p.countdownValue() == nil)
        #expect(try f.repository.loadSnapshot() == before)
        let counter = RepairSaveCount(), url = f.repository.storeURL
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { notification in
            guard let c = notification.object as? NSManagedObjectContext, c.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }; counter.increment()
        }
        p.reconcile(); NotificationCenter.default.removeObserver(observer)
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s)), ack = try #require(p.lastReceipt)
        #expect(p.state == .ready && p.nextWake != nil && counter.value == 1 && callbacks == 0)
        #expect(a.latest.automaticProfile == M3NativeAutomaticEpisode.profile && a.latest.askProfile == nil)
        #expect(s.runtime?.sessionRevision == before.runtime!.sessionRevision + 1 && s.actualIntervals == before.actualIntervals && s.lifecycleIntervals == before.lifecycleIntervals)
        #expect(s.runtime?.configuration == before.runtime?.configuration && ack.effects.revisionOwners == [ack.operationID])
        #expect(ack.effects.children.isEmpty && ack.effects.newActuals.isEmpty && ack.effects.closedActuals.isEmpty && ack.effects.automatic?.events.isEmpty == true && ack.effects.automatic?.openings.isEmpty == true)
        let bytes = try f.bytes(); f.clock.now.addTimeInterval(1); f.clock.seconds += 1; p.reconcile(); _ = try p.countdownValue()
        #expect(counter.value == 1 && p.lastReceipt == nil)
        try f.recordPreservation(s, bytes: bytes, name: "auto-repair-refresh-" + mode)
        try auto.readers(f, "repair-entry-" + mode)
    }
    @Test("Enrolled first entry refuses legacy and Ask before any reminder or boundary", arguments: ["legacy", "ask"])
    func bypass(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; _ = try base.enroll(f); let p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(); try base.at(f, 601)
        #expect(throws: M3NativeSessionError.unsupportedMutation) {
            if mode == "legacy" { _ = try f.owner.transitionActual(.manualRest) } else { _ = try f.owner.reconcileAskEpisode() }
        }
        let c = try #require(f.owner.unacknowledgedCommand)
        try f.recordPreservation(before, bytes: bytes, name: "auto-repair-bypass-" + mode, command: c)
        try auto.readers(f, "repair-bypass-" + mode)
    }
    @Test("First enrolled proof rejects saved E without waiting for its retained wake", arguments: [610, 612])
    func proof(_ minute: Int) throws {
        let f = try fixture(); defer { f.close() }; _ = try base.enroll(f)
        let old = try #require(try f.owner.currentPublication().proof), p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let s = try f.repository.loadSnapshot(), bytes = try f.bytes(), fresh = try #require(try f.owner.currentPublication().proof)
        #expect(try !old.admits(snapshot: s, storeURL: f.repository.storeURL))
        try base.at(f, minute)
        #expect(try !fresh.admits(snapshot: s, storeURL: f.repository.storeURL))
        #expect((try? f.owner.currentPublication())?.proof == nil)
        try f.recordPreservation(s, bytes: bytes, name: "auto-repair-proof-\(minute)")
        try auto.readers(f, "repair-proof-\(minute)")
    }
    @Test("Enrollment rollback keeps original bytes and immutable IDs before exact ACK", arguments: ["mutation", "root", "save"])
    func rollback(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; _ = try base.enroll(f)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(mode == "mutation" ? .beforeMutation : mode == "root" ? .afterChild : .beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileAutomaticEpisode() }
        let c = try #require(f.owner.unacknowledgedCommand), a = try #require(try M3NativeReceiptAuthority.audit(before))
        let expected = try M3NativeReceiptAuthority.derive(c, origin: a.origin, before: before, prior: a.latest)
        #expect(expected.receipt.effects.children.isEmpty && expected.receipt.effects.revisionOwners == [c.operationID])
        try f.recordPreservation(before, bytes: bytes, name: "auto-repair-enrollment-" + mode, command: c)
        let ack = try #require(try f.owner.retry().receipt)
        #expect(ack == expected.receipt && ack.operationID == c.operationID && f.owner.unacknowledgedCommand == nil)
        #expect(try f.repository.loadSnapshot().actualIntervals == before.actualIntervals)
        try auto.readers(f, "repair-rollback-" + mode)
    }
    @Test("Lost enrollment ACK replays exact bytes without a new root or started effect")
    func lostACK() throws {
        let f = try fixture(); defer { f.close() }; _ = try base.enroll(f); var calls = 0
        let p = try auto.producer(f) { claim in calls += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded) }; defer { p.stop() }
        f.repository.failNativeSessionForTesting(.afterCommit); p.reconcile()
        let c = try #require(f.owner.unacknowledgedCommand), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let a = try #require(try M3NativeReceiptAuthority.audit(before)), exact = try #require(a.receipts[c.operationID])
        #expect(p.state == .blocked && a.latest.automaticProfile == M3NativeAutomaticEpisode.profile)
        p.retry(); #expect(p.state == .ready && f.owner.unacknowledgedCommand == nil && calls == 0)
        #expect(try exact.effects.children.isEmpty && M3NativeAskEpisode.claims(before).isEmpty)
        try f.recordPreservation(before, bytes: bytes, name: "auto-repair-enrollment-ACK", command: c)
        try auto.readers(f, "repair-ACK")
    }
    /// K14 A: the lifecycle source stops admitting at the final owner read of
    /// a first Auto enrollment (a lock fact arrives). The owner refuses before
    /// it reserves a command (`invalidAuthority`), the order `307d1f5` set
    /// and `incrementFence`/`completionFence` pin. No packet, no save, the
    /// snapshot and file bytes unchanged, no Auto profile, no new claim, and
    /// the lock fact stays queued. After the source recovers (the lock and an
    /// unlock are received), one ordinary enrollment succeeds. Owner only: the
    /// recorder-callback count belongs to the producer test (`entry`).
    @Test("First enrollment checks retained source at final clock even with nil Actual", arguments: ["current", "nil"])
    func enrollmentSource(_ mode: String) throws {
        let f = try fixture(mode); defer { f.close() }; let source = try base.enroll(f)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), box = RepairClockBox()
        let claims = try M3NativeAskEpisode.claims(before).count, facts = source.queuedFactsForTesting.count
        f.owner.holdClockForTesting {
            if !box.used { box.used = true; source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
            return f.clock.read()
        }
        let counter = RepairSaveCount(), url = f.repository.storeURL
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { notification in
            guard let c = notification.object as? NSManagedObjectContext, c.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }; counter.increment()
        }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.reconcileAutomaticEpisode() }
        NotificationCenter.default.removeObserver(observer)
        let s = try f.repository.loadSnapshot(), queued = source.queuedFactsForTesting
        #expect(box.used && f.owner.unacknowledgedCommand == nil && counter.value == 0, "\(mode): packet \(f.owner.unacknowledgedCommand != nil), saves \(counter.value)")
        #expect(try s == before && f.bytes() == bytes, "\(mode): the refused enrollment changed durable state")
        #expect(try M3NativeReceiptAuthority.audit(s)?.latest.automaticProfile == nil && M3NativeAskEpisode.claims(s).count == claims, "\(mode): profile or claim recorded")
        #expect(queued.count == facts + 1 && queued.last?.added == [.locked], "\(mode): the lock fact was not kept (\(queued.count) queued)")
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.retry() }
        try f.recordPreservation(before, bytes: bytes, name: "auto-repair-enrollment-source-" + mode)
        try f.record(before, name: "auto-repair-enrollment-source-" + mode)
        // The source recovers: the kept lock fact, then an unlock a second
        // later, are received. Then one ordinary enrollment.
        f.attachClock(); _ = try f.owner.receiveLifecycle()
        f.clock.now.addTimeInterval(1); f.clock.seconds += 1
        source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read()); _ = try f.owner.receiveLifecycle()
        let ready = try f.repository.loadSnapshot()
        let enrolled = try f.owner.reconcileAutomaticEpisode()
        let e = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(e)), ack = try #require(enrolled.receipt)
        #expect(f.owner.unacknowledgedCommand == nil && source.queuedFactsForTesting.isEmpty && a.latest.lifecycleState?.mode == .interactive, "\(mode): not recovered")
        #expect(a.latest.automaticProfile == M3NativeAutomaticEpisode.profile && a.latest.askProfile == nil && ack.effects.revisionOwners == [ack.operationID], "\(mode): enrollment after recovery")
        #expect(try M3NativeAskEpisode.claims(e).count == claims && e.actualIntervals == ready.actualIntervals, "\(mode): enrollment recorded a claim or an Actual")
        try auto.readers(f, "repair-enrollment-source-recovered-" + mode)
    }
    @Test("Profile-only enrollment remains sticky through genuine same-store baseline reopen")
    func reopen() throws {
        let f = try fixture(); defer { f.close() }; _ = try base.enroll(f); let p = try auto.producer(f); p.reconcile(); p.stop()
        let old = try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())); try base.at(f, 601); try f.reopen()
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        let s = try f.repository.loadSnapshot(), next = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(next.origin.root == old.origin.root && next.origin.lineageID == old.origin.lineageID && next.latest.marker.sessionID != old.latest.marker.sessionID)
        #expect(try next.latest.automaticProfile == M3NativeAutomaticEpisode.profile && M3NativeAskEpisode.claims(s).isEmpty)
        let p2 = try auto.producer(f); defer { p2.stop() }; let bytes = try f.bytes(); p2.reconcile()
        try f.recordPreservation(s, bytes: bytes, name: "auto-repair-reopen-refresh")
        try auto.readers(f, "repair-reopen")
    }
    @Test("Observation reserves owner through final read and keeps source stop and early controls", arguments: ["manual", "source", "stop", "ordinary"])
    func observation(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let source = try base.enroll(f); let p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        try base.at(f, 610); p.deadlineFired(try #require(p.nextWake)); try base.at(f, 619, second: 56); p.reconcile()
        #expect(try p.countdownValue()?.secondsRemaining == 4)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), box = RepairClockBox()
        f.owner.holdClockForTesting {
            if !box.used {
                box.used = true
                if mode == "manual" {
                    do { _ = try f.owner.automaticManual(.manualRest); box.mutated = true }
                    catch { box.error = error as? M3NativeSessionError }
                }
                if mode == "source" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
                if mode == "stop" { p.stop() }
            }
            return f.clock.read()
        }
        let value = try? p.countdownValue()
        if mode == "manual" { #expect(!box.mutated && box.error == .unsupportedMutation && value?.secondsRemaining == 4) }
        if mode == "source" || mode == "stop" { #expect(value == nil) }
        if mode == "ordinary" { #expect(value?.secondsRemaining == 4) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "auto-repair-observation-" + mode)
        try auto.readers(f, "repair-observation-" + mode)
        if mode == "manual" {
            f.owner.holdClockForTesting { f.clock.read() }; try p.manual(.manualRest)
            let early = try f.repository.loadSnapshot(), earlyBytes = try f.bytes()
            #expect(try p.countdownValue() == nil && p.nextWake?.at == (try SelectedDayPlanTime.instant(on: f.first, minute: 640, in: f.zone)))
            try base.at(f, 620); p.reconcile()
            try f.recordPreservation(early, bytes: earlyBytes, name: "auto-repair-observation-early-T")
            try auto.readers(f, "repair-observation-early-T")
        }
    }
    @Test("Profile-only enrollment survives a different naturally exited process without replay")
    func processEnrollment() throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope(), bundle = try #require(Bundle(for: RepairPrivateBundle.self).executableURL)
        func run(_ mode: String) throws -> [String: Any] {
            let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
                "--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeAutomaticProcessEntry/run"
            ], environment: ["GL_NATIVE_AUTO_SCOPE": scope.directory.path, "GL_NATIVE_AUTO_MODE": mode], log: scope.directory.appending(path: "auto-process-\(mode).log"))
            try #require(child.join()); #expect(child.status == 0)
            return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: scope.directory.appending(path: "auto-process-\(mode).json"))) as? [String: Any])
        }
        let old = try run("enrollment"), next = try run("recover")
        #expect(old["process"] as? String != next["process"] as? String && old["sessionID"] as? String != next["sessionID"] as? String)
        #expect(old["lineageID"] as? String == next["lineageID"] as? String && old["inode"] as? UInt64 == next["inode"] as? UInt64)
        #expect((old["root"] as? NSDictionary) == (next["root"] as? NSDictionary))
        #expect(old["profile"] as? String == M3NativeAutomaticEpisode.profile && next["profile"] as? String == M3NativeAutomaticEpisode.profile)
        #expect(old["callbackCount"] as? Int == 0 && next["callbackCount"] as? Int == 0 && next["classification"] as? String == "unknown")
        let hashes = try #require(old["receiptHashes"] as? [String: String]), recovered = try #require(next["receiptHashes"] as? [String: String])
        #expect(hashes.allSatisfy { recovered[$0.key] == $0.value })
        #expect((old["claimIDs"] as? [String]) == (next["claimIDs"] as? [String]))
        let first = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: scope.directory.appending(path: "auto-process-enrollment-snapshot.json")))
        let a = try #require(try M3NativeReceiptAuthority.audit(first)), ack = try #require(a.receipts[a.latest.command.operationID])
        #expect(ack.effects.children.isEmpty && ack.effects.revisionOwners == [ack.operationID] && ack.effects.newActuals.isEmpty)
        print("NATIVE_AUTO_PROCESS_EVIDENCE:enrollment:\(scope.directory.path)")
    }
    @Test("Enrollment profile and root revision ownership remain strict across readers", arguments: ["profile", "owner"])
    func tamper(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; _ = try base.enroll(f); let p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let s = try f.repository.loadSnapshot(); var events = s.actionEvents; var receipts = s.actionReceipts
        if mode == "profile" {
            // The newest commit by ordinal: events of one instant carry no order of their own.
            let i = try #require(events.indices.filter { events[$0].kind == M3NativeWire.commitKind }
                .max { try! M3NativeWire.decode(M3NativeSessionCommit.self, events[$0].payload!).ordinal < M3NativeWire.decode(M3NativeSessionCommit.self, events[$1].payload!).ordinal }); var v = try #require(try JSONSerialization.jsonObject(with: events[i].payload!) as? [String: Any]); v.removeValue(forKey: "automaticProfile")
            let e = events[i]; events[i] = .init(eventID: e.eventID, idempotencyKey: e.idempotencyKey, occurredAt: e.occurredAt, kind: e.kind, payload: try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]))
        } else {
            let i = try #require(receipts.firstIndex { $0.operationID == p.lastReceipt?.operationID }); let r = receipts[i]
            var v = try #require(try JSONSerialization.jsonObject(with: r.resultData) as? [String: Any]); var effect = try #require(v["effects"] as? [String: Any]); effect["revisionOwners"] = []; v["effects"] = effect
            receipts[i] = .init(operationID: r.operationID, requestData: r.requestData, resultData: try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]))
        }
        let bad = M3NativeReceiptAuthority.changing(s, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: f.clock.read()) {} else { Issue.record("Forged enrollment accepted") }
        try f.record(bad, name: "auto-bad-enrollment-" + mode); try auto.readers(f, "repair-tamper-source-" + mode)
    }
}
private final class RepairSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
}
private final class RepairPrivateBundle: NSObject {}
@MainActor private final class RepairClockBox { var used = false; var mutated = false; var error: M3NativeSessionError? }
#endif
