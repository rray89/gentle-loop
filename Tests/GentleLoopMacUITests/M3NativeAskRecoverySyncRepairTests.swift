#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Ask recovery synchronization repair", .serialized) @MainActor
struct M3NativeAskRecoverySyncRepairTests {
    struct Rig {
        let fixture: NativeSessionFixture
        let lifecycle: M3NativeLifecycleSource
        let frontmost: M3NativeFrontmostSource
        let wait: M3ActualInterval
    }
    func at(_ f: NativeSessionFixture, _ minute: Int, second: TimeInterval = 0) throws {
        let now = try SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone).addingTimeInterval(second)
        f.clock.seconds += now.timeIntervalSince(f.clock.now); f.clock.now = now
    }
    func waiting(unavailable: Bool = false) throws -> Rig {
        let f = try NativeSessionFixture(startMinute: 600, plan: false, workdayStart: 540, workdayEnd: 1020)
        let plans = f.planService()
        for day in [f.first, f.second] {
            _ = try plans.save(blocks: [
                .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 610, note: "private repair", startPolicyOverride: .askFirst),
                .init(id: UUID(), kind: .rest, startMinute: 610, endMinute: 620, note: "private repair", startPolicyOverride: .askFirst),
                .init(id: UUID(), kind: .rest, startMinute: 630, endMinute: 660, note: "private repair", startPolicyOverride: .askFirst)
            ], for: day, expectedRevision: 0, within: plans.workday(for: day))
        }
        let store = M3GentleLoopConfigurationStore(repository: f.repository)
        var configuration = try #require(try store.load())
        configuration.protectedApplications = [.init(bundleIdentifier: "com.example.protected", displayName: "private")]
        try store.replaceForReset(configuration); _ = try f.owner.beginProtectedForTesting(mode: .ask)
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        _ = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: "com.example.other"); _ = try f.owner.receiveProtectionSources()
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let pending = try #require(try M3NativeAskEpisode.pending(f.repository.loadSnapshot()))
        try at(f, 611); _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        let producer = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: AutomaticScheduler()) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        producer.reconcile(); try producer.restAction(.extend(token: #require(try producer.askRestControls()).token, seconds: 300)); producer.stop()
        try at(f, 612); try f.reopen()
        let life = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let recovered = try f.owner.receiveLifecycle(), wait = try #require(M3NativeAskEpisode.current(recovered.snapshot))
        #expect(wait.kind == .idle && recovered.proof == nil)
        let front = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: unavailable ? nil : "com.example.other")
        #expect(try synchronization(f))
        return .init(fixture: f, lifecycle: life, frontmost: front, wait: wait)
    }
    func synchronization(_ f: NativeSessionFixture) throws -> Bool {
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        return a.context.recoverySync(in: s, prior: a.latest, origin: a.origin)
    }
    func readers(_ f: NativeSessionFixture, _ name: String) throws {
        try M3NativeAskRestActionsTests().readers(f, "repair-" + name)
        print("REPAIR_SCOPE:\(name):\(f.scope.directory.path)")
    }
    @Test("Qualified gap consumes its fact without replacing Idle; later boundary requires genuine Pending and Start", arguments: [false, true])
    func gap(_ unavailableFirst: Bool) throws {
        let rig = try waiting(unavailable: unavailableFirst), f = rig.fixture; defer { f.close() }
        if unavailableFirst {
            try at(f, 613); let unavailable = try f.owner.receiveProtectionSources()
            #expect(unavailable.proof == nil && M3NativeAskEpisode.current(unavailable.snapshot) == rig.wait)
            #expect(try synchronization(f))
            try readers(f, "unavailable-fact-retained")
        }
        try at(f, 625)
        if unavailableFirst { rig.frontmost.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()) }
        let gap = try f.owner.receiveProtectionSources(), receipt = try #require(gap.receipt)
        #expect(try M3NativeAskEpisode.current(gap.snapshot) == rig.wait && !synchronization(f))
        #expect(receipt.effects.newActuals.isEmpty && receipt.effects.closedActuals.isEmpty && receipt.effects.retiredPoints.isEmpty)
        #expect(receipt.effects.revisionOwners.count == 1 && receipt.effects.children.count == 1)
        print("REPAIR_GAP_ACK:operation=\(receipt.operationID):revision=\(receipt.revision):idle=\(rig.wait.executionID):sync=false")
        try readers(f, "gap-ACK-\(unavailableFirst)")
        let bytes = try f.bytes(); _ = try f.owner.reconcileProtectedRest()
        try f.recordPreservation(gap.snapshot, bytes: bytes, name: "repair-gap-repeat-\(unavailableFirst)")
        try at(f, 630); let later = try f.owner.reconcileProtectedRest()
        let pending = try #require(try M3NativeAskEpisode.pending(later.snapshot))
        #expect(M3NativeAskEpisode.current(later.snapshot) == rig.wait && pending.status == .awaitingDecision)
        #expect(try pending.askFirst?.initialBoundary == f.clock.now && !synchronization(f))
        try readers(f, "later-Pending-\(unavailableFirst)")
        try at(f, 630, second: 1); let start = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        let rest = try #require(M3NativeAskEpisode.current(start.snapshot)), a = try #require(try M3NativeReceiptAuthority.audit(start.snapshot))
        #expect(rest.kind == .rest && rest.plannedOccurrenceID == pending.occurrenceID && rest.executionID != rig.wait.executionID)
        #expect(try a.restNumbers(for: rest.executionID)?.totalSeconds == 0 && !synchronization(f))
        try readers(f, "later-Start-\(unavailableFirst)")
    }
    @Test("Gap fact survives rollback and source rejection; durable ACK consumes it and drains only its exact source prefix", arguments: ["beforeMutation", "afterChild", "beforeSave", "afterCommit", "revoked"])
    func atomic(_ phase: String) throws {
        let rig = try waiting(), f = rig.fixture; defer { f.close() }
        try at(f, 625); let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if phase == "revoked" {
            f.owner.holdClockForTesting { rig.frontmost.revokeForTesting(); return f.clock.read() }
            #expect(throws: (any Error).self) { _ = try f.owner.receiveProtectionSources() }
            f.attachClock(); #expect(try synchronization(f))
            try f.recordPreservation(before, bytes: bytes, name: "repair-gap-source-revoked", command: f.owner.unacknowledgedCommand)
        } else {
            let fault: CoreDataM3DataRepository.NativeSessionFault = phase == "beforeMutation" ? .beforeMutation : phase == "afterChild" ? .afterChild : phase == "beforeSave" ? .beforeSave : .afterCommit
            f.repository.failNativeSessionForTesting(fault)
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.receiveProtectionSources() }
            let command = try #require(f.owner.unacknowledgedCommand)
            #expect(command.frontmostRequest?.facts.count == 1)
            if phase == "afterCommit" {
                let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes()
                #expect(try !synchronization(f))
                try at(f, 626)
                rig.lifecycle.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
                rig.frontmost.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
                let life = try rig.lifecycle.freeze(includeFacts: true), front = try rig.frontmost.freeze(includeFacts: true)
                #expect(front.facts.count == 2)
                let ack = try f.owner.retry(), retained = try rig.frontmost.freeze(includeFacts: true)
                #expect(ack.receipt?.operationID == command.operationID && ack.proof == nil && f.owner.unacknowledgedCommand == nil)
                #expect(retained.facts == Array(front.facts.suffix(1)) && retained.registration == front.registration)
                #expect(try rig.lifecycle.freeze(includeFacts: true) == life && !synchronization(f))
                try f.recordPreservation(committed, bytes: committedBytes, name: "repair-gap-exact-ACK", command: command)
                try M3NativeWire.encode(front).write(to: f.scope.directory.appending(path: "repair-front-before-ACK.json"))
                try M3NativeWire.encode(retained).write(to: f.scope.directory.appending(path: "repair-front-after-ACK.json"))
                try M3NativeWire.encode(life).write(to: f.scope.directory.appending(path: "repair-life-before-ACK.json"))
                try M3NativeWire.encode(rig.lifecycle.freeze(includeFacts: true)).write(to: f.scope.directory.appending(path: "repair-life-after-ACK.json"))
            } else {
                #expect(try synchronization(f))
                try f.recordPreservation(before, bytes: bytes, name: "repair-gap-rollback-" + phase, command: command)
                let ack = try f.owner.retry()
                #expect(try ack.receipt?.operationID == command.operationID && !synchronization(f))
                #expect(try rig.frontmost.freeze(includeFacts: true).facts.isEmpty)
            }
        }
        #expect(M3NativeAskEpisode.current(try f.repository.loadSnapshot()) == rig.wait)
        try readers(f, "atomic-" + phase)
    }
    @Test("Original independently recorded bypass root refuses repaired shared readers", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_ASK_SYNC_REVIEW_PACKET"] != nil))
    func recordedBypass() throws {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_ASK_SYNC_REVIEW_PACKET"])
        let s = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: path)))
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let commits = try s.actionEvents.filter { $0.kind == M3NativeWire.commitKind }.map { try M3NativeWire.decode(M3NativeSessionCommit.self, try #require($0.payload)) }
        let reading = try #require(commits.max { $0.checkpoint.at < $1.checkpoint.at }).command.reading
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Original unauthorized later Rest was accepted") }
        print("REPAIR_RECORDED_BYPASS_REJECTED:\(path)")
    }
}
#endif
