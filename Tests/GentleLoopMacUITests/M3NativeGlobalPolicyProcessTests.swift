#if DEBUG
import Darwin
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

private struct GlobalPolicyProcessEvidence: Codable {
    let phase: String
    let process: String
    let root: M3NativeRootIdentity
    let lineage: UUID
    let session: UUID
    let storeInode: UInt64
    let policy: M3NativeGlobalPolicyState
    let configuration: Data
    let actual: M3ActualInterval?
    let revision: Int
    let receipts: [M3ActionReceipt]
    let startedClaims: Int
    let proof: Bool
    let wake: Bool
}
@Suite("Global policy natural process continuation", .serialized) @MainActor
struct M3NativeGlobalPolicyProcessTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_PROCESS_PHASE"] != nil))
    func naturalProcess() throws {
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_EVIDENCE"]), isDirectory: true)
        let phase = try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_PROCESS_PHASE"])
        if phase == "create" {
            let x = try M3NativeGlobalPolicyTests.Rig(); defer { x.close() }
            try x.policy(.automatic); try x.at(601); _ = try x.f.owner.cleanClose()
            let snapshot = try x.snapshot(), audit = try x.audit()
            try x.f.record(snapshot, name: "global-process-create")
            let inode = try #require(try FileManager.default.attributesOfItem(atPath: x.f.repository.storeURL.path)[.systemFileNumber] as? NSNumber).uint64Value
            let packet = GlobalPolicyProcessEvidence(phase: phase, process: audit.latest.command.process, root: audit.origin.root,
                lineage: audit.origin.lineageID, session: audit.latest.marker.sessionID, storeInode: inode,
                policy: try #require(audit.context.globalPolicy), configuration: snapshot.runtime!.configuration,
                actual: M3NativeAskEpisode.current(snapshot), revision: snapshot.runtime!.sessionRevision,
                receipts: snapshot.actionReceipts, startedClaims: x.deliveries.claims.filter { $0.channel == .started }.count,
                proof: false, wake: false)
            try M3NativeWire.encode(packet).write(to: x.f.scope.directory.appending(path: "global-process-create.json"))
            try Data(x.f.scope.directory.path.utf8).write(to: evidence.appending(path: "process-scope.txt"))
            #expect(packet.startedClaims == 0 && packet.actual == nil)
            print("GLOBAL_PROCESS_CREATE:\(x.f.scope.directory.path):\(getpid())")
            return
        }
        #expect(phase == "recover")
        let directory = URL(fileURLWithPath: String(decoding: try Data(contentsOf: evidence.appending(path: "process-scope.txt")), as: UTF8.self), isDirectory: true)
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", directory.path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let zone = try #require(TimeZone(identifier: "America/Vancouver")), first = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
        let clock = NativeSessionClock(try SelectedDayPlanTime.instant(on: first, minute: 605, in: zone))
        let dataRoot = try #require(scope.isolatedDataRoot)
        let rootAdmission = try #require(try StorageRootAdmission.join(at: dataRoot, role: .application))
        let repository = try M3DataBootstrap.open(dataRootURL: #require(scope.isolatedDataRoot), now: clock.now,
            fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        defer { try? repository.shutdown(); try? rootAdmission.close() }
        let owner = try M3NativeSessionOwner(admission: admission, repository: repository); owner.holdClockForTesting { clock.read() }
        let original = try M3NativeWire.decode(GlobalPolicyProcessEvidence.self, Data(contentsOf: directory.appending(path: "global-process-create.json")))
        let before = try repository.loadSnapshot(), beforeAudit = try #require(try M3NativeReceiptAuthority.audit(before))
        #expect(before.runtime!.configuration == original.configuration && beforeAudit.context.globalPolicy == original.policy)
        #expect(M3NativeRecoveryReader.advice(for: before, at: clock.read()) == .recoveryRequired)
        let life = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let recovery = try owner.receiveLifecycle()
        #expect(recovery.proof != nil && life.queuedFactsForTesting.isEmpty)
        let deliveries = GlobalPolicyDeliveries(), scheduler = GlobalPolicyScheduler()
        let producer = try M3NativeAskProducer.makeGlobalForTesting(repository: repository, owner: owner,
            clock: { clock.read() }, scheduler: scheduler, recorder: { deliveries.claims.append($0); return .init(claimID: $0.claimID, notification: .denied, companion: .recorded) })
        defer { producer.stop() }; try owner.prepareExecutionPolicyForTesting(); producer.reconcile()
        #expect(deliveries.claims.isEmpty && producer.state == .ready && scheduler.activeCount == 1)
        let next = try SelectedDayPlanTime.instant(on: first, minute: 610, in: zone)
        clock.seconds += next.timeIntervalSince(clock.now); clock.now = next; producer.reconcile()
        let snapshot = try repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        let actual = try #require(M3NativeAskEpisode.current(snapshot))
        let inode = try #require(try FileManager.default.attributesOfItem(atPath: repository.storeURL.path)[.systemFileNumber] as? NSNumber).uint64Value
        #expect(audit.latest.command.process != original.process && audit.latest.marker.sessionID != original.session)
        #expect(audit.origin.root == original.root && audit.origin.lineageID == original.lineage && inode == original.storeInode)
        #expect(snapshot.runtime!.configuration == original.configuration && audit.context.globalPolicy == original.policy)
        #expect(snapshot.actionReceipts.filter { original.receipts.map(\.operationID).contains($0.operationID) } == original.receipts)
        #expect(actual.kind == .rest && actual.startedAt == clock.now && actual.plannedOccurrenceID != nil)
        #expect(deliveries.claims.filter { $0.channel == .started }.count == 1 && producer.state == .ready && scheduler.activeCount == 1)
        let packet = GlobalPolicyProcessEvidence(phase: phase, process: audit.latest.command.process, root: audit.origin.root,
            lineage: audit.origin.lineageID, session: audit.latest.marker.sessionID, storeInode: inode,
            policy: try #require(audit.context.globalPolicy), configuration: snapshot.runtime!.configuration,
            actual: actual, revision: snapshot.runtime!.sessionRevision, receipts: snapshot.actionReceipts,
            startedClaims: deliveries.claims.filter { $0.channel == .started }.count,
            proof: try owner.currentPublication().proof != nil, wake: producer.nextWake != nil)
        try M3NativeWire.encode(packet).write(to: directory.appending(path: "global-process-recover.json"))
        try M3NativeWire.encode(snapshot).write(to: directory.appending(path: "native-global-process-recover-snapshot.json"))
        print("GLOBAL_PROCESS_RECOVER:\(directory.path):\(getpid())")
        print("GLOBAL_PACKET:process-recover:\(directory.path)")
    }
}
#endif
