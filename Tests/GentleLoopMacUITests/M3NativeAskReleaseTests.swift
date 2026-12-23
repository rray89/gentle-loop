import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Value-only Release replay of real Debug private writer output. No import,
/// store initialization, source/clock issuer or recorder factory is exercised.
@Suite("Native Ask Release reconstruction", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_ASK_RELEASE_MANIFEST"] != nil))
@MainActor struct M3NativeAskReleaseTests {
    @Test("Canonical writer output agrees across all Release strict readers", arguments: [
        "topology-focus-rest", "topology-rest-focus", "topology-focus-focus", "topology-rest-rest", "topology-idle-focus",
        "action-start", "action-skip", "action-hide", "skip-rest-now", "one-final-retry", "expiry-idle", "expiry-focus",
        "adjacent-rest-false", "adjacent-rest-true", "cleanup-away", "cleanup-unproved", "cleanup-clean", "cleanup-reopen",
        "fault-beforeMutation", "fault-afterChild", "fault-beforeSave", "fault-afterCommit", "producer",
        "boundary-false", "boundary-true", "actual-points", "ordinary-end-normal", "ordinary-end-away",
        "dispatch-fence-late", "dispatch-fence-revoked", "dispatch-fence-queued", "dispatch-fence-reopen",
        "diagnostic-accepted", "diagnostic-denied", "diagnostic-permissionNotRequested", "diagnostic-failed",
        "manual-refusal-refresh", "retry-at-E-idle", "retry-at-E-focus", "save-clock-start", "save-clock-retry", "save-clock-headsUp",
        "process-unknown", "process-unavailable", "borrowed-result-refusal", "callback-source",
        "cleanup-idle-away", "cleanup-idle-unproved", "cleanup-idle-clean", "cleanup-idle-reopen",
        "cleanup-fault-away-beforeMutation", "cleanup-fault-away-afterChild", "cleanup-fault-away-beforeSave", "cleanup-fault-away-afterCommit",
        "cleanup-fault-clean-beforeMutation", "cleanup-fault-clean-afterChild", "cleanup-fault-clean-beforeSave", "cleanup-fault-clean-afterCommit"
    ])
    func genuine(_ name: String) throws {
        let snapshot = try sample(name), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        #expect(audit.origin.domain == "isolated" && audit.latest.askProfile == M3NativeAskEpisode.profile)
        #expect(audit.revisionOwners.count == snapshot.runtime?.sessionRevision)
        #expect(M3NativeRecoveryReader.advice(for: snapshot, at: audit.latest.command.reading) == .recoveryRequired)
        let url = URL(fileURLWithPath: "/private/tmp/native-ask-release-value-only.sqlite")
        let context = M3NativeDayBoundaryContext(storeURL: url, deviceID: snapshot.runtime!.deviceID,
            generation: audit.origin.lineageID, mode: .normalRunning, policy: .authorizedAutomatic(UUID()),
            topology: .asymmetric, retryDelay: .oneMinute,
            coverage: try .persisted(audit.origin, configuration: snapshot.runtime!.configuration))
        let observed = try M3NativeDayBoundarySource.observe(snapshot: snapshot, reading: audit.latest.command.reading,
            storeURL: url, context: context)
        #expect(!observed.shouldAdvance)
        #expect(observed.deferral == (audit.latest.lifecycleState?.mode == .interactive ? .recoveryRequired : .lifecycleOwned))
    }
    @Test("Repaired adjacent, Idle frontier and missed-Focus writer output reconstructs in Release", arguments: [
        "adjacent-rest-focus-0", "adjacent-rest-focus-7", "adjacent-focus-focus-0", "adjacent-focus-focus-7",
        "adjacent-rest-rest-0", "adjacent-rest-rest-7", "adjacent-focus-rest-0", "adjacent-focus-rest-7",
        "adjacent-fault-beforeMutation", "adjacent-fault-afterChild", "adjacent-fault-beforeSave", "adjacent-fault-afterCommit",
        "dispatch-retry-before", "dispatch-retry-E", "dispatch-heads-before", "dispatch-heads-T", "dispatch-retry-scope", "dispatch-retry-source",
        "idle-expiry-gap", "idle-skip-gap", "idle-expiry-adjacent", "idle-skip-adjacent", "idle-expiry-last", "idle-skip-last",
        "idle-expiry-nil", "idle-skip-nil", "idle-expiry-automatic", "idle-skip-automatic",
        "missed-later", "missed-tracking", "missed-finite", "missed-past-nil", "missed-past-automatic",
        "missed-future-nil", "missed-future-automatic", "missed-source", "missed-scope"
    ])
    func repaired(_ name: String) throws { try genuine("repair-" + name) }
    @Test("Forged new state cannot borrow canonical native lineage in Release", arguments: ["pending", "cleanup", "child", "outcome", "delivery", "profile"])
    func forged(_ mode: String) throws {
        let snapshot = try sample("bad-" + mode)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(snapshot) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(snapshot) }
        let reading = ClockReading(wallTime: snapshot.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 1))
        if case .blocked = M3NativeRecoveryReader.advice(for: snapshot, at: reading) {} else { Issue.record("Forged Release Ask admitted") }
    }
    @Test("Absent Ask extension retains V1 canonical bytes in Release")
    func absence() throws {
        let snapshot = try sample("v1-absence"), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        #expect(audit.latest.askProfile == nil && audit.pendingCleanups.isEmpty)
        for event in snapshot.actionEvents where event.kind == M3NativeWire.commitKind {
            let data = try #require(event.payload), commit = try M3NativeWire.decode(M3NativeSessionCommit.self, data)
            #expect(try M3NativeWire.encode(commit) == data)
        }
        for receipt in snapshot.actionReceipts {
            if let root = try? M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData) {
                #expect(try root.effects.askEpisode == nil && M3NativeWire.encode(root) == receipt.resultData)
            }
        }
    }
    private func sample(_ name: String) throws -> M3DataSnapshot {
        let manifestPath = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_ASK_RELEASE_MANIFEST"])
        let manifest = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
        let path = try #require(manifest[name])
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: path)))
    }
}
