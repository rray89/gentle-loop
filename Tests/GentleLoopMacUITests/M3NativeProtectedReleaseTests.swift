import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native protected pure Release values", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_PROTECTED_MANIFEST"] != nil)) @MainActor
struct M3NativeProtectedReleaseTests {
    nonisolated static func names() -> [String] {
        guard let path = ProcessInfo.processInfo.environment["GL_NATIVE_PROTECTED_MANIFEST"],
              let values = try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path))) else { return [] }
        return values.keys.sorted()
    }
    @Test("Exact recorded values reconstruct or reject across shared strict readers", arguments: names())
    func value(_ name: String) throws {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_PROTECTED_MANIFEST"])
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let input = try #require(values[name])
        let snapshot = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: input)))
        if name.contains("bad-") {
            #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(snapshot) }
            #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(snapshot) }
            let reading = ClockReading(wallTime: snapshot.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 0))
            if case .blocked = M3NativeRecoveryReader.advice(for: snapshot, at: reading) {} else { Issue.record("forged Release value accepted") }
            return
        }
        let audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        #expect(M3NativeRecoveryReader.advice(for: snapshot, at: audit.latest.command.reading) == .recoveryRequired)
        if name.hasPrefix("old-") {
            #expect(audit.origin.protectedEnrollment == nil && audit.context.protection == nil)
            for event in snapshot.actionEvents where event.kind == M3NativeWire.commitKind {
                let data = try #require(event.payload)
                #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionCommit.self, data)) == data)
            }
            for receipt in snapshot.actionReceipts where M3NativeWire.isRoot(receipt.requestData) && audit.receipts[receipt.operationID] != nil {
                #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionCommand.self, receipt.requestData)) == receipt.requestData)
                #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)) == receipt.resultData)
            }
            return
        }
        #expect(audit.origin.protectedEnrollment != nil && audit.context.protection != nil)
        try M3NativeProtectedRest.requireWinners(snapshot)
        _ = try M3ScheduledRestResolution.winners(in: snapshot.actionEvents)
        _ = try M3NativeProtectedRest.boundary(snapshot, state: audit.context.protection!,
            context: audit.context, coverage: audit.origin.coverage)
        if audit.context.protection?.waiting == false {
            _ = try M3NativeTemporalFrontier.current(snapshot, prior: audit.latest,
                at: audit.latest.command.reading.wallTime, context: audit.context)
            if name.contains("mixed-automatic") {
                #expect(throws: M3NativeSessionError.unsupportedMutation) {
                    _ = try M3NativeProtectedRest.nextWake(snapshot, audit: audit,
                        at: audit.latest.command.reading.wallTime, generation: 1)
                }
            } else if let wake = try M3NativeProtectedRest.nextWake(snapshot, audit: audit,
                at: audit.latest.command.reading.wallTime, generation: 1) {
                #expect(wake.at > audit.latest.command.reading.wallTime)
            }
        }
        for actual in snapshot.actualIntervals where actual.kind == .rest {
            if let numbers = try audit.restNumbers(for: actual.executionID) {
                #expect(numbers.totalSeconds >= 0 && numbers.totalSeconds <= 900)
            }
        }
        if audit.context.protection?.waiting == true {
            #expect(try !M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: audit.latest.checkpoint.at, context: audit.context))
        }
        for (_, record) in try M3NativeProtectedRest.outcomes(snapshot.actionEvents) {
            #expect(record.episode.occurrence.kind == .rest)
        }
        for point in audit.retiredPoints.values { #expect(point.at == point.original.startedAt) }
    }
}
