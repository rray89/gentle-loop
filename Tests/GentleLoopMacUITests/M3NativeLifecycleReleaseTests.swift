import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native lifecycle Release common readers", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_LIFECYCLE_RELEASE_MANIFEST"] != nil))
struct M3NativeLifecycleReleaseTests {
    @Test("Canonical Release reconstruction of genuine isolated writer output", arguments: [
        "lifecycle-cause-locked", "lifecycle-cause-machineSleeping", "lifecycle-cause-displaySleeping", "lifecycle-cause-switchedAwayFromThisSession",
        "lifecycle-nested-unproved-return", "lifecycle-actual-and-raw-points", "lifecycle-queued-empty-intersection", "lifecycle-save-delivery-fence",
        "lifecycle-publication-read-delivery", "lifecycle-dst-terminal-2027-03-13-true", "lifecycle-dst-terminal-2027-03-13-false",
        "lifecycle-dst-terminal-2027-11-06-true", "lifecycle-dst-terminal-2027-11-06-false", "lifecycle-return-focus", "lifecycle-return-rest",
        "lifecycle-return-idle", "lifecycle-return-none", "lifecycle-sticky-baseline-false", "lifecycle-sticky-baseline-true",
        "lifecycle-interactive-sticky-frames", "lifecycle-disabled-next-day", "lifecycle-interactive-revoked-ack",
        "process-away-recover", "process-unproved-recover"
    ])
    @MainActor func genuine(name: String) throws {
        let snapshot = try sample(name), a = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        let state = try #require(a.latest.lifecycleState)
        #expect(a.origin.domain == "isolated" && state.registration.provenance == "isolated-debug-facts")
        #expect(a.revisionOwners.count == snapshot.runtime?.sessionRevision)
        #expect(snapshot.actualIntervals.allSatisfy { $0.endedAt == nil || $0.startedAt < $0.endedAt! })
        #expect(snapshot.lifecycleIntervals.allSatisfy { $0.endedAt == nil || $0.startedAt < $0.endedAt! })
        #expect(M3NativeRecoveryReader.advice(for: snapshot, at: a.latest.command.reading) == .recoveryRequired)
        let url = URL(fileURLWithPath: "/private/tmp/native-lifecycle-release-value-only.sqlite")
        let context = M3NativeDayBoundaryContext(storeURL: url, deviceID: snapshot.runtime!.deviceID, generation: a.origin.lineageID,
            mode: .normalRunning, policy: .authorizedAutomatic(UUID()), topology: .asymmetric, retryDelay: .oneMinute,
            coverage: try .persisted(a.origin, configuration: snapshot.runtime!.configuration))
        let observation = try M3NativeDayBoundarySource.observe(snapshot: snapshot, reading: a.latest.command.reading, storeURL: url, context: context)
        #expect(!observation.shouldAdvance)
        #expect(observation.deferral == (state.mode == .interactive ? .recoveryRequired : .lifecycleOwned))
        #expect(throws: (any Error).self) { _ = try M3RetentionSupportedAuthority.inspect(snapshot, cutoff: a.latest.checkpoint.at, phase: .beforeClear) }
        if name == "lifecycle-actual-and-raw-points" { #expect(a.retiredLifecyclePoints.count == 1) }
    }
    @Test("Forged sticky state, cursor, point, child and provenance stay blocked in Release", arguments: ["state", "request", "point", "cursor", "child", "provenance"])
    func forged(mode: String) throws {
        let s = try sample("lifecycle-bad-\(mode)")
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let reading = ClockReading(wallTime: s.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 1))
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Forged Release lifecycle admitted") }
    }
    @Test("Older V1 absence reencodes byte-identically in Release")
    func absence() throws {
        let s = try sample("lifecycle-old-absent-bytes")
        let a = try #require(try M3NativeReceiptAuthority.audit(s)); #expect(a.latest.lifecycleState == nil)
        for event in s.actionEvents where event.kind == M3NativeWire.commitKind {
            let bytes = try #require(event.payload), frame = try M3NativeWire.decode(M3NativeSessionCommit.self, bytes)
            #expect(try M3NativeWire.encode(frame) == bytes)
            #expect(!String(decoding: bytes, as: UTF8.self).contains("lifecycleState"))
        }
        for receipt in s.actionReceipts {
            let c = try M3NativeWire.decode(M3NativeSessionCommand.self, receipt.requestData)
            let r = try M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)
            #expect(try M3NativeWire.encode(c) == receipt.requestData)
            #expect(try M3NativeWire.encode(r) == receipt.resultData)
        }
    }
    @Test("Lifecycle canonical service exists in Release without a production issuer") @MainActor
    func surface() {
        let constructor: (M3ProductionExecutorAdmission, CoreDataM3DataRepository) throws -> M3NativeSessionOwner = { try .init(admission: $0, repository: $1) }
        let lifecycle = M3NativeSessionOwner.receiveLifecycle
        let retry = M3NativeSessionOwner.retry
        _ = (constructor, lifecycle, retry)
        #expect(M3NativeLifecycleMode.unproved.rawValue == "unproved")
    }
    private func sample(_ name: String) throws -> M3DataSnapshot {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_LIFECYCLE_RELEASE_MANIFEST"])
        #expect(path.hasPrefix("/private/tmp/gl-native-lifecycle-release-"))
        let manifest = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let file = try #require(manifest[name]); #expect(file.hasPrefix("/private/tmp/gl-native-lifecycle-release-"))
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: file)))
    }
}
