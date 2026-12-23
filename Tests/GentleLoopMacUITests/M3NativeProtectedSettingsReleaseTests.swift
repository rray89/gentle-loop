#if !DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

struct SettingsValueFixture: Codable, Sendable {
    let name: String
    let path: String
    let sha256: String
    let valid: Bool
    let controlPath: String
}
private func settingsFixtures() -> [SettingsValueFixture] {
    guard let path = ProcessInfo.processInfo.environment["GL_SETTINGS_RELEASE_MANIFEST"],
          let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let result = try? JSONDecoder().decode([SettingsValueFixture].self, from: data) else { return [] }
    return result
}
@Suite("Protected settings Release common value readers", .serialized) @MainActor
struct M3NativeProtectedSettingsReleaseTests {
    @Test("No DEBUG issuer is required to strictly reconstruct recorded values", arguments: settingsFixtures())
    func values(_ fixture: SettingsValueFixture) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: fixture.path))
        #expect(M3NativeWire.digest(data) == fixture.sha256)
        let s = try M3NativeWire.decode(M3DataSnapshot.self, data)
        let control = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: fixture.controlPath)))
        let reference = try #require(try M3NativeReceiptAuthority.audit(control))
        let reading = reference.latest.command.reading
        let context = M3NativeDayBoundaryContext(storeURL: URL(fileURLWithPath: "/private/tmp/value-only-not-opened/GentleLoop.sqlite"),
            deviceID: control.runtime!.deviceID, generation: reference.origin.lineageID, mode: .normalRunning,
            policy: .authorizedAutomatic(UUID()), topology: .asymmetric, retryDelay: .oneMinute,
            coverage: try M3NativeDayBoundaryCoverage.persisted(reference.origin, configuration: control.runtime!.configuration))
        if fixture.valid {
            let a = try #require(try M3NativeReceiptAuthority.audit(s))
            try CoreDataM3DataRepository.validateHistorySnapshot(s)
            #expect(M3NativeRecoveryReader.advice(for: s, at: reading) == .recoveryRequired)
            _ = try M3NativeTemporalFrontier.current(s, prior: a.latest, at: reading.wallTime, context: a.context)
            _ = try M3NativeTemporalFrontier.boundary(s, prior: a.latest, context: a.context)
            _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: reading, storeURL: context.storeURL, context: context)
            for actual in s.actualIntervals where actual.kind == .rest { _ = try a.restNumbers(for: actual.executionID) }
            for receipt in s.actionReceipts where M3NativeWire.isRoot(receipt.requestData) {
                if let command = try? M3NativeWire.decode(M3NativeSessionCommand.self, receipt.requestData) {
                    #expect(try M3NativeWire.encode(command) == receipt.requestData)
                    if command.expectedSettingsGeneration == nil {
                        let object = try #require(try JSONSerialization.jsonObject(with: receipt.requestData) as? [String: Any])
                        #expect(object["expectedSettingsGeneration"] == nil)
                    }
                    let result = try M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)
                    #expect(try M3NativeWire.encode(result) == receipt.resultData)
                    if !command.isProtectedSettings { #expect(result.effects.protectedSettings == nil) }
                }
            }
        } else {
            #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
            #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
            if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("forged Release recovery admitted") }
            #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: reading, storeURL: context.storeURL, context: context) }
        }
        print("RELEASE_SETTINGS_VALUE:\(fixture.name):\(fixture.sha256):\(fixture.valid)")
    }
    @Test("A complete recorded-value manifest is required")
    func manifest() { #expect(settingsFixtures().count >= 15 && settingsFixtures().contains { !$0.valid }) }
}
#endif
