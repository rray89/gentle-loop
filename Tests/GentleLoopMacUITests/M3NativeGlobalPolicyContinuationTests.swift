#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Global policy generation, recovery and child fences", .serialized) @MainActor
struct M3NativeGlobalPolicyContinuationTests {
    typealias Rig = M3NativeGlobalPolicyTests.Rig
    typealias Block = M3NativeGlobalPolicyTests.Block

    @Test("Toggling fences countdown, reminders, cancelled handles and stale claim results", arguments: ["focus", "idle"])
    func fences(_ kind: String) async throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: kind == "idle" ? 600 : 609), .init(kind: .rest, start: 610, end: 630)])
        defer { x.close() }; try x.policy(.automatic)
        let initial = try x.snapshot(), initialAudit = try x.audit()
        let token = try #require(try M3NativeAskEpisode.reminder(initial, audit: initialAudit, at: x.f.clock.now, generation: 1))
        try x.at(609, second: 57); x.producer.reconcile()
        let oldWake = try #require(x.producer.nextWake), handle = try #require(x.scheduler.handles.last)
        let countdown = try #require(try x.producer.countdownValue())
        let oldClaim = try #require(x.deliveries.claims.last)
        try x.policy(.askFirst)
        let before = try x.snapshot(), bytes = try x.f.bytes(), freshWake = x.producer.nextWake
        #expect(countdown.occurrence.startsAt == token.startsAt && handle.cancelled)
        #expect(try x.producer.countdownValue() == nil)
        x.producer.deadlineFired(oldWake); await handle.fire()
        #expect(x.producer.nextWake == freshWake && x.scheduler.activeCount == 1)
        try x.f.recordPreservation(before, bytes: bytes, name: "global-stale-wake-" + kind)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try x.f.owner.claimHeadsUp(token) }
        #expect(x.f.owner.unacknowledgedCommand == nil)
        let stale = try x.f.owner.recordDeliveryResult(.init(claimID: oldClaim.claimID, notification: .accepted, companion: .recorded))
        #expect(stale.receipt == nil && x.f.owner.unacknowledgedCommand == nil)
        try x.f.recordPreservation(before, bytes: bytes, name: "global-stale-result-" + kind)
        x.producer.reconcile(); try x.at(610); x.producer.reconcile()
        #expect(try x.pending().status == .awaitingDecision && x.deliveries.claims.filter { $0.channel == .started }.isEmpty)
        try x.readers("fences-" + kind)
    }

    @Test("Stop and reentrant callbacks cannot restore acceptance or keep returned handles", arguments: ["reading", "schedule", "record"])
    func stop(_ phase: String) throws {
        let x = try Rig(); defer { x.close() }
        if phase == "reading" {
            let change = try x.draft(.automatic), before = try x.snapshot(), bytes = try x.f.bytes()
            x.f.owner.holdClockForTesting { x.producer.stop(); return x.f.clock.read() }
            #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.producer.changeExecutionPolicy(change) }
            x.f.attachClock(); #expect(x.f.owner.unacknowledgedCommand == nil)
            try x.f.recordPreservation(before, bytes: bytes, name: "global-stop-reading")
        } else if phase == "schedule" {
            x.scheduler.onSchedule = { _ in x.producer.stop() }
            _ = try x.policy(.automatic)
            #expect(try x.audit().context.globalPolicy?.mode == .automatic)
        } else {
            try x.policy(.automatic)
            x.deliveries.onRecord = { _ in
                #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try x.producer.changeExecutionPolicy(x.draft(.askFirst)) }
                x.producer.sourceDidChange(); x.producer.stop()
            }
            try x.at(610); x.producer.reconcile()
            #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .rest)
            #expect(x.deliveries.claims.filter { $0.channel == .started }.count == 1)
            #expect(try x.snapshot().actionEvents.filter { $0.kind == M3NativeDeliveryResult.eventKind && $0.payload.flatMap { try? M3NativeWire.decode(M3NativeDeliveryResult.self, $0) }?.claimID == x.deliveries.claims.last?.claimID }.isEmpty)
        }
        #expect(x.producer.state == .stopped && x.producer.nextWake == nil && x.scheduler.activeCount == 0)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.f.owner.currentPublication() }
        try x.readers("stop-" + phase)
    }

    @Test("Pre-save revocation retains frozen packet; durable ACK survives stop without authority", arguments: ["life", "stop-after-save", "past-H-ACK"])
    func revocation(_ phase: String) throws {
        let x = try Rig(); defer { x.close() }
        let before = try x.snapshot(), bytes = try x.f.bytes()
        x.f.repository.failNativeSessionForTesting(phase == "stop-after-save" || phase == "past-H-ACK" ? .afterCommit : .beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.policy(.automatic) }
        let command = try #require(x.f.owner.unacknowledgedCommand)
        if phase == "stop-after-save" || phase == "past-H-ACK" {
            let committed = try x.snapshot(), committedBytes = try x.f.bytes()
            if phase == "stop-after-save" { x.producer.stop(); x.life.revokeForTesting() }
            else {
                let next = try x.audit().origin.coverage.endsAt.addingTimeInterval(1)
                x.f.clock.seconds += next.timeIntervalSince(x.f.clock.now); x.f.clock.now = next
                x.life.emitForTesting(interactivity: .unproved, reading: x.f.clock.read())
            }
            let queued = x.life.queuedFactsForTesting
            let ack = try x.f.owner.retry(); #expect(ack.receipt?.operationID == command.operationID && ack.proof == nil)
            #expect(x.life.queuedFactsForTesting == queued)
            if phase == "past-H-ACK" { #expect(ack.coverageExhausted) }
            try x.f.recordPreservation(committed, bytes: committedBytes, name: "global-durable-ACK-" + phase, command: command)
        } else {
            x.life.revokeForTesting()
            #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.f.owner.retry() }
            #expect(x.f.owner.unacknowledgedCommand == command)
            try x.f.recordPreservation(before, bytes: bytes, name: "global-revoked-" + phase, command: command)
        }
        #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0)
        try x.readers("revoked-" + phase)
    }

    @Test("New global Pending closure and Rest extension children each roll back before one save", arguments: ["D2", "extension"])
    func childRollback(_ variant: String) throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630), .init(kind: .rest, start: 630, end: 650), .init(kind: .focus, start: 660, end: 680)])
        defer { x.close() }
        if variant == "D2" { try x.at(610); x.producer.reconcile(); try x.policy(.automatic); try x.at(630) }
        else { try x.policy(.automatic); try x.at(610); x.producer.reconcile() }
        let before = try x.snapshot(), bytes = try x.f.bytes(), audit = try x.audit()
        x.f.repository.failNativeSessionForTesting(.beforeMutation)
        if variant == "D2" { x.producer.reconcile(); #expect(x.producer.state == .blocked) }
        else { let token = try #require(try x.producer.askRestControls()).token
            #expect(throws: M3NativeSessionError.injectedFailure) { try x.producer.restAction(.extend(token: token, seconds: 60)) }
        }
        let command = try #require(x.f.owner.unacknowledgedCommand)
        let d = try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
        if variant == "D2" { #expect(d.receipt.effects.globalEpisode?.pendingCloses?.count == 1) }
        else { #expect(try d.extensionRecord() != nil) }
        for step in try #require(d.batch).steps {
            x.f.repository.failNativeSessionForTesting(.afterOwnedChild(step.operationID))
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.f.owner.retry() }
            try x.f.recordPreservation(before, bytes: bytes, name: "global-child-" + variant + "-" + step.operationID.uuidString, command: command)
        }
        x.f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.f.owner.retry() }
        let committed = try x.snapshot(), committedBytes = try x.f.bytes(), ack = try x.f.owner.retry()
        #expect(ack.receipt == d.receipt)
        for event in d.receipt.effects.runtimeEvents where event.kind == M3NativeDeliveryClaim.eventKind {
            var callback = false
            #expect(try x.f.owner.dispatchForRecording(event.eventID) { _ in callback = true } == false)
            #expect(!callback)
        }
        try x.f.recordPreservation(committed, bytes: committedBytes, name: "global-child-ACK-" + variant, command: command)
        try x.readers("child-rollback-" + variant)
    }
}
#endif
