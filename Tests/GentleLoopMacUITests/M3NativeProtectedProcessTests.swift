#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native protected natural process handoff", .serialized) @MainActor
struct M3NativeProtectedProcessTests {
    @Test func reopen() throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        let bundle = try #require(Bundle(for: NativeProtectedProcessBundle.self).executableURL)
        func run(_ mode: String) throws -> NativeProtectedProcessEvidence {
            let process = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]),
                arguments: ["--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeProtectedProcessEntry/run"],
                environment: ["GL_NATIVE_PROTECTED_SCOPE": scope.directory.path, "GL_NATIVE_PROTECTED_MODE": mode],
                log: scope.directory.appending(path: "protected-process-\(mode).log"))
            try #require(process.join()); #expect(process.status == 0)
            _ = try process.capturedOutput()
            let output = String(decoding: try process.capturedErrors(), as: UTF8.self)
            #expect(output.contains("NATIVE_PROTECTED_HELPER_NATURAL_EXIT:\(mode):"))
            return try M3NativeWire.decode(NativeProtectedProcessEvidence.self,
                Data(contentsOf: scope.directory.appending(path: "protected-process-\(mode).json")))
        }
        let old = try run("writer"), next = try run("recover")
        #expect(old.process != next.process && old.sessionID != next.sessionID && old.executionID != next.executionID)
        #expect(old.root == next.root && old.lineageID == next.lineageID && old.inode == next.inode)
        #expect(old.callbacks == 0 && next.callbacks == 0 && next.sourceWait && next.unknownGap)
        #expect(old.receiptHashes.allSatisfy { next.receiptHashes[$0.key] == $0.value })
        print("NATIVE_PROTECTED_PROCESS_EVIDENCE:\(scope.directory.path)")
    }
}
private final class NativeProtectedProcessBundle: NSObject {}
private struct NativeProtectedProcessEvidence: Codable {
    let process: String; let sessionID: UUID; let executionID: UUID
    let root: M3NativeRootIdentity; let lineageID: UUID; let inode: UInt64
    let callbacks: Int; let sourceWait: Bool; let unknownGap: Bool
    let receiptHashes: [String: String]
}
@Suite("Private protected natural-exit entry", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_PROTECTED_SCOPE"] != nil)) @MainActor
struct NativeProtectedProcessEntry {
    @Test func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_PROTECTED_SCOPE"], let mode = env["GL_NATIVE_PROTECTED_MODE"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot), date = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
        let zone = TimeZone(identifier: "America/Vancouver")!
        let now = try SelectedDayPlanTime.instant(on: date, minute: mode == "writer" ? 600 : 611, in: zone).addingTimeInterval(mode == "writer" ? 0 : 10)
        let rootAdmission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        defer { try? repository.shutdown(); try? rootAdmission.close() }
        if mode == "writer" {
            let authored = now.addingTimeInterval(-3 * 86400)
            try NativeSessionFixture.seed(repository, first: date, zone: zone, authoredAt: authored, plan: false, workdayStart: 540, workdayEnd: 1020)
            let plans = NativeSessionFixture.service(repository, zone: zone, authoredAt: authored)
            for day in [date, try WorkdayCalendar.day(after: date)] {
                _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 610, note: "private protection helper", startPolicyOverride: .automatic),
                    .init(id: UUID(), kind: .rest, startMinute: 610, endMinute: 630, note: "private protection helper", startPolicyOverride: .automatic)],
                    for: day, expectedRevision: 0, within: plans.workday(for: day))
            }
            let store = M3GentleLoopConfigurationStore(repository: repository)
            var configuration = try #require(try store.load())
            configuration.protectedApplications = [.init(bundleIdentifier: "com.example.protected", displayName: "Private helper")]
            try store.replaceForReset(configuration)
        }
        let clock = NativeSessionClock(now), owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        owner.holdClockForTesting { clock.read() }
        if mode == "writer" { _ = try owner.beginProtectedForTesting(mode: .automatic) }
        _ = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let lifecycle = try owner.receiveLifecycle()
        let sourceWait = lifecycle.proof == nil && lifecycle.receipt?.effects.protectedRest?.state.waiting == true
        let source = try owner.makeFrontmostSourceForTesting(bundleIdentifier: mode == "writer" ? "com.example.protected" : "com.example.other")
        _ = try owner.receiveProtectionSources()
        if mode == "writer" {
            clock.seconds += 600; clock.now = now.addingTimeInterval(600); _ = try owner.reconcileProtectedRest()
            clock.seconds += 60; clock.now = clock.now.addingTimeInterval(60)
            source.emitForTesting(bundleIdentifier: "com.example.other", reading: clock.read()); _ = try owner.receiveProtectionSources()
            clock.seconds += 2; clock.now = clock.now.addingTimeInterval(2); _ = try owner.reconcileProtectedRest()
        } else {
            #expect(try M3NativeAskEpisode.current(repository.loadSnapshot())?.kind == .idle)
            clock.seconds += 5; clock.now = clock.now.addingTimeInterval(5); _ = try owner.reconcileProtectedRest()
            #expect(try M3NativeAskEpisode.current(repository.loadSnapshot())?.kind == .rest)
        }
        let snapshot = try repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        var callbacks = 0
        for claim in try M3NativeAskEpisode.claims(snapshot) where claim.parentOperationID != audit.latest.command.operationID {
            #expect(try !owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        }
        try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        let attributes = try FileManager.default.attributesOfItem(atPath: repository.storeURL.path)
        let evidence = NativeProtectedProcessEvidence(process: audit.latest.command.process, sessionID: audit.latest.marker.sessionID,
            executionID: try #require(snapshot.runtime?.activeExecutionID), root: audit.origin.root, lineageID: audit.origin.lineageID,
            inode: (attributes[.systemFileNumber] as! NSNumber).uint64Value, callbacks: callbacks, sourceWait: sourceWait,
            unknownGap: snapshot.actualIntervals.contains { $0.kind == .unknown },
            receiptHashes: try Dictionary(uniqueKeysWithValues: snapshot.actionReceipts.map { ($0.operationID.uuidString, try M3NativeWire.digest($0)) }))
        try M3NativeWire.encode(evidence).write(to: scope.directory.appending(path: "protected-process-\(mode).json"))
        try M3NativeWire.encode(snapshot).write(to: scope.directory.appending(path: "protected-process-\(mode)-snapshot.json"))
        print("NATIVE_PROTECTED_HELPER_NATURAL_EXIT:\(mode):\(audit.latest.command.process)")
    }
}
#endif
