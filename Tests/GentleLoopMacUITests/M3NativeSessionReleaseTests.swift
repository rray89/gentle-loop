import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// The Release probe consumes snapshots emitted by genuine Debug private-store
/// transactions. It does not import them into a store or issue running authority.
@Suite("Native session production-source Release audit", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_SESSION_RELEASE_MANIFEST"] != nil))
struct M3NativeSessionReleaseTests {
    @Test("Repair: Release shared readers reject out-of-workday native closes", arguments: ["bad-late-cleanExit", "bad-late-manualRest"])
    @MainActor func repairBadLineage(name: String) throws {
        let s = try sample(name)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let reading = ClockReading(wallTime: s.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 1))
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Late-close Release lineage admitted") }
        #expect(throws: (any Error).self) { _ = try M3RetentionSupportedAuthority.inspect(s, cutoff: reading.wallTime, phase: .beforeClear) }
        let event = try #require(s.actionEvents.first { $0.kind == M3NativeWire.originKind })
        let origin = try M3NativeWire.decode(M3NativeSessionOrigin.self, #require(event.payload))
        let url = URL(fileURLWithPath: "/private/tmp/native-repair-release-value-only.sqlite")
        let context = M3NativeDayBoundaryContext(storeURL: url, deviceID: s.runtime!.deviceID,
            generation: origin.lineageID, mode: .normalRunning, policy: .authorizedAutomatic(UUID()),
            topology: .asymmetric, retryDelay: .oneMinute, coverage: try .persisted(origin, configuration: s.runtime!.configuration))
        #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: reading, storeURL: url, context: context) }
    }

    @Test("Repair: Release common reconstruction accepts genuine supported closes, recovery and clock-invalid diagnostic ACK", arguments: [
        "repair-supported-false-withinClean", "repair-supported-false-exactClean", "repair-supported-false-exactLeave", "repair-supported-false-boundaryManualClean",
        "repair-supported-true-withinClean", "repair-supported-true-exactClean", "repair-supported-true-exactLeave", "repair-supported-true-boundaryManualClean",
        "repair-recovery-false", "repair-recovery-true",
        "repair-save-horizon-false", "repair-save-horizon-true", "repair-save-rollback-false", "repair-save-rollback-true", "repair-save-scope-false", "repair-save-scope-true"
    ])
    func repairGenuineOutput(name: String) throws {
        let s = try sample(name), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(audit.latest.checkpoint.storeRevision == s.runtime?.sessionRevision)
        #expect(s.actualIntervals.allSatisfy {
            guard let w = $0.workdaySnapshot else { return false }
            return $0.startedAt >= w.startsAt && ($0.endedAt.map { $0 <= w.endsAt } ?? true)
        })
        #expect(M3NativeRecoveryReader.advice(for: s, at: audit.latest.command.reading) == .recoveryRequired)
    }

    @Test("Production audit/readiness accepts exact persisted engine output", arguments: ["genesis-focus", "genesis-rest", "retired-genesis", "retired-b02", "dst23", "dst25", "process-recover-unknown", "process-recover-unavailable"])
    func genuineOutput(name: String) throws {
        let s = try sample(name), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        try CoreDataM3DataRepository.validateHistorySnapshot(s)
        let reading = ClockReading(wallTime: audit.latest.checkpoint.at,
            continuousTime: .init(scopeID: UUID(), seconds: 1))
        #expect(M3NativeRecoveryReader.advice(for: s, at: reading) == .recoveryRequired)
        #expect(audit.latest.checkpoint.storeRevision == s.runtime?.sessionRevision)
        #expect(audit.latest.checkpoint.openExecutionID == s.runtime?.activeExecutionID)
        #expect(audit.revisionOwners.count == s.runtime?.sessionRevision)
        if name.hasPrefix("retired") { #expect(audit.retiredPoints.count == 1) }
        let current = s.actualIntervals.first { $0.endedAt == nil }
        #expect(current?.startedAt == audit.latest.checkpoint.at)
        #expect(s.actualIntervals.allSatisfy { $0.endedAt == nil || $0.endedAt! > $0.startedAt })
    }

    @Test("Release readers cannot turn caller normal mode into proof")
    @MainActor func noReaderIssuer() throws {
        let s = try sample("genesis-focus"), a = try #require(try M3NativeReceiptAuthority.audit(s))
        let url = URL(fileURLWithPath: "/private/tmp/native-release-read-only-placeholder.sqlite")
        let context = M3NativeDayBoundaryContext(storeURL: url, deviceID: s.runtime!.deviceID,
            generation: a.origin.lineageID, mode: .normalRunning, policy: .authorizedAutomatic(UUID()),
            topology: .asymmetric, retryDelay: .oneMinute,
            coverage: try .persisted(a.origin, configuration: s.runtime!.configuration))
        let observed = try M3NativeDayBoundarySource.observe(snapshot: s, reading: a.latest.command.reading,
            storeURL: url, context: context)
        #expect(observed.deferral == .recoveryRequired && !observed.shouldAdvance)
        #expect(throws: M3RetentionSupportedAuthority.Failure.unsupportedField("native-session-lineage")) {
            _ = try M3RetentionSupportedAuthority.inspect(s, cutoff: a.latest.checkpoint.at, phase: .beforeClear)
        }
    }

    @Test("Release rejects duplicate keys, unknown nested fields, V2 and retired-point corruption", arguments: ["duplicateKey", "nested", "v2", "missingOrigin", "point", "positiveRow"])
    func strictCorruption(mode: String) throws {
        let s = try sample("retired-b02"), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        var events = s.actionEvents, receipts = s.actionReceipts, actual = s.actualIntervals
        if mode == "missingOrigin" { events.removeAll { $0.kind == M3NativeWire.originKind } }
        else if mode == "point" {
            let index = try #require(receipts.firstIndex { $0.operationID == audit.latest.command.operationID })
            var json = try #require(try JSONSerialization.jsonObject(with: receipts[index].resultData) as? [String: Any])
            var effects = json["effects"] as! [String: Any]; effects["retiredPoints"] = []
            json["effects"] = effects
            receipts[index] = .init(operationID: receipts[index].operationID, requestData: receipts[index].requestData,
                resultData: try JSONSerialization.data(withJSONObject: json, options: .sortedKeys))
        } else if mode == "positiveRow" {
            let point = try #require(audit.retiredPoints.values.first)
            actual.append(M3NativeReceiptAuthority.closing(point.original, at: point.at.addingTimeInterval(1)))
        } else {
            let index = try #require(events.firstIndex { $0.eventID == audit.latest.command.frameID })
            let event = events[index], data = try #require(event.payload)
            var bytes: Data
            if mode == "duplicateKey" {
                bytes = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"version\":1").utf8)
            } else {
                var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                if mode == "v2" { json["version"] = 2 }
                else { var command = json["command"] as! [String: Any]; command["unknownAuthority"] = true; json["command"] = command }
                bytes = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
            }
            events[index] = .init(eventID: event.eventID, idempotencyKey: event.idempotencyKey,
                occurredAt: event.occurredAt, kind: event.kind, payload: bytes)
        }
        let bad = M3NativeReceiptAuthority.changing(s, actual: actual, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: audit.latest.command.reading) {} else { Issue.record("Invalid Release lineage admitted") }
    }

    @Test("Malformed and future native namespaces cannot fall through legacy classification", arguments: [
        #"{"format":"m3-native-session-operation","format":"other"}"#,
        #"{"f\u006frmat":"m3-native-session-oper\u0061tion","format":"other"}"#,
        #"{"format":"m3-native-session-operation",broken"#,
        #"{"format":"m3-native-session-future-v2"}"#
    ])
    func nativeNamespace(bytes: String) {
        let data = Data(bytes.utf8)
        #expect(M3NativeWire.isRoot(data))
        #expect(throws: (any Error).self) { _ = try M3NativeWire.decode(M3NativeSessionCommand.self, data) }
        #expect(!M3NativeWire.isRoot(Data(#"{"note":"m3-native-session-operation","format":"legacy"}"#.utf8)))
    }

    @Test("Canonical service constructor and all supported operations compile in Release") @MainActor
    func engineSurface() {
        let constructor: (M3ProductionExecutorAdmission, CoreDataM3DataRepository) throws -> M3NativeSessionOwner = {
            try .init(admission: $0, repository: $1)
        }
        let begin = M3NativeSessionOwner.beginOrRecover
        let actual = M3NativeSessionOwner.transitionActual
        let boundary = M3NativeSessionOwner.advanceAutomaticBoundary
        let cleanExit = M3NativeSessionOwner.cleanClose
        let retry = M3NativeSessionOwner.retry
        _ = (constructor, begin, actual, boundary, cleanExit, retry)
        #expect(M3NativeWire.requestFormat == "m3-native-session-operation")
    }

    private func sample(_ name: String) throws -> M3DataSnapshot {
        let raw = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_SESSION_RELEASE_MANIFEST"])
        #expect(raw.hasPrefix("/private/tmp/gl-native-session-release-"))
        let manifest = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: raw)))
        let path = try #require(manifest[name])
        #expect(path.hasPrefix("/private/tmp/gl-native-session-release-"))
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: path)))
    }
}
