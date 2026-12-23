#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Protected settings natural process handoff", .serialized) @MainActor
struct M3NativeProtectedSettingsProcessTests {
    @Test("Same root/inode natural reopen reconstructs latest list, sticky empty latch and subsequent Rest", arguments: ["selected", "empty"])
    func reopen(_ scenario: String) throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope(), bundle = try #require(Bundle(for: NativeSettingsProcessBundle.self).executableURL)
        func run(_ mode: String) throws -> NativeSettingsProcessEvidence {
            let logURL = scope.directory.appending(path: "settings-process-\(mode).log")
            _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let log = try FileHandle(forWritingTo: logURL)
            defer { try? log.close() }
            let child = Process(), finished = DispatchSemaphore(value: 0)
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeProtectedSettingsProcessEntry/run"]
            var environment = ProcessInfo.processInfo.environment
            environment["GL_NATIVE_SETTINGS_SCOPE"] = scope.directory.path
            environment["GL_NATIVE_SETTINGS_MODE"] = mode
            environment["GL_NATIVE_SETTINGS_SCENARIO"] = scenario
            child.environment = environment; child.standardOutput = log; child.standardError = log
            child.terminationHandler = { _ in finished.signal() }
            try child.run()
            // Observe natural exit only. A timeout preserves the private
            // fixture and does not stop or signal the helper process.
            try #require(finished.wait(timeout: .now() + 60) == .success, "Natural settings helper did not finish; fixture retained")
            try log.synchronize()
            let output = try Data(contentsOf: logURL)
            #expect(child.terminationStatus == 0, "\(String(decoding: output, as: UTF8.self))")
            return try M3NativeWire.decode(NativeSettingsProcessEvidence.self, Data(contentsOf: scope.directory.appending(path: "settings-process-\(mode).json")))
        }
        let old = try run("writer"), next = try run("recover")
        #expect(old.root == next.root && old.inode == next.inode && old.lineageID == next.lineageID)
        #expect(old.process != next.process && old.sessionID != next.sessionID && old.sourceIncarnation != next.sourceIncarnation)
        #expect(old.settingsGeneration == next.settingsGeneration && old.configurationDigest == next.configurationDigest && old.selectedIDs == next.selectedIDs)
        #expect(old.receiptHashes.allSatisfy { next.receiptHashes[$0.key] == $0.value })
        #expect(next.recoveryWait && next.freshClock && next.latestListBehavior && next.oldClaimsResent == 0)
        if scenario == "empty" { #expect(next.selectedIDs.isEmpty && next.freshRunAtRecovery) }
        else { #expect(next.selectedIDs == ["com.example.new"] && next.subsequentRestDelayed) }
        print("SETTINGS_PROCESS_PACKET:\(scenario):\(scope.directory.path)")
    }
}
private final class NativeSettingsProcessBundle: NSObject {}
private struct NativeSettingsProcessEvidence: Codable {
    let root: M3NativeRootIdentity; let inode: UInt64; let lineageID: UUID
    let process: String; let sessionID: UUID; let sourceIncarnation: UUID
    let settingsGeneration: UUID; let configurationDigest: String; let selectedIDs: [String]
    let recoveryWait: Bool; let freshClock: Bool; let latestListBehavior: Bool
    let freshRunAtRecovery: Bool; let subsequentRestDelayed: Bool; let oldClaimsResent: Int
    let receiptHashes: [String: String]
}
@Suite("Private protected settings natural-exit helper", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_SETTINGS_SCOPE"] != nil)) @MainActor
struct NativeProtectedSettingsProcessEntry {
    @Test func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_SETTINGS_SCOPE"], let mode = env["GL_NATIVE_SETTINGS_MODE"], let scenario = env["GL_NATIVE_SETTINGS_SCENARIO"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot), day = SelectedDayPlanDate(year: 2027, month: 2, day: 11), zone = TimeZone(identifier: "America/Vancouver")!
        let now = try SelectedDayPlanTime.instant(on: day, minute: mode == "writer" ? 599 : 602, in: zone)
        let rootAdmission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        defer { try? repository.shutdown(); try? rootAdmission.close() }
        if mode == "writer" {
            let authored = now.addingTimeInterval(-3 * 86400)
            try NativeSessionFixture.seed(repository, first: day, zone: zone, authoredAt: authored, plan: false, workdayStart: 540, workdayEnd: 1020)
            let plans = NativeSessionFixture.service(repository, zone: zone, authoredAt: authored)
            for d in [day, try WorkdayCalendar.day(after: day)] {
                _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "settings natural helper", startPolicyOverride: .askFirst), .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 610, note: "settings natural helper", startPolicyOverride: .askFirst), .init(id: UUID(), kind: .focus, startMinute: 610, endMinute: 620, note: "settings natural helper", startPolicyOverride: .askFirst), .init(id: UUID(), kind: .rest, startMinute: 620, endMinute: 640, note: "settings natural helper", startPolicyOverride: .askFirst)], for: d, expectedRevision: 0, within: plans.workday(for: d))
            }
        }
        let clock = NativeSessionClock(now), owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        owner.holdClockForTesting { clock.read() }
        func at(_ minute: Int, _ second: Double = 0) throws {
            let next = try SelectedDayPlanTime.instant(on: day, minute: minute, in: zone).addingTimeInterval(second)
            clock.seconds += next.timeIntervalSince(clock.now); clock.now = next
        }
        let oldSnapshot = try repository.loadSnapshot(), oldAudit = try M3NativeReceiptAuthority.audit(oldSnapshot)
        if mode == "writer" {
            let store = M3GentleLoopConfigurationStore(repository: repository)
            try store.replaceForReset(#require(try store.load()))
            _ = try owner.beginOrRecover()
        }
        _ = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let returnValue = try owner.receiveLifecycle()
        let waited = mode == "recover" && M3NativeAskEpisode.current(returnValue.snapshot)?.kind == .idle && returnValue.proof == nil
        if mode == "writer" {
            try at(600); _ = try owner.reconcileAskEpisode()
            try at(601); _ = try owner.applyPendingAction(.start(#require(try owner.pendingToken())))
        }
        let source: M3NativeFrontmostSource
        if mode == "writer" { source = try owner.prepareProtectedSettingsForTesting(bundleIdentifier: "com.example.new") }
        else {
            source = try owner.makeFrontmostSourceForTesting(bundleIdentifier: scenario == "empty" ? "com.example.other" : "com.example.new")
            _ = try owner.receiveProtectionSources()
            _ = try owner.prepareProtectedSettingsForTesting(bundleIdentifier: "com.example.new")
        }
        #expect(source.registration.sessionID == (try M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.latest.marker.sessionID)
        let recoveryState = try M3NativeReceiptAuthority.audit(repository.loadSnapshot())?.context.protection?.source
        let freshRun = mode == "recover" && scenario == "empty" && recoveryState?.run?.start == clock.read()
        let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: repository, owner: owner, clock: { clock.read() }, scheduler: AutomaticScheduler()) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile()
        if mode == "writer" {
            func edit(_ mutation: M3NativeProtectedSettingsMutation) throws {
                let v = try p.protectedSettingsVersion()
                _ = try p.changeProtectedSettings(.init(mutation: mutation, expectedConfigurationRevision: v.configurationRevision,
                    expectedConfigurationDigest: v.configurationDigest, expectedSettingsGeneration: v.settingsGeneration))
            }
            try edit(.add(.init(bundleIdentifier: "COM.Example.New", displayName: "Persisted native selection")))
            if scenario == "empty" { try edit(.remove("com.example.new")) }
        }
        var latestBehavior = mode == "writer", subsequent = false
        if mode == "recover" {
            if scenario == "empty" {
                try at(602, 4.999); p.reconcile(); #expect(try M3NativeReceiptAuthority.audit(repository.loadSnapshot())?.context.protection?.source?.latch != nil)
                try at(602, 5); p.reconcile()
                latestBehavior = try M3NativeReceiptAuthority.audit(repository.loadSnapshot())?.context.protection?.source?.latch == nil
            } else {
                try at(610); p.reconcile()
                #expect(p.state == .ready && owner.unacknowledgedCommand == nil)
                if let pending = try M3NativeAskEpisode.pending(repository.loadSnapshot()), pending.status == .awaitingDecision,
                   pending.askFirst?.targetKind == .focus { try p.action(.start(#require(try owner.pendingToken()))) }
                try at(620); p.reconcile()
                #expect(p.state == .ready && owner.unacknowledgedCommand == nil)
                let a = try #require(try M3NativeReceiptAuthority.audit(repository.loadSnapshot()))
                subsequent = try a.context.protection?.episode?.occurrence.startsAt == clock.now && M3NativeAskEpisode.current(repository.loadSnapshot())?.kind == .focus
                latestBehavior = a.context.protection?.source?.category == .protected && subsequent
            }
        }
        let s = try repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s)), state = try #require(a.context.protection?.source)
        try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        var resent = 0
        for claim in try M3NativeAskEpisode.claims(oldSnapshot) { if try owner.dispatchForRecording(claim.claimID, body: { _ in resent += 1 }) { Issue.record("historical claim resumed") } }
        let attrs = try FileManager.default.attributesOfItem(atPath: repository.storeURL.path)
        let evidence = NativeSettingsProcessEvidence(root: a.origin.root, inode: (attrs[.systemFileNumber] as! NSNumber).uint64Value, lineageID: a.origin.lineageID,
            process: a.latest.command.process, sessionID: a.latest.marker.sessionID, sourceIncarnation: state.registration.incarnation,
            settingsGeneration: try #require(a.context.settingsGeneration), configurationDigest: M3NativeWire.digest(s.runtime!.configuration), selectedIDs: a.context.effectiveProtection!.selectedIDs,
            recoveryWait: waited, freshClock: mode == "recover" && oldAudit?.latest.command.reading.continuousTime.scopeID != a.latest.command.reading.continuousTime.scopeID,
            latestListBehavior: latestBehavior, freshRunAtRecovery: freshRun, subsequentRestDelayed: subsequent, oldClaimsResent: resent,
            receiptHashes: try Dictionary(uniqueKeysWithValues: s.actionReceipts.map { ($0.operationID.uuidString, try M3NativeWire.digest($0)) }))
        try M3NativeWire.encode(evidence).write(to: scope.directory.appending(path: "settings-process-\(mode).json"))
        try M3NativeWire.encode(s).write(to: scope.directory.appending(path: "settings-process-\(mode)-snapshot.json"))
        print("SETTINGS_HELPER_NATURAL_EXIT:\(mode):\(a.latest.command.process)")
    }
}
#endif
