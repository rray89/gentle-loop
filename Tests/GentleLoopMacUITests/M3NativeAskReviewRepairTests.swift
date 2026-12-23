#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native Ask review repairs", .serialized) @MainActor
struct M3NativeAskReviewRepairTests {
    let base = M3NativeAskEpisodeTests()
    private func producer(_ f: NativeSessionFixture, scheduler: RepairAskScheduler) throws -> M3NativeAskProducer {
        try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { claim in
                .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
    }

    @Test("Adjacent ordinary closure keeps saved end and current opening with exact policy", arguments: [
        "rest-focus-0", "rest-focus-7", "focus-focus-0", "focus-focus-7",
        "rest-rest-0", "rest-rest-7", "focus-rest-0", "focus-rest-7"
    ])
    func adjacent(_ mode: String) throws {
        let bits = mode.split(separator: "-"), from: SelectedDayPlanBlockKind = bits[0] == "rest" ? .rest : .focus
        let to: SelectedDayPlanBlockKind = bits[1] == "rest" ? .rest : .focus
        let f = try base.fixture([.init(kind: from, start: 540, end: 610), .init(kind: to, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f)
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        let end = try #require(try f.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == old.plannedOccurrenceID }).endsAt
        try base.at(f, 610, second: Double(bits[2])!)
        let p = try f.owner.reconcileAskEpisode()
        if from == .focus && to == .rest {
            #expect(p.snapshot.runtime?.activeExecutionID == old.executionID)
            #expect(try base.pending(f).askFirst?.continuingFocusExecutionID == old.executionID)
        } else {
            #expect(p.snapshot.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == end)
            #expect(M3NativeAskEpisode.current(p.snapshot)?.startedAt == f.clock.now)
            #expect(M3NativeAskEpisode.current(p.snapshot)?.executionID != old.executionID)
            #expect(try M3NativeAskEpisode.pending(p.snapshot) == nil)
            #expect((p.lightConfirmation != nil) == (from == to))
            let closedChild = try #require(p.receipt?.effects.children.first)
            let c = try M3NativeWire.decode(M3NativeScheduledEnd.self, closedChild.requestData)
            #expect(c.expected.executionID == old.executionID && c.at == end)
        }
        try base.readers(f, name: "repair-adjacent-" + mode)
    }

    @Test("Incompatible checkpoint replay refuses while the real frozen command and bytes remain intact")
    func incompatibleCheckpoint() throws {
        let f = try base.fixture([.init(kind: .rest, start: 540, end: 610), .init(kind: .focus, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let audit = try #require(try M3NativeReceiptAuthority.audit(before))
        try base.at(f, 610, second: 7)
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileAskEpisode() }
        let c = try #require(f.owner.unacknowledgedCommand)
        // A contradictory checkpoint is a value-only negative, never an
        // installed/canonical state. The genuine writer cannot attest it.
        var json = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(audit.latest)) as? [String: Any])
        var checkpoint = try #require(json["checkpoint"] as? [String: Any])
        checkpoint["at"] = f.clock.now.timeIntervalSinceReferenceDate; json["checkpoint"] = checkpoint
        let negative = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        let prior = try M3NativeWire.decode(M3NativeSessionCommit.self, negative)
        #expect(throws: M3NativeSessionError.clockBeforeEvidence) {
            _ = try M3NativeAskEpisode.derive(.reconcile, command: c, origin: audit.origin, before: before, prior: prior)
        }
        try negative.write(to: f.scope.directory.appending(path: "repair-value-only-incompatible-prior.json"))
        #expect(f.owner.unacknowledgedCommand == c)
        try f.recordPreservation(before, bytes: bytes, name: "repair-prior-checkpoint", command: c)
    }

    @Test("Corrected adjacent close and opening retain atomic rollback and exact ACK IDs", arguments: [
        "beforeMutation", "afterChild", "beforeSave", "afterCommit"
    ])
    func adjacentFault(_ phase: String) throws {
        let f = try base.fixture([.init(kind: .rest, start: 540, end: 610), .init(kind: .focus, start: 610, end: 630)])
        defer { f.close() }; _ = try base.enroll(f)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), old = try #require(M3NativeAskEpisode.current(before))
        let end = try #require(before.plannedOccurrences.first { $0.occurrenceID == old.plannedOccurrenceID }).endsAt
        try base.at(f, 610, second: 7)
        f.repository.failNativeSessionForTesting(phase == "beforeMutation" ? .beforeMutation : phase == "afterChild" ? .afterChild : phase == "beforeSave" ? .beforeSave : .afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileAskEpisode() }
        let c = try #require(f.owner.unacknowledgedCommand)
        if phase != "afterCommit" { try f.recordPreservation(before, bytes: bytes, name: "repair-adjacent-fault-" + phase, command: c) }
        let ack = try f.owner.retry()
        #expect(ack.receipt?.operationID == c.operationID)
        #expect(ack.snapshot.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == end)
        #expect(M3NativeAskEpisode.current(ack.snapshot)?.startedAt == f.clock.now)
        try base.readers(f, name: "repair-adjacent-fault-" + phase)
    }

    @Test("Final coherent admission suppresses E, T, clock and source crossings without consuming a second effect", arguments: [
        "retry-before", "retry-E", "heads-before", "heads-T", "retry-scope", "retry-source"
    ])
    func dispatch(_ mode: String) throws {
        let heads = mode.hasPrefix("heads"), f = try base.fixture(heads
            ? [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)] : base.chain)
        defer { f.close() }; let source = try base.enroll(f)
        let clockState = RepairClockState()
        f.owner.holdClockForTesting {
            guard clockState.armed else { return f.clock.read() }
            clockState.reads += 1
            if clockState.reads == 5 {
                if mode == "retry-E" || mode == "heads-T" {
                    let minute = heads ? 620 : 630
                    let next = try! SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone)
                    f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next
                }
                if mode == "retry-source" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
            }
            let reading = f.clock.read()
            if mode == "retry-scope", clockState.reads >= 5 {
                return .init(wallTime: reading.wallTime, continuousTime: .init(scopeID: UUID(), seconds: reading.continuousTime.seconds))
            }
            return reading
        }
        try base.at(f, 610); _ = try f.owner.reconcileAskEpisode(); try base.at(f, 615)
        let ack: M3NativeSessionOwner.Publication
        if heads {
            let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
            ack = try f.owner.claimHeadsUp(#require(try M3NativeAskEpisode.reminder(s, audit: a, at: f.clock.now, generation: 1)))
        } else { ack = try f.owner.reconcileAskEpisode() }
        let claim = try #require(try M3NativeAskEpisode.claims(ack.snapshot).first)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(); clockState.armed = true
        var callbacks = 0
        let delivered = try f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }
        #expect(clockState.reads == 5)
        #expect(delivered == mode.hasSuffix("before"))
        #expect(callbacks == (mode.hasSuffix("before") ? 1 : 0))
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        try f.recordPreservation(before, bytes: bytes, name: "repair-dispatch-" + mode)
        #expect(try !f.repository.loadSnapshot().actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind })
        try base.readers(f, name: "repair-dispatch-" + mode)
    }

    @Test("Real producer progresses after Idle expiry or Skip with canonical frontier and original Idle", arguments: [
        "expiry-gap", "skip-gap", "expiry-adjacent", "skip-adjacent", "expiry-last", "skip-last",
        "expiry-nil", "skip-nil", "expiry-automatic", "skip-automatic"
    ])
    func idle(_ mode: String) throws {
        let last = mode.hasSuffix("last"), adjacent = mode.hasSuffix("adjacent"), nextAt = adjacent ? 620 : 640
        var blocks: [M3NativeAskEpisodeTests.Block] = [.init(kind: .focus, start: 610, end: 620)]
        if !last { blocks.append(.init(kind: .focus, start: nextAt, end: 660,
            policy: mode.hasSuffix("nil") ? nil : mode.hasSuffix("automatic") ? .automatic : .askFirst)) }
        let f = try base.fixture(blocks); defer { f.close() }; _ = try base.enroll(f)
        let idleID = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot())).executionID
        let scheduler = RepairAskScheduler(), p = try producer(f, scheduler: scheduler); defer { p.stop() }
        p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let offered = try base.pending(f)
        if mode.hasPrefix("skip") { try base.at(f, 611); try p.action(.skip(.init(offered))) }
        else { try base.at(f, 620); p.deadlineFired(try #require(p.nextWake)) }
        var s = try f.repository.loadSnapshot()
        let oldClosed = try M3PendingPayload.all(in: s.actionEvents).map(\.1).last { $0.generationID == offered.generationID }
        #expect(oldClosed?.status == .closed && s.runtime?.activeExecutionID == idleID)
        #expect(p.state == .ready && scheduler.activeCount == 1)
        #expect(try M3NativeAskEpisode.normalIsCurrent(s, at: f.clock.now))
        #expect(try f.owner.currentPublication().proof != nil)
        let audit = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(try M3NativeAskEpisode.structuralEdge(s, audit: audit, at: f.clock.now) == M3NativeAskEpisode.executionBoundary(s))
        if mode.hasSuffix("nil") || mode.hasSuffix("automatic") {
            let before = s, bytes = try f.bytes()
            try base.at(f, nextAt); p.deadlineFired(try #require(p.nextWake))
            #expect(p.state == .blocked && p.nextWake == nil && scheduler.activeCount == 0)
            let c = try #require(f.owner.unacknowledgedCommand)
            try base.at(f, nextAt + 1); p.retry()
            #expect(f.owner.unacknowledgedCommand == c)
            try f.recordPreservation(before, bytes: bytes, name: "repair-idle-unsupported-" + mode, command: c)
        } else if last {
            let w = try #require(M3NativeAskEpisode.current(s)?.workdaySnapshot)
            #expect(p.nextWake?.at == w.endsAt)
            try base.at(f, 1020); p.deadlineFired(try #require(p.nextWake))
            s = try f.repository.loadSnapshot()
            #expect(s.actualIntervals.first { $0.executionID == idleID }?.endedAt == w.endsAt)
            #expect(s.runtime?.activeExecutionID == nil)
        } else {
            if f.clock.now < (try SelectedDayPlanTime.instant(on: f.first, minute: nextAt, in: f.zone)) {
                try base.at(f, nextAt); p.deadlineFired(try #require(p.nextWake))
            }
            let next = try base.pending(f)
            #expect(next.generationID != offered.generationID && next.status == .awaitingDecision)
            #expect(next.revision > offered.revision && scheduler.activeCount == 1 && p.state == .ready)
            #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == idleID)
        }
        try base.readers(f, name: "repair-idle-" + mode)
    }

    @Test("Missed entire Focus retains only sealed future reconciliation then enters current D or closes", arguments: [
        "later", "tracking", "finite", "past-nil", "past-automatic", "future-nil", "future-automatic", "source", "scope"
    ])
    func missed(_ mode: String) throws {
        let pastPolicy: SelectedDayPlanStartPolicy? = mode == "past-nil" ? nil : mode == "past-automatic" ? .automatic : .askFirst
        var blocks: [M3NativeAskEpisodeTests.Block] = [
            .init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630),
            .init(kind: .focus, start: 640, end: 660, policy: pastPolicy)]
        if mode != "tracking" && mode != "finite" { blocks.append(.init(kind: .focus, start: 680, end: 700,
            policy: mode == "future-nil" ? nil : mode == "future-automatic" ? .automatic : .askFirst)) }
        let f = try base.fixture(blocks); defer { f.close() }; let source = try base.enroll(f)
        let scheduler = RepairAskScheduler(), p = try producer(f, scheduler: scheduler); defer { p.stop() }
        p.reconcile(); try base.at(f, 610); p.deadlineFired(try #require(p.nextWake))
        let offered = try base.pending(f), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let id = try #require(before.runtime?.activeExecutionID)
        try base.at(f, 670)
        if mode == "source" { source.revokeForTesting() }
        if mode == "scope" { f.owner.holdClockForTesting { .init(wallTime: f.clock.now, continuousTime: .init(scopeID: UUID(), seconds: f.clock.seconds)) } }
        p.deadlineFired(try #require(p.nextWake))
        let s = try f.repository.loadSnapshot()
        #expect(try base.pending(f) == offered && s.runtime?.activeExecutionID == id)
        #expect(s.actualIntervals.allSatisfy { $0.plannedOccurrenceID != s.plannedOccurrences.first { $0.startsAt == (try? SelectedDayPlanTime.instant(on: f.first, minute: 640, in: f.zone)) }?.occurrenceID })
        #expect(try M3NativeAskEpisode.claims(s).isEmpty)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.currentPublication() }
        try f.recordPreservation(before, bytes: bytes, name: "repair-missed-gap-" + mode, command: f.owner.unacknowledgedCommand)
        if mode.contains("nil") || mode.contains("automatic") || mode == "source" || mode == "scope" {
            #expect(p.state == .blocked && p.nextWake == nil && scheduler.activeCount == 0)
            if mode.hasPrefix("future") {
                try base.at(f, 680); p.reconcile()
                let c = try #require(f.owner.unacknowledgedCommand)
                try f.recordPreservation(before, bytes: bytes, name: "repair-missed-unsupported-entry-" + mode, command: c)
            }
        } else {
            let wake = try #require(p.nextWake)
            #expect(p.state == .ready && wake.kind == .structural && wake.at > f.clock.now && scheduler.activeCount == 1)
            if mode == "later" { try base.at(f, 680) }
            else if mode == "finite" {
                let a = try #require(try M3NativeReceiptAuthority.audit(s))
                f.clock.seconds += a.origin.coverage.endsAt.timeIntervalSince(f.clock.now); f.clock.now = a.origin.coverage.endsAt
            } else { try base.at(f, 1020) }
            p.deadlineFired(wake)
            let final = try f.repository.loadSnapshot()
            #expect(try base.pending(f).status == .closed)
            #expect(final.actualIntervals.first { $0.executionID == id }?.endedAt != nil)
            if mode == "later" {
                #expect(M3NativeAskEpisode.current(final)?.startedAt == f.clock.now)
                #expect(M3NativeAskEpisode.current(final)?.kind == .focus)
                #expect(try f.owner.currentPublication().proof != nil && p.state == .ready)
            } else { #expect(final.runtime?.activeExecutionID == nil) }
            if mode == "finite" { #expect(p.state == .needsCoverage && p.nextWake == nil) }
        }
        try base.readers(f, name: "repair-missed-" + mode)
    }
}

@MainActor private final class RepairClockState { var armed = false; var reads = 0 }

@MainActor private final class RepairAskScheduler: RuntimeWakeScheduling {
    final class Cancellation: RuntimeWakeCancellation { var cancelled = false; func cancel() { cancelled = true } }
    var cancellations: [Cancellation] = []
    var activeCount: Int { cancellations.filter { !$0.cancelled }.count }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let c = Cancellation(); cancellations.append(c); return c
    }
}
#endif
