#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Auto natural process exit", .serialized) @MainActor
struct M3NativeAutomaticProcessTests {
    @Test("Automatic and early manual survive genuine process handoff without replay delivery", arguments: ["automatic", "early"])
    func reopen(_ writer: String) throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        let bundle = try #require(Bundle(for: NativeAutomaticBundle.self).executableURL)
        func run(_ mode: String) throws -> NativeAutomaticProcessEvidence {
            let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
                "--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeAutomaticProcessEntry/run"
            ], environment: ["GL_NATIVE_AUTO_SCOPE": scope.directory.path, "GL_NATIVE_AUTO_MODE": mode], log: scope.directory.appending(path: "auto-process-\(mode).log"))
            try #require(child.join()); let output = try child.capturedOutput(), errors = try child.capturedErrors()
            #expect(child.status == 0, "\(String(decoding: output, as: UTF8.self)) \(String(decoding: errors, as: UTF8.self))")
            return try M3NativeWire.decode(NativeAutomaticProcessEvidence.self, Data(contentsOf: scope.directory.appending(path: "auto-process-\(mode).json")))
        }
        let old = try run(writer), next = try run("recover")
        #expect(old.process != next.process && old.sessionID != next.sessionID)
        #expect(old.root == next.root && old.lineageID == next.lineageID && old.inode == next.inode)
        #expect(next.profile == M3NativeAutomaticEpisode.profile && next.callbackCount == 0)
        #expect(old.claimIDs == next.claimIDs && old.openings.allSatisfy { next.openings[$0.key] == $0.value })
        #expect(old.receiptHashes.allSatisfy { next.receiptHashes[$0.key] == $0.value })
        #expect(next.classification == "unknown")
        #expect(writer == "automatic" ? old.callbackCount == 1 : old.callbackCount == 0)
        print("NATIVE_AUTO_PROCESS_EVIDENCE:\(writer):\(scope.directory.path)")
    }
}
private final class NativeAutomaticBundle: NSObject {}
private struct NativeAutomaticProcessEvidence: Codable {
    let process: String; let sessionID: UUID; let root: M3NativeRootIdentity; let lineageID: UUID
    let inode: UInt64; let profile: String?; let classification: String?
    let claimIDs: [UUID]; let callbackCount: Int; let receiptHashes: [String: String]
    let openings: [String: String]
}
@Suite("Native Auto private natural-exit helper", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_AUTO_SCOPE"] != nil)) @MainActor
struct NativeAutomaticProcessEntry {
    @Test func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_AUTO_SCOPE"], let mode = env["GL_NATIVE_AUTO_MODE"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot), date = SelectedDayPlanDate(year: 2027, month: 2, day: 11), zone = TimeZone(identifier: "America/Vancouver")!
        let start = try SelectedDayPlanTime.instant(on: date, minute: mode == "recover" ? 621 : 600, in: zone)
        let rootAdmission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: start, fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        defer { try? repository.shutdown(); try? rootAdmission.close() }
        if mode != "recover" {
            let authored = start.addingTimeInterval(-3 * 86400)
            try NativeSessionFixture.seed(repository, first: date, zone: zone, authoredAt: authored, plan: false, workdayStart: 540, workdayEnd: 1020)
            let service = NativeSessionFixture.service(repository, zone: zone, authoredAt: authored)
            for day in [date, try WorkdayCalendar.day(after: date)] {
                _ = try service.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 610, note: "private auto helper", startPolicyOverride: .automatic),
                    .init(id: UUID(), kind: .rest, startMinute: 620, endMinute: 640, note: "private auto helper", startPolicyOverride: .automatic)], for: day, expectedRevision: 0, within: service.workday(for: day))
            }
        }
        let clock = NativeSessionClock(start), owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        owner.holdClockForTesting { clock.read() }
        if mode != "recover" { _ = try owner.beginOrRecover() }
        _ = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try owner.receiveLifecycle()
        var callbacks = 0
        if mode != "recover" {
            let p = try M3NativeAskProducer.makeAutomaticForTesting(repository: repository, owner: owner, clock: { clock.read() }, scheduler: AutomaticScheduler()) { claim in
                callbacks += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
            defer { p.stop() }; p.reconcile()
            if mode != "enrollment" {
            clock.now.addTimeInterval(600); clock.seconds += 600; p.deadlineFired(try #require(p.nextWake))
            clock.now.addTimeInterval(mode == "early" ? 596 : 600); clock.seconds += mode == "early" ? 596 : 600
            if mode == "early" { try p.manual(.manualRest) } else { p.deadlineFired(try #require(p.nextWake)) }
            }
            #expect(p.state == .ready)
        }
        let snapshot = try repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let claims = try M3NativeAskEpisode.claims(snapshot)
        if mode == "recover" { for claim in claims { #expect(try !owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }) } }
        try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        let attrs = try FileManager.default.attributesOfItem(atPath: repository.storeURL.path)
        let evidence = NativeAutomaticProcessEvidence(process: audit.latest.command.process, sessionID: audit.latest.marker.sessionID,
            root: audit.origin.root, lineageID: audit.origin.lineageID, inode: (attrs[.systemFileNumber] as! NSNumber).uint64Value,
            profile: audit.latest.automaticProfile, classification: snapshot.actualIntervals.first { $0.kind == .unknown }?.kind.rawValue,
            claimIDs: claims.map(\.claimID), callbackCount: callbacks,
            receiptHashes: try Dictionary(uniqueKeysWithValues: snapshot.actionReceipts.map { ($0.operationID.uuidString, try M3NativeWire.digest($0)) }),
            openings: try Dictionary(uniqueKeysWithValues: audit.validatedOpenings.map { ($0.key.uuidString, try M3NativeWire.digest($0.value)) }))
        try M3NativeWire.encode(evidence).write(to: scope.directory.appending(path: "auto-process-\(mode).json"))
        try M3NativeWire.encode(snapshot).write(to: scope.directory.appending(path: "auto-process-\(mode)-snapshot.json"))
        print("NATIVE_AUTO_HELPER_NATURAL_EXIT:\(mode):\(audit.latest.command.process)")
    }
}
#endif
