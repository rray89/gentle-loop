import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Value-only reconstruction of actual private Debug output. No repository,
/// source factory, writer, fixture, scheduler, process or recorder is invoked.
@Suite("Native Rest extension pure Release", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_REST_RELEASE_MANIFEST"] != nil)) @MainActor
struct M3NativeRestExtensionReleaseTests {
    nonisolated static func names(bad: Bool) -> [String] {
        guard let path = ProcessInfo.processInfo.environment["GL_NATIVE_REST_RELEASE_MANIFEST"], let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [] }
        return values.keys.filter { $0.hasPrefix("bad-") == bad && !$0.hasPrefix("old-") }.sorted()
    }
    @Test("Genuine extension, closure, point, recovery and terminal values reconstruct strictly", arguments: names(bad: false))
    func genuine(_ name: String) throws {
        let s = try sample(name), a = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(a.latest.automaticProfile == M3NativeAutomaticEpisode.profile && a.latest.askProfile == nil && a.origin.domain == "isolated")
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(M3NativeRecoveryReader.advice(for: s, at: a.latest.command.reading) == .recoveryRequired)
        var count = 0
        let ids = Set(s.actualIntervals.map(\.executionID)).union(a.retiredPoints.keys)
        for id in ids where a.context.progress(id) != nil {
            let n = try #require(try a.restNumbers(for: id)), progress = try #require(a.context.progress(id))
            #expect(n.totalSeconds > 0 && n.totalSeconds <= 900 && n.totalSeconds % 60 == 0)
            #expect(n.effectiveEndAt == n.baseEndAt.addingTimeInterval(TimeInterval(n.totalSeconds)) && n.effectiveEndAt <= progress.workday.endsAt && n.effectiveEndAt <= a.origin.coverage.endsAt)
            #expect(progress.childOperationID != progress.eventID && progress.parentOperationID != progress.childOperationID)
            #expect(a.context.opening(id)?.operationID == progress.openingOperationID)
            count += 1
        }
        #expect(count > 0)
        if let current = a.context.active(s) {
            #expect(try M3NativeAutomaticEpisode.boundary(s, context: a.context) == current.effectiveEndAt)
            #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try M3NativeAutomaticEpisode.boundary(s) }
            let wake = try M3NativeAutomaticEpisode.nextWake(s, audit: a, at: a.latest.checkpoint.at, generation: 9)
            #expect(wake?.kind == .structural && wake?.at == current.effectiveEndAt)
            #expect(try M3NativeAutomaticEpisode.reminder(s, audit: a, at: a.latest.checkpoint.at, generation: 9) == nil)
        }
        for claim in try M3NativeAskEpisode.claims(s) where claim.channel == .started {
            let opening = try #require(claim.opening), fact = try #require(a.validatedOpenings[opening.executionID])
            #expect(!fact.manual && fact.childOperationID == opening.childOperationID && fact.parentOperationID == claim.parentOperationID)
        }
    }
    @Test("Every native corruption and bare wire refuses shared strict readers", arguments: names(bad: true))
    func forged(_ name: String) throws {
        let s = try sample(name)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let reading = ClockReading(wallTime: s.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 0))
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Forged extension accepted") }
    }
    @Test("Old absent fields, requests and receipt bytes stay exact", arguments: ["old-absence", "old-ask"])
    func absence(_ name: String) throws {
        let s = try sample(name), a = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(a.latest.automaticProfile == nil && !s.actionEvents.contains { $0.kind == M3NativeRestExtension.eventKind })
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        for event in s.actionEvents where event.kind == M3NativeWire.commitKind {
            let bytes = try #require(event.payload), value = try M3NativeWire.decode(M3NativeSessionCommit.self, bytes)
            #expect(try M3NativeWire.encode(value) == bytes)
        }
        for r in s.actionReceipts where r.operationID == a.latest.command.operationID {
            #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionCommand.self, r.requestData)) == r.requestData)
            #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionReceipt.self, r.resultData)) == r.resultData)
        }
    }
    private func sample(_ name: String) throws -> M3DataSnapshot {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_REST_RELEASE_MANIFEST"]), values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: #require(values[name]))))
    }
}
