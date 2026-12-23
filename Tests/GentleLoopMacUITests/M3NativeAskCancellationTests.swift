#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native Ask cancellation", .serialized) @MainActor
struct M3NativeAskCancellationTests {
    let base = M3NativeAskEpisodeTests()
    private func make(_ f: NativeSessionFixture, _ scheduler: CancellationAskScheduler) throws -> M3NativeAskProducer {
        try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { claim in
                Issue.record("Cancellation/gap check emitted a recorder effect")
                return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
    }
    @Test("Final qualification stop stays terminal even if qualification then fails", arguments: ["valid", "invalid"])
    func finalRead(_ mode: String) throws {
        let f = try base.fixture(base.chain + [.init(kind: .focus, start: 680, end: 700)])
        defer { f.close() }; _ = try base.enroll(f)
        let scheduler = CancellationAskScheduler(), p = try make(f, scheduler); defer { p.stop() }
        p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), old = try #require(p.nextWake)
        let clock = CancellationClockState()
        f.owner.holdClockForTesting {
            clock.reads += 1
            if clock.reads == 3 { p.stop(); clock.didStop = true }
            let reading = f.clock.read()
            if mode == "invalid", clock.didStop {
                return .init(wallTime: reading.wallTime, continuousTime: .init(scopeID: UUID(), seconds: reading.continuousTime.seconds))
            }
            return reading
        }
        try base.at(f, 670); p.deadlineFired(old)
        #expect(clock.reads == 3 && clock.didStop)
        #expect(p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
        p.deadlineFired(old); p.reconcile(); p.retry(); p.sourceDidChange()
        #expect(p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.currentPublication() }
        try f.recordPreservation(before, bytes: bytes, name: "cancellation-final-read-" + mode)
        try base.readers(f, name: "cancellation-final-read-" + mode)
    }
    @Test("Synchronous scheduler stop cancels returned or detached handles on both install paths", arguments: [
        "ordinary", "gap", "cancel-return", "cancel-existing"
    ])
    func schedulerStop(_ mode: String) throws {
        let f = try base.fixture(base.chain + [.init(kind: .focus, start: 680, end: 700)])
        defer { f.close() }; _ = try base.enroll(f)
        let scheduler = CancellationAskScheduler(), p = try make(f, scheduler); defer { p.stop() }
        if mode != "ordinary" {
            p.reconcile()
            if mode != "cancel-existing" {
                try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
            }
        }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if mode == "cancel-existing" {
            scheduler.handles.last?.onCancel = { p.stop() }
            try base.at(f, 601); p.reconcile()
        } else {
            scheduler.onSchedule = { handle in
                if mode == "cancel-return" { handle.onCancel = { p.stop() }; handle.cancel() }
                else { p.stop() }
            }
            if mode == "ordinary" { p.reconcile() }
            else { try base.at(f, 670); p.deadlineFired(try #require(p.nextWake)) }
        }
        #expect(p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
        let allCancelled = scheduler.handles.allSatisfy { $0.cancelled }
        #expect(allCancelled)
        p.reconcile(); #expect(p.state == .stopped && scheduler.activeCount == 0)
        try f.recordPreservation(before, bytes: bytes, name: "cancellation-scheduler-" + mode)
        try base.readers(f, name: "cancellation-scheduler-" + mode)
    }
    @Test("Normal missed-gap control keeps one wake and progresses at current D or tracking", arguments: ["D", "tracking"])
    func control(_ mode: String) throws {
        let f = try base.fixture(base.chain + (mode == "D" ? [.init(kind: .focus, start: 680, end: 700)] : []))
        defer { f.close() }; _ = try base.enroll(f)
        let scheduler = CancellationAskScheduler(), p = try make(f, scheduler); defer { p.stop() }
        p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        try base.at(f, 670); p.deadlineFired(try #require(p.nextWake))
        let token = try #require(p.nextWake)
        #expect(p.state == .ready && token.kind == .structural && scheduler.activeCount == 1)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.currentPublication() }
        try f.recordPreservation(before, bytes: bytes, name: "cancellation-control-gap-" + mode)
        try base.at(f, mode == "D" ? 680 : 1020); p.deadlineFired(token)
        #expect(try base.pending(f).status == .closed && p.state == .ready && scheduler.activeCount == 1)
        let final = try f.repository.loadSnapshot()
        if mode == "D" { #expect(M3NativeAskEpisode.current(final)?.startedAt == f.clock.now) }
        else { #expect(final.runtime?.activeExecutionID == nil) }
        try base.readers(f, name: "cancellation-control-" + mode)
    }
    @Test("Owned handle stop refuses due retry, lifecycle and each Pending action before new work", arguments: [
        "due-retry", "lifecycle", "start", "skip", "hide", "live-start", "live-skip", "live-hide"
    ])
    func ownedDueWork(_ mode: String) throws {
        let f = try base.fixture(base.chain); defer { f.close() }; _ = try base.enroll(f)
        let scheduler = CancellationAskScheduler(), calls = StopControlState()
        let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { claim in
                calls.effects += 1
                return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
        defer { p.stop() }; p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let token = M3NativePendingToken(try base.pending(f)), old = try #require(p.nextWake)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(try M3NativeAskEpisode.claims(before).isEmpty)
        let live = mode.hasPrefix("live-")
        if !live { scheduler.handles.last?.onCancel = { p.stop() } }
        try base.at(f, live ? 611 : 615)
        if live {
            try p.action(mode == "live-start" ? .start(token) : mode == "live-skip" ? .skip(token) : .hide(token))
        } else if mode == "due-retry" { p.deadlineFired(old) }
        else if mode == "lifecycle" { p.sourceDidChange() }
        else {
            #expect(throws: M3NativeSessionError.unsupportedMutation) {
                try p.action(mode == "start" ? .start(token) : mode == "skip" ? .skip(token) : .hide(token))
            }
        }
        if live {
            #expect(p.state == .ready && p.nextWake != nil && scheduler.activeCount == 1)
            #expect(try base.pending(f).status == (mode == "live-hide" ? .awaitingDecision : .closed))
            #expect(calls.effects == 0 && f.owner.unacknowledgedCommand == nil)
            try base.readers(f, name: "stop-control-owned-" + mode)
            return
        }
        #expect(p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
        #expect(calls.effects == 0 && f.owner.unacknowledgedCommand == nil)
        #expect(try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).isEmpty)
        p.deadlineFired(old); p.retry(); p.reconcile(); p.sourceDidChange()
        #expect(calls.effects == 0 && p.state == .stopped)
        try f.recordPreservation(before, bytes: bytes, name: "stop-control-owned-" + mode)
        try base.readers(f, name: "stop-control-owned-" + mode)
    }
    @Test("Each producer clock stop prevents a due heads-up write; live control records once", arguments: [0, 1, 2, 3, 4])
    func producerClockStop(_ stopAt: Int) throws {
        let f = try base.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f)
        let scheduler = CancellationAskScheduler(), calls = StopControlState()
        var p: M3NativeAskProducer!
        p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: {
                if calls.armed {
                    calls.reads += 1
                    if calls.reads == stopAt { p.stop(); calls.didStop = true }
                }
                return f.clock.read()
            }, scheduler: scheduler) { claim in
                calls.effects += 1
                return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
        defer { p.stop() }; p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let old = try #require(p.nextWake); #expect(old.kind == .headsUp)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        calls.armed = true; try base.at(f, 615); p.deadlineFired(old)
        let after = try f.repository.loadSnapshot()
        if stopAt == 0 {
            #expect(calls.effects == 1 && p.state == .ready && scheduler.activeCount == 1)
            #expect(try M3NativeAskEpisode.claims(after).count == 1)
            #expect(after.actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind })
        } else {
            #expect(calls.didStop && calls.reads == stopAt)
            #expect(calls.effects == 0 && p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
            #expect(try M3NativeAskEpisode.claims(after).isEmpty)
            try f.recordPreservation(before, bytes: bytes, name: "stop-control-producer-clock-\(stopAt)")
        }
        try base.readers(f, name: "stop-control-producer-clock-\(stopAt)")
    }
    @Test("Stop after an in-flight ACK or during final dispatch suppresses later effects without rollback", arguments: [
        "publication", "dispatch-entry", "dispatch-final", "recorder", "live"
    ])
    func committedClaimStop(_ mode: String) throws {
        let f = try base.fixture(base.chain); defer { f.close() }; _ = try base.enroll(f)
        let scheduler = CancellationAskScheduler(), calls = StopControlState()
        var p: M3NativeAskProducer!
        p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { claim in
                calls.effects += 1
                if mode == "recorder" { p.stop(); calls.didStop = true }
                return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
        defer { p.stop() }; p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let before = try f.repository.loadSnapshot()
        let stopAt = mode == "publication" ? 2 : mode == "dispatch-entry" ? 3 : mode == "dispatch-final" ? 7 : 0
        f.owner.holdClockForTesting {
            calls.reads += 1
            if calls.reads == 2 {
                // The transaction was already ACKed before this qualification.
                calls.snapshot = try? f.repository.loadSnapshot(); calls.bytes = try? f.bytes()
            }
            if calls.reads == stopAt { p.stop(); calls.didStop = true }
            return f.clock.read()
        }
        try base.at(f, 615); p.deadlineFired(try #require(p.nextWake))
        let acked = try #require(calls.snapshot), ackBytes = try #require(calls.bytes)
        let after = try f.repository.loadSnapshot(), claim = try #require(try M3NativeAskEpisode.claims(acked).first)
        #expect(try M3NativeAskEpisode.claims(after).map(\.claimID) == [claim.claimID])
        #expect(f.owner.unacknowledgedCommand == nil && acked.runtime?.sessionRevision == ((before.runtime?.sessionRevision ?? 0) + 2))
        if mode == "live" {
            #expect(calls.effects == 1 && p.state == .ready && scheduler.activeCount == 1)
            #expect(after.actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind })
        } else {
            #expect(calls.didStop && p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
            #expect(calls.effects == (mode == "recorder" ? 1 : 0))
            #expect(!after.actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind })
            #expect(p.lastReceipt?.commitID == (try M3NativeReceiptAuthority.audit(acked))?.latest.command.frameID)
            if mode == "publication" { #expect(calls.reads == 2) }
            else if mode == "dispatch-entry" { #expect(calls.reads == stopAt) }
            else { #expect(calls.reads == 7) }
            p.retry(); p.reconcile(); p.sourceDidChange()
            #expect(calls.effects == (mode == "recorder" ? 1 : 0))
            try f.recordPreservation(acked, bytes: ackBytes, name: "stop-control-after-ACK-" + mode)
        }
        print("ASK_STOP_CONTROL:\(mode):ownerReads=\(calls.reads):effects=\(calls.effects):claim=\(claim.claimID):priorRevision=\(String(describing: before.runtime?.sessionRevision)):ackedRevision=\(String(describing: acked.runtime?.sessionRevision)):afterRevision=\(String(describing: after.runtime?.sessionRevision))")
        try base.readers(f, name: "stop-control-after-ACK-" + mode)
    }
}
@MainActor private final class CancellationClockState { var reads = 0; var didStop = false }
@MainActor private final class CancellationAskScheduler: RuntimeWakeScheduling {
    final class Handle: RuntimeWakeCancellation {
        var cancelled = false
        var onCancel: (() -> Void)?
        func cancel() { guard !cancelled else { return }; cancelled = true; onCancel?() }
    }
    var handles: [Handle] = []
    var onSchedule: ((Handle) -> Void)?
    var activeCount: Int { handles.filter { !$0.cancelled }.count }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let handle = Handle(); handles.append(handle); onSchedule?(handle); return handle
    }
}
@MainActor private final class StopControlState {
    var armed = false; var reads = 0; var effects = 0; var didStop = false
    var snapshot: M3DataSnapshot?; var bytes: [String: String]?
}
#endif
