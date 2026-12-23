#if DEBUG
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("B01 strict retained-plan readers")
struct M3B01StrictReaderCompatibilityTests {
    @Test("Supported authority inspection preserves noncanonical evidenced plan bytes")
    func supportedAuthority() throws {
        let f = try B01StrictReaderFixture(); defer { f.remove() }
        let original = f.snapshot
        let payload = try #require(original.planDocuments.first?.payload)
        #expect(try payload != M3HistoryFiles.encode(f.plan))
        for phase in [M3RetentionSupportedAuthority.Phase.beforeClear, .completed] {
            let result = try M3RetentionSupportedAuthority.inspect(original, cutoff: f.cutoff, phase: phase)
            #expect(try result.snapshotDigest == M3HistoryCopyJournal.snapshotDigest(original))
        }
        #expect(original.planDocuments.first?.payload == payload)
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: payload) == f.plan)

        let unknown = try f.changingPayload("unknownPlanField")
        try CoreDataM3DataRepository.validateHistorySnapshot(unknown)
        #expect(throws: M3RetentionSupportedAuthority.Failure.unsupportedField("plan.payload")) {
            try M3RetentionSupportedAuthority.inspect(unknown, cutoff: f.cutoff, phase: .completed)
        }
        #expect(unknown.planDocuments.first?.payload != payload)
    }

    @Test("Real copy capture and catalog retain supported evidence without reencoding")
    func supportedCopies() throws {
        let f = try B01StrictReaderFixture(); defer { f.remove() }
        let envelope = try f.fileEnvelope(f.snapshot)
        try f.writeCopies(primary: envelope, backup: envelope)
        let before = try f.catalog.preservedBytes()
        let capture = try f.captureCopies()
        let plans = capture.authority.copies.inventory.entries.filter { $0.role == .plan }
        #expect(plans.count == 2)
        for entry in plans {
            #expect(entry.issues.isEmpty && entry.payload == .supportedPreservedData)
            #expect(capture.sources[entry.relativePath] == envelope)
            #expect(entry.digest == M3HistoryFiles.digest(envelope))
        }
        try M3RetentionCopyCatalog.validatePreservedCopies(capture)
        #expect(try f.catalog.preservedBytes() == before)
        #expect(try f.catalog.files.manifest() == nil)
    }

    @Test("Same-date same-revision copies cannot lose or disagree on evidence",
          arguments: ["missingEvidence", "differentEvidence", "unsupportedVersion", "unknownPlanField"])
    func conflictingCopies(_ fault: String) throws {
        let f = try B01StrictReaderFixture(); defer { f.remove() }
        let changed = try f.changingPayload(fault)
        try f.writeCopies(primary: f.fileEnvelope(f.snapshot), backup: f.fileEnvelope(changed))
        let before = try f.catalog.preservedBytes()
        let capture = try f.captureCopies()
        let plans = capture.authority.copies.inventory.entries.filter { $0.role == .plan }
        #expect(plans.count == 2)
        if fault == "missingEvidence" || fault == "differentEvidence" {
            // Both documents are individually supported. Only their full-plan
            // equality at the copy catalog can reject this revision conflict.
            #expect(plans.allSatisfy { $0.issues.isEmpty && $0.payload == .supportedPreservedData })
            let other = try JSONDecoder().decode(SelectedDayPlan.self, from: #require(changed.planDocuments.first?.payload))
            #expect(other.date == f.plan.date && other.revision == f.plan.revision)
            #expect(other.blocks == f.plan.blocks && other.resolutionEvidence != f.plan.resolutionEvidence)
        }
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) {
            try M3RetentionCopyCatalog.validatePreservedCopies(capture)
        }
        #expect(try f.catalog.preservedBytes() == before)
        #expect(try f.catalog.files.manifest() == nil)
    }

    @Test("Strict backup roundtrip retains evidenced payload bytes and checks its outer digest")
    func supportedBackupAndDigest() throws {
        let f = try B01StrictReaderFixture(); defer { f.remove() }
        let journal = try f.readOnlyJournal()
        let digest = try f.catalog.files.writeVerifiedBackup(f.snapshot, strict: true)
        let bytes = try Data(contentsOf: f.backupURL)
        #expect(digest == M3HistoryFiles.digest(bytes))
        try f.publishReaderManifest(journal: journal, digest: digest)
        #expect(try f.catalog.files.manifest()?.version == 3)
        let preserved = try f.catalog.files.verifiedBackup()
        #expect(preserved == f.snapshot)
        #expect(preserved.planDocuments == f.snapshot.planDocuments)
        let preservedPayload = try #require(preserved.planDocuments.first?.payload)
        #expect(try JSONDecoder().decode(SelectedDayPlan.self,
            from: preservedPayload).resolutionEvidence == f.plan.resolutionEvidence)

        var changed = bytes; changed.append(32) // Still valid JSON, but not the promised bytes.
        try f.writeBackup(changed)
        let manifest = try f.catalog.files.manifestBytes()
        #expect(throws: M3HistoryRetentionError.verificationFailed) { try f.catalog.files.verifiedBackup() }
        #expect(try Data(contentsOf: f.backupURL) == changed)
        #expect(try f.catalog.files.manifestBytes() == manifest)
        #expect(try f.catalog.example.repository.loadSnapshot() == f.authorityBefore)
    }

    @Test("Matching backup digest cannot hide unsupported evidence or ignored inner plan fields",
          arguments: ["unsupportedVersion", "unknownEvidenceField", "unknownPlanField"])
    func matchingDigestInnerRefusal(_ fault: String) throws {
        let f = try B01StrictReaderFixture(); defer { f.remove() }
        let journal = try f.readOnlyJournal()
        let supportedDigest = try f.catalog.files.writeVerifiedBackup(f.snapshot, strict: true)
        try f.publishReaderManifest(journal: journal, digest: supportedDigest)
        let originalBytes = try Data(contentsOf: f.backupURL)
        let originalManifest = try f.catalog.files.manifestBytes()
        let candidate = try f.changingPayload(fault)
        if fault == "unknownPlanField" {
            // The ordinary plan decoder ignores this top-level field. This
            // case must reach strict inner payload coverage, not merely the
            // evidence type's own closed decoder.
            let ordinary = try JSONDecoder().decode(SelectedDayPlan.self,
                from: #require(candidate.planDocuments.first?.payload))
            #expect(ordinary == f.plan)
            try CoreDataM3DataRepository.validateHistorySnapshot(candidate)
        }
        #expect(throws: (any Error).self) {
            try f.catalog.files.writeVerifiedBackup(candidate, strict: true)
        }
        #expect(try Data(contentsOf: f.backupURL) == originalBytes)
        #expect(try f.catalog.files.manifestBytes() == originalManifest)

        let bytes = try M3HistoryFiles.encode(B01ReaderBackup(version: 1, snapshot: candidate))
        try f.writeBackup(bytes)
        let digest = M3HistoryFiles.digest(bytes)
        try f.publishReaderManifest(journal: journal, digest: digest)
        let manifest = try f.catalog.files.manifestBytes()
        #expect(try f.catalog.files.manifest()?.backupDigest == digest)
        if fault == "unknownPlanField" {
            #expect(throws: M3RetentionSupportedAuthority.Failure.unsupportedField("plan.payload")) {
                try f.catalog.files.verifiedBackup()
            }
        } else {
            #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try f.catalog.files.verifiedBackup() }
        }
        #expect(try Data(contentsOf: f.backupURL) == bytes)
        #expect(try f.catalog.files.manifestBytes() == manifest)
        #expect(try f.catalog.example.repository.loadSnapshot() == f.authorityBefore)
    }
}

private struct B01ReaderBackup: Encodable {
    let version: Int
    let snapshot: M3DataSnapshot
}

/// Fresh synthetic roots only. These tests never execute clear, replay, restore
/// or an app. The completed envelope below is a reader fixture, not evidence of
/// a completed root operation or permission to install its backup.
private final class B01StrictReaderFixture {
    let catalog: CatalogFixture
    let authorityBefore: M3DataSnapshot
    let snapshot: M3DataSnapshot
    let plan: SelectedDayPlan
    let cutoff = HistoryRetentionLabScenario.cutoff
    let operationID = UUID()
    var backupURL: URL { catalog.root.appending(path: M3HistoryRetention.backupFilename) }

    init() throws {
        catalog = try CatalogFixture()
        authorityBefore = try catalog.example.repository.loadSnapshot()
        let zone = try #require(TimeZone(identifier: "America/Vancouver"))
        let date = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 18, minute: 0))
        }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
            scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600,
            note: "Preserve exact authored bytes / B01", startPolicyOverride: .askFirst, askFirstGraceOverride: 300)
        plan = SelectedDayPlan(date: date, revision: 3, blocks: [block],
            tombstonedBlockIDs: [UUID()], resolutionEvidence: .init(anchorTimeZoneIdentifier: zone.identifier,
                timeZoneDatabaseVersion: TimeZone.timeZoneDataVersion))
        let deviceID = UUID()
        snapshot = M3DataSnapshot(plannedOccurrences: [
            .init(occurrenceID: block.id, dateKey: date.storageKey, planRevision: plan.revision, kind: .focus,
                startsAt: try SelectedDayPlanTime.instant(on: date, minute: block.startMinute, in: zone),
                endsAt: try SelectedDayPlanTime.instant(on: date, minute: block.endMinute, in: zone),
                anchorTimeZoneIdentifier: zone.identifier)
        ], actualIntervals: [], runtime: .init(deviceID: deviceID, configuration: try M3HistoryFiles.encode(configuration),
            session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [],
            planDocuments: [.init(dateKey: date.storageKey, payload: try Self.formatted(M3HistoryFiles.encode(plan)))],
            deviceIdentities: [.init(deviceID: deviceID, createdAt: cutoff)],
            retentionState: .init(historyClearedBefore: cutoff, sampledTimeZoneIdentifier: zone.identifier,
                configurationRevision: configuration.revision, resolutionCode: "iso-monday-first"))
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
    }

    func changingPayload(_ fault: String) throws -> M3DataSnapshot {
        let originalPayload = try #require(snapshot.planDocuments.first?.payload)
        var object = try #require(JSONSerialization.jsonObject(with: originalPayload) as? [String: Any])
        var evidence = try #require(object["resolutionEvidence"] as? [String: Any])
        switch fault {
        case "missingEvidence": object.removeValue(forKey: "resolutionEvidence")
        case "unknownPlanField": object["futureRetainedHistory"] = ["at": 123, "keep": true]
        default:
            if fault == "unsupportedVersion" { evidence["version"] = 999 }
            else if fault == "unknownEvidenceField" { evidence["futureRetainedHistory"] = ["at": 123] }
            else { evidence["timeZoneDatabaseVersion"] = "different-historical-database" }
            object["resolutionEvidence"] = evidence
        }
        return M3DataSnapshot(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
            runtime: snapshot.runtime, quarantine: snapshot.quarantine,
            planDocuments: [.init(dateKey: plan.date.storageKey,
                payload: try Self.formatted(JSONSerialization.data(withJSONObject: object)))],
            deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState)
    }

    func fileEnvelope(_ value: M3DataSnapshot) throws -> Data {
        let payload = try #require(value.planDocuments.first?.payload)
        let object = try JSONSerialization.jsonObject(with: payload)
        return try Self.formatted(JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "plan": object]))
    }

    func writeCopies(primary: Data, backup: Data) throws {
        let root = catalog.root, files = catalog.files
        try StorageRootAdmission.withCall(at: root, admission: catalog.example.repository.rootAdmission) { _ in
            try M3AuthorityLock.withLock(at: root) {
                let directory = root.appending(path: "selected-day-plans-v1")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try files.durableWrite(primary, to: directory.appending(path: "selected-day-2026-09-16.json"))
                try files.durableWrite(backup, to: directory.appending(path: "selected-day-2026-09-16.backup.json"))
            }
        }
    }

    func captureCopies() throws -> M3RetentionSessionSourceCapture {
        let repository = catalog.example.repository, ownership = catalog.example.ownership
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        return try repository.withOwnedHistoryMaintenance(ownership: ownership) { current, lease in
            try reader.captureOwnedHistory(snapshot: current, under: lease)
        }
    }

    func readOnlyJournal() throws -> M3HistoryCopyJournal {
        let repository = catalog.example.repository, ownership = catalog.example.ownership
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        let operationID = operationID, cutoff = cutoff
        return try repository.withOwnedHistoryMaintenance(ownership: ownership) { current, lease in
            let context = try M3HistoryTrackingContext(configuration: #require(current.runtime?.configuration),
                anchorTimeZoneIdentifier: "America/Vancouver")
            let capture = try reader.captureOwnedHistory(snapshot: current, under: lease)
            return try M3HistoryCopyJournal.freeze(capture, context: context, cutoff: cutoff,
                priorBackupDigest: nil, supportedContent: true, operationID: operationID,
                registry: M3RetentionCopyRegistry.load(at: ownership.root),
                coordination: M3HistoryRetention.coordinationFiles(repository))
        }
    }

    func publishReaderManifest(journal: M3HistoryCopyJournal, digest: String) throws {
        var execution = journal
        execution.authorityResultDigest = try M3HistoryCopyJournal.snapshotDigest(snapshot)
        execution.backupResultDigest = digest
        var manifest = M3HistoryRecoveryManifest(version: 3, operationID: operationID,
            retention: try #require(snapshot.retentionState), completed: true, backupDigest: digest, execution: execution)
        manifest.rootBinding = .init(try #require(catalog.example.repository.rootAdmission?.stamp))
        try catalog.files.writeManifest(manifest)
    }

    func writeBackup(_ bytes: Data) throws { try catalog.files.durableWrite(bytes, to: backupURL) }
    func remove() { catalog.remove() }

    private static func formatted(_ bytes: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: bytes)
        var result = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        result.append(contentsOf: [10, 32, 10])
        return result
    }
}
#endif
