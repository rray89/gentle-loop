import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Protected Rest repair pure Release values",
       .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_PROTECTED_REPAIR_VALUES"] != nil)) @MainActor
struct M3NativeProtectedRepairReleaseTests {
    struct Value: Codable {
        let path: String
        let queryAt: Date
        let owed: Bool
    }
    nonisolated static func values() -> [String: Value] {
        guard let path = ProcessInfo.processInfo.environment["GL_NATIVE_PROTECTED_REPAIR_VALUES"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let values = try? JSONDecoder().decode([String: Value].self, from: data) else { return [:] }
        return values
    }
    @Test("Exact repaired records replay and due queries retain a typed bound wake", arguments: values().keys.sorted())
    func value(_ name: String) throws {
        let input = try #require(Self.values()[name])
        let snapshot = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: input.path)))
        let audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        #expect(M3NativeRecoveryReader.advice(for: snapshot, at: audit.latest.command.reading) == .recoveryRequired)
        try M3NativeProtectedRest.requireWinners(snapshot)
        let wake = try #require(try M3NativeProtectedRest.nextWake(snapshot, audit: audit, at: input.queryAt, generation: 9))
        #expect(wake.commitID == audit.latest.command.frameID && wake.generation == 9)
        if input.owed {
            #expect(wake.at == input.queryAt && wake.kind == .structural && wake.reminder == nil)
            #expect(try !M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: input.queryAt, context: audit.context))
        } else { #expect(wake.at > input.queryAt) }
        for receipt in snapshot.actionReceipts where audit.receipts[receipt.operationID] != nil && M3NativeWire.isRoot(receipt.requestData) {
            #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionCommand.self, receipt.requestData)) == receipt.requestData)
            #expect(try M3NativeWire.encode(M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)) == receipt.resultData)
        }
        print("PROTECTED_REPAIR_RELEASE:name=\(name):owed=\(input.owed):query=\(input.queryAt.timeIntervalSinceReferenceDate):wake=\(wake.at.timeIntervalSinceReferenceDate):root=\(audit.latest.command.operationID)")
    }
}
