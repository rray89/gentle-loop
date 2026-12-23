#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Ask Rest extension natural process handoff", .serialized) @MainActor
struct M3NativeAskRestProcessTests {
    @Test("Same-store distinct natural processes preserve extension authority without resuming it")
    func reopen() throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope(), bundle = try #require(Bundle(for: NativeAskRestProcessBundle.self).executableURL)
        func run(_ mode: String) throws -> NativeAskRestProcessEvidence {
            let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: ["--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeAskRestExtensionProcessEntry/run"], environment: ["GL_NATIVE_ASK_REST_SCOPE": scope.directory.path, "GL_NATIVE_ASK_REST_MODE": mode], log: scope.directory.appending(path: "ask-rest-process-\(mode).log"))
            try #require(child.join()); let out = try child.capturedOutput(), errors = try child.capturedErrors()
            #expect(child.status == 0, "\(String(decoding: out, as: UTF8.self)) \(String(decoding: errors, as: UTF8.self))")
            return try M3NativeWire.decode(NativeAskRestProcessEvidence.self, Data(contentsOf: scope.directory.appending(path: "ask-rest-process-\(mode).json")))
        }
        let old = try run("writer"), next = try run("recover")
        #expect(old.process != next.process && old.sessionID != next.sessionID && old.executionID != next.executionID)
        #expect(old.root == next.root && old.lineageID == next.lineageID && old.inode == next.inode)
        #expect(old.totalSeconds == 360 && next.totalSeconds == 0 && next.classification == "unknown")
        #expect(next.callbackCount == 0 && old.callbackCount == 0 && old.occurrenceID == next.occurrenceID)
        #expect(next.oldNumbers == old.currentNumbers && old.receiptHashes.allSatisfy { next.receiptHashes[$0.key] == $0.value })
        print("NATIVE_ASK_REST_PROCESS_EVIDENCE:\(scope.directory.path)")
    }
}
private final class NativeAskRestProcessBundle: NSObject {}
private struct NativeAskRestProcessEvidence: Codable {
    let process: String; let sessionID: UUID; let root: M3NativeRootIdentity; let lineageID: UUID; let inode: UInt64
    let executionID: UUID; let occurrenceID: UUID?; let totalSeconds: Int; let classification: String?; let callbackCount: Int
    let currentNumbers: String; let oldNumbers: String?; let receiptHashes: [String: String]
}
@Suite("Private native Ask Rest extension natural-exit entry", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_ASK_REST_SCOPE"] != nil)) @MainActor
struct NativeAskRestExtensionProcessEntry {
    @Test func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_ASK_REST_SCOPE"], let mode = env["GL_NATIVE_ASK_REST_MODE"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot), date = SelectedDayPlanDate(year: 2027, month: 2, day: 11), zone = TimeZone(identifier: "America/Vancouver")!
        let now = try SelectedDayPlanTime.instant(on: date, minute: mode == "writer" ? 599 : 602, in: zone)
        let rootAdmission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        defer { try? repository.shutdown(); try? rootAdmission.close() }
        if mode == "writer" {
            let authored = now.addingTimeInterval(-3 * 86400)
            try NativeSessionFixture.seed(repository, first: date, zone: zone, authoredAt: authored, plan: false, workdayStart: 540, workdayEnd: 1020)
            let plans = NativeSessionFixture.service(repository, zone: zone, authoredAt: authored)
            for day in [date, try WorkdayCalendar.day(after: date)] { _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "private Ask helper", startPolicyOverride: .askFirst), .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 610, note: "private Ask helper", startPolicyOverride: .askFirst), .init(id: UUID(), kind: .focus, startMinute: 610, endMinute: 650, note: "private extension helper", startPolicyOverride: .askFirst)], for: day, expectedRevision: 0, within: plans.workday(for: day)) }
        }
        let clock = NativeSessionClock(now), owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        owner.holdClockForTesting { clock.read() }
        if mode == "writer" { _ = try owner.beginOrRecover() }
        _ = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try owner.receiveLifecycle()
        if mode == "writer" {
            clock.now.addTimeInterval(60); clock.seconds += 60; _ = try owner.reconcileAskEpisode()
            let pending = try #require(try M3NativeAskEpisode.pending(repository.loadSnapshot()))
            clock.now.addTimeInterval(60); clock.seconds += 60; _ = try owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        }
        var callbacks = 0
        let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: repository, owner: owner, clock: { clock.read() }, scheduler: AutomaticScheduler()) { claim in callbacks += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile()
        if mode == "writer" { try p.restAction(.extend(token: #require(try p.askRestControls()).token, seconds: 60)); try p.restAction(.extend(token: #require(try p.askRestControls()).token, seconds: 300)) }
        let s = try repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s)), current = try #require(M3NativeAskEpisode.current(s)), numbers = try #require(try a.restNumbers(for: current.executionID))
        let old = s.actualIntervals.first { $0.kind == .rest && $0.executionID != current.executionID && a.context.progress($0.executionID) != nil }?.executionID ?? a.retiredPoints.keys.first { a.context.progress($0) != nil }
        let oldNumbers = try old.flatMap { try a.restNumbers(for: $0) }
        #expect(p.state == .ready && current.kind == .rest)
        try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        for claim in try M3NativeAskEpisode.claims(s) { #expect(try !owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }) }
        let attrs = try FileManager.default.attributesOfItem(atPath: repository.storeURL.path)
        let evidence = NativeAskRestProcessEvidence(process: a.latest.command.process, sessionID: a.latest.marker.sessionID, root: a.origin.root, lineageID: a.origin.lineageID,
            inode: (attrs[.systemFileNumber] as! NSNumber).uint64Value, executionID: current.executionID, occurrenceID: current.plannedOccurrenceID,
            totalSeconds: numbers.totalSeconds, classification: s.actualIntervals.first { $0.kind == .unknown }?.kind.rawValue, callbackCount: callbacks,
            currentNumbers: try M3NativeWire.digest(NativeAskRestProcessNumbers(numbers)), oldNumbers: try oldNumbers.map { try M3NativeWire.digest(NativeAskRestProcessNumbers($0)) },
            receiptHashes: try Dictionary(uniqueKeysWithValues: s.actionReceipts.map { ($0.operationID.uuidString, try M3NativeWire.digest($0)) }))
        try M3NativeWire.encode(evidence).write(to: scope.directory.appending(path: "ask-rest-process-\(mode).json"))
        try M3NativeWire.encode(s).write(to: scope.directory.appending(path: "ask-rest-process-\(mode)-snapshot.json"))
        print("NATIVE_ASK_REST_HELPER_NATURAL_EXIT:\(mode):\(a.latest.command.process)")
    }
}
private struct NativeAskRestProcessNumbers: Codable {
    let executionID: UUID; let baseEndAt: Date; let totalSeconds: Int; let effectiveEndAt: Date
    init(_ n: M3NativeRestNumbers) { executionID = n.executionID; baseEndAt = n.baseEndAt; totalSeconds = n.totalSeconds; effectiveEndAt = n.effectiveEndAt }
}
#endif
