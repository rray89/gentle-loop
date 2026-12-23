import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Pure Release reconstruction of genuine private Debug writer evidence.
/// No store open, issuer, fixture factory, scheduler or physical recorder.
@Suite("Native automatic Release values", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_AUTO_RELEASE_MANIFEST"] != nil)) @MainActor
struct M3NativeAutomaticReleaseTests {
    nonisolated static func names(bad: Bool) -> [String] {
        guard let path = ProcessInfo.processInfo.environment["GL_NATIVE_AUTO_RELEASE_MANIFEST"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [] }
        return values.keys.filter { $0.hasPrefix("bad-") == bad && $0 != "old-absence" && $0 != "old-ask" }.sorted()
    }
    @Test("Every genuine new Auto value reconstructs in all strict Release readers", arguments: names(bad: false))
    func genuine(_ name: String) throws {
        let s = try sample(name), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(audit.origin.domain == "isolated" && audit.latest.askProfile == nil)
        #expect(audit.latest.automaticProfile == nil || audit.latest.automaticProfile == M3NativeAutomaticEpisode.profile)
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(audit.revisionOwners.count == s.runtime?.sessionRevision)
        #expect(M3NativeRecoveryReader.advice(for: s, at: audit.latest.command.reading) == .recoveryRequired)
        for fact in audit.validatedOpenings.values {
            #expect(fact.parentOperationID != fact.childOperationID)
            if let o = fact.occurrence, fact.actual.startedAt < o.startsAt {
                #expect(fact.manual)
                let w = try #require(fact.actual.workdaySnapshot)
                #expect(M3NativeAutomaticCountdown.value(o, previousEnd: M3NativeAutomaticEpisode.previousEnd(s, for: o), workday: w, at: fact.actual.startedAt) != nil)
            }
        }
        for claim in try M3NativeAskEpisode.claims(s) where claim.channel == .started {
            let opening = try #require(claim.opening), fact = try #require(audit.validatedOpenings[opening.executionID])
            #expect(!fact.manual && fact.childOperationID == opening.childOperationID && fact.parentOperationID == claim.parentOperationID)
            #expect(fact.occurrence == opening.occurrence && claim.at == fact.actual.startedAt)
            #expect(claim.eligibleUntil == min(opening.occurrence.endsAt, min(opening.workday.endsAt, audit.origin.coverage.endsAt)))
        }
        let url = URL(fileURLWithPath: "/private/tmp/native-auto-release-value-only.sqlite")
        let context = M3NativeDayBoundaryContext(storeURL: url, deviceID: s.runtime!.deviceID,
            generation: audit.origin.lineageID, mode: .normalRunning, policy: .authorizedAutomatic(UUID()),
            topology: .asymmetric, retryDelay: .oneMinute, coverage: try .persisted(audit.origin, configuration: s.runtime!.configuration))
        let observed = try M3NativeDayBoundarySource.observe(snapshot: s, reading: audit.latest.command.reading, storeURL: url, context: context)
        #expect(!observed.shouldAdvance)
    }
    @Test("Forged Auto root/window/child/claim refuses every Release reader", arguments: names(bad: true))
    func forged(_ name: String) throws {
        let s = try sample(name)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let reading = ClockReading(wallTime: s.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 1))
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Forged Auto accepted") }
    }
    @Test("Old absence and Ask codecs retain original bytes without Auto fields", arguments: ["old-absence", "old-ask"])
    func absence(_ name: String) throws {
        let s = try sample(name), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(audit.latest.automaticProfile == nil && audit.validatedOpenings.isEmpty)
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        for e in s.actionEvents where e.kind == M3NativeWire.commitKind {
            let data = try #require(e.payload), value = try M3NativeWire.decode(M3NativeSessionCommit.self, data)
            #expect(try value.automaticProfile == nil && M3NativeWire.encode(value) == data)
        }
        for receipt in s.actionReceipts {
            if let value = try? M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData) {
                #expect(try value.effects.automatic == nil && M3NativeWire.encode(value) == receipt.resultData)
            }
        }
    }
    @Test("Countdown formula is pure in Release at each legal window edge", arguments: [0.0, 0.01, 1.0, 2.9, 4.0, 5.0, 5.01])
    func countdown(_ remaining: Double) throws {
        let s = try sample("early-rest"), audit = try #require(try M3NativeReceiptAuthority.audit(s)), fact = try #require(audit.validatedOpenings.values.first { $0.occurrence?.kind == .rest })
        let o = try #require(fact.occurrence), w = try #require(fact.actual.workdaySnapshot), now = o.startsAt.addingTimeInterval(-remaining)
        let value = M3NativeAutomaticCountdown.value(o, previousEnd: M3NativeAutomaticEpisode.previousEnd(s, for: o), workday: w, at: now)
        #expect(value?.secondsRemaining == (remaining > 0 && remaining <= 5 ? Int(ceil(remaining)) : nil))
    }
    private func sample(_ name: String) throws -> M3DataSnapshot {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_AUTO_RELEASE_MANIFEST"])
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: #require(values[name]))))
    }
}
