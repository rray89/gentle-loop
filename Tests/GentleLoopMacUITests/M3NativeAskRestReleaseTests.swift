import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Only reconstructs recorded values. No writer/source/process/GUI is created.
@Suite("Native Ask Rest recorded Release", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_ASK_REST_RELEASE_MANIFEST"] != nil)) @MainActor
struct M3NativeAskRestReleaseTests {
    nonisolated static func names(bad: Bool) -> [String] {
        guard let path = ProcessInfo.processInfo.environment["GL_NATIVE_ASK_REST_RELEASE_MANIFEST"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [] }
        return values.keys.filter { $0.hasPrefix("bad-") == bad }.sorted()
    }
    @Test("Actual recorded values reconstruct with shared openings, U and strict wire absence", arguments: names(bad: false))
    func genuine(_ name: String) throws {
        let s = try sample(name), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(audit.latest.askProfile == M3NativeAskEpisode.profile && audit.latest.automaticProfile == nil && audit.origin.domain == "isolated")
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(M3NativeRecoveryReader.advice(for: s, at: audit.latest.command.reading) == .recoveryRequired)
        _ = try M3NativeTemporalFrontier.current(s, prior: audit.latest, at: audit.latest.checkpoint.at, context: audit.context)
        _ = try M3NativeTemporalFrontier.boundary(s, prior: audit.latest, context: audit.context)
        var numbers = 0
        for id in Set(s.actualIntervals.map(\.executionID)).union(audit.retiredPoints.keys) where audit.context.progress(id) != nil {
            let n = try #require(try audit.restNumbers(for: id)), p = try #require(audit.context.progress(id))
            #expect(n.totalSeconds > 0 && n.totalSeconds <= 900 && n.effectiveEndAt == n.baseEndAt.addingTimeInterval(TimeInterval(n.totalSeconds)))
            #expect(audit.context.opening(id)?.operationID == p.openingOperationID)
            #expect(p.eventID == M3NativeWire.id(p.parentOperationID, "ask-rest-extension-event") && p.childOperationID == M3NativeWire.id(p.parentOperationID, "ask-rest-extension-child"))
            numbers += 1
        }
        if let ext = audit.context.active(s) {
            #expect(try M3NativeAskEpisode.executionBoundary(s, context: audit.context) == ext.effectiveEndAt)
            #expect(try M3NativeAskEpisode.reminder(s, audit: audit, at: audit.latest.checkpoint.at, generation: 7) == nil)
            #expect(try M3NativeAskEpisode.nextWake(s, audit: audit, at: audit.latest.checkpoint.at, generation: 7)?.at == ext.effectiveEndAt)
        }
        for r in s.actionReceipts where audit.receipts[r.operationID] != nil {
            #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionCommand.self, r.requestData)) == r.requestData)
            let result = try M3NativeWire.decode(M3NativeSessionReceipt.self, r.resultData)
            #expect(try M3NativeWire.encode(result) == r.resultData)
            if let openings = result.effects.askEpisode?.openings { #expect(!openings.isEmpty) }
            _ = try M3NativeReceiptAuthority.openingFacts(result.effects)
        }
        #expect(try M3NativeAskEpisode.claims(s).filter { $0.channel == .started }.isEmpty)
        print("ASK_REST_RELEASE_VALUE:\(name):numberQueries=\(numbers):roots=\(audit.receipts.count)")
    }
    @Test("Recorded forged packets fail strict common readers", arguments: names(bad: true))
    func forged(_ name: String) throws {
        let s = try sample(name)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let reading = ClockReading(wallTime: s.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 0))
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Forged Ask packet accepted") }
    }
    private func sample(_ name: String) throws -> M3DataSnapshot {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_ASK_REST_RELEASE_MANIFEST"])
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: #require(values[name]))))
    }
}
