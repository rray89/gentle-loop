#if DEBUG
// Every case uses the private V2 History example and/or Lab recovery/fault capability.
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 confirmed session copy execution", .serialized)
struct HistoryCopyExecutionTests {
    @Test("Producer entitlement primary/backup and diagnostics survive confirmation and same-ID replay exactly",
          arguments: [M3HistoryRetention.Fault.none, .afterManifest, .afterCopyRename])
    func auxiliaryPreservation(_ fault: M3HistoryRetention.Fault) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        try f.writeAuxiliaryFiles()
        let before = try f.auxiliaryObservation()
        let tree = try copyTree(f.root)
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(try copyTree(f.root) == tree)
        if fault == .none { _ = try f.example.service.commit(preview) }
        else {
            #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: fault) }
            #expect(try f.files.manifest()?.completed == false)
        }
        #expect(try f.auxiliaryObservation() == before)
        for entry in before { #expect(try Data(contentsOf: f.root.appending(path: entry.relativePath)) == tree[entry.relativePath]) }
        _ = try f.example.reopen()
        #expect(try f.files.manifest()?.operationID == preview.id)
        #expect(try f.files.manifest()?.completed == true)
        #expect(try f.auxiliaryObservation() == before)
        for entry in before { #expect(try Data(contentsOf: f.root.appending(path: entry.relativePath)) == tree[entry.relativePath]) }
        try f.expectCopies()
    }

    @Test("Admitted auxiliary names still reject malformed or unknown envelopes before publication",
          arguments: ["entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"], ["malformed", "unknown"])
    func auxiliaryInvalidContent(_ name: String, _ damage: String) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        try f.writeAuxiliaryFiles()
        let url = f.root.appending(path: name)
        if damage == "malformed" { try Data("bad envelope".utf8).write(to: url, options: .atomic) }
        else if name == "diagnostics-v1.json" {
            var values = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
            values[0]["unknownHistory"] = ["keep": true]
            try JSONSerialization.data(withJSONObject: values).write(to: url, options: .atomic)
        } else {
            var value = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            value["unknownHistory"] = ["keep": true]
            try JSONSerialization.data(withJSONObject: value).write(to: url, options: .atomic)
        }
        let before = try copyTree(f.root)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try copyTree(f.root) == before)
        #expect(try f.files.manifest() == nil)
    }

    @Test("Auxiliary preservation does not admit unknown top-level names or generation entitlement files",
          arguments: [false, true])
    func auxiliaryNameBoundary(inGeneration: Bool) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        try f.writeAuxiliaryFiles()
        let path: String
        if inGeneration {
            let session = try #require(f.sources.keys.first { $0.hasPrefix("legacy-json-backups/") })
            path = String(session.dropLast("session-v1.json".count)) + "entitlement-v1.json"
        } else { path = "entitlement-extra.json" }
        try Data(contentsOf: f.root.appending(path: "entitlement-v1.json")).write(to: f.root.appending(path: path))
        let before = try copyTree(f.root)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try copyTree(f.root) == before)
        #expect(try f.files.manifest() == nil)
    }

    @Test("Real primary, last-good backup and generation bytes execute through the existing Settings model")
    @MainActor
    func confirmedProducerCopies() async throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let other = try HistoryRetentionLabScenario(); defer { try? other.clearOwnedExample() }
        let otherBefore = try copyTree(other.ownership.root)
        let initial = try f.example.repository.loadSnapshot(), service = f.example.service
        let model = HistorySettingsModel(prepare: { try service.preview(at: HistoryRetentionLabScenario.now) },
                                         commit: { try service.commit($0) })
        await model.openPreview()
        try #require(model.preview != nil)
        let before = try copyTree(f.root)
        model.cancel()
        #expect(try copyTree(f.root) == before)
        await model.openPreview(); await model.confirm()
        #expect(model.error == nil && model.result != nil)
        let manifest = try #require(try f.files.manifest())
        #expect(manifest.version == 2 && manifest.completed)
        let journal = try #require(manifest.execution)
        #expect(journal.entries.filter { $0.action == .session }.count == 3)
        #expect(journal.entries.filter { $0.action == .remove }.map(\.path) == ["session-v1.corrupt-example.json"])
        #expect(!String(decoding: try Data(contentsOf: f.root.appending(path: M3HistoryRetention.manifestFilename)), as: UTF8.self)
            .contains("completedIntents"))
        try f.expectCopies()
        let cleared = try f.example.reopen()
        #expect(cleared.runtime?.configuration == initial.runtime?.configuration)
        #expect(cleared.plannedOccurrences == initial.plannedOccurrences)
        #expect(try copyTree(other.ownership.root) == otherBefore)
    }

    @Test("The existing Lab runner and real Settings surface model use the same execution chain")
    @MainActor
    func labRunner() async throws {
        let lab = HistoryRetentionLabSession()
        await lab.open()
        try #require(lab.history.isAvailable)
        await lab.history.openPreview(); await lab.history.confirm()
        #expect(lab.history.result != nil && lab.history.error == nil)
        await lab.reopen()
        #expect(lab.evidence.hasPrefix("Reopened: 3 records remain"))
        try await lab.clear()
    }

    @Test("The same operation converges across manifest, transaction, rename, backup and completion interruptions",
          arguments: [M3HistoryRetention.Fault.afterManifest, .duringAuthority, .afterAuthority, .beforeBackup,
                      .beforeSanitization, .afterCopyRename, .afterBackup, .beforeCompleted])
    func interruptedReplay(_ fault: M3HistoryRetention.Fault) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: fault) }
        let pending = try #require(try f.files.manifest())
        #expect(!pending.completed && pending.operationID == preview.id)
        _ = try f.example.reopen()
        try f.expectCopies()
        let completed = try #require(try f.files.manifest())
        #expect(completed.completed && completed.operationID == pending.operationID)
        let before = try copyTree(f.root)
        _ = try f.example.reopen()
        #expect(try copyTree(f.root) == before)
    }

    @Test("Pending replay rejects changed, missing, replaced and unlisted source evidence before opening",
          arguments: ["changed", "missing", "replacement", "new-file", "new-directory"])
    func changedEvidence(_ kind: String) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: .afterManifest) }
        try f.example.close()
        let url = f.root.appending(path: "session-v1.json")
        switch kind {
        case "changed": try Data("changed-source".utf8).write(to: url, options: .atomic)
        case "missing": try FileManager.default.removeItem(at: url)
        case "replacement": try #require(f.sources["session-v1.json"]).write(to: url, options: .atomic)
        case "new-file": try Data("unlisted".utf8).write(to: f.root.appending(path: "configuration-v1.backup.json"))
        default: try FileManager.default.createDirectory(at: f.root.appending(path: "unknown-dir"), withIntermediateDirectories: false)
        }
        let bytes = try copyTree(f.root)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: f.example.ownership, now: HistoryRetentionLabScenario.now)
        }
        #expect(try copyTree(f.root) == bytes)
        #expect(try f.files.manifest()?.completed == false)
    }

    @Test("Journal source/result substitution and old/unknown protocols cannot downgrade execution",
          arguments: ["source-result", "result-source", "coherent-noop", "v1", "future", "unknown-field"])
    func journalTampering(_ kind: String) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: .afterManifest) }
        try f.example.close()
        let url = f.root.appending(path: M3HistoryRetention.manifestFilename)
        var value = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        if kind == "v1" {
            value["version"] = 1; value.removeValue(forKey: "execution"); value.removeValue(forKey: "seal")
        } else if kind == "future" { value["version"] = 99 }
        else if kind == "unknown-field" { value["ignoredExecution"] = "must not be ignored" }
        else {
            var execution = try #require(value["execution"] as? [String: Any])
            var entries = try #require(execution["entries"] as? [[String: Any]])
            let index = try #require(entries.firstIndex { ($0["action"] as? String) == "session" })
            entries[index][kind == "source-result" ? "sourceDigest" : "resultDigest"] =
                entries[index][kind == "source-result" ? "resultDigest" : "sourceDigest"]
            if kind == "coherent-noop" {
                let removed = try #require(entries[index]["removed"] as? [Int])
                let retained = try #require(entries[index]["retained"] as? [Int])
                entries[index]["retained"] = zip(removed, retained).map(+)
                entries[index]["removed"] = [0, 0, 0, 0]
            }
            execution["entries"] = entries; value["execution"] = execution
        }
        var tampered = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        if kind == "coherent-noop" {
            let decoded = try JSONDecoder().decode(M3HistoryRecoveryManifest.self, from: tampered)
            try decoded.validate() // Valid hashes/counts/shape alone cannot attest the transformation.
            tampered = try M3HistoryFiles.encode(decoded) // Exact canonical representation; keep the OLD seal.
        }
        try tampered.write(to: url, options: .atomic)
        if kind == "v1" {
            // Old metadata remains readable evidence, never an execution permit.
            #expect(try f.files.validatedRetentionEvidence(storeRetention: nil, allowsPendingRequest: true)?.version == 1)
        }
        let bytes = try copyTree(f.root)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: f.example.ownership, now: HistoryRetentionLabScenario.now)
        }
        #expect(try copyTree(f.root) == bytes)
    }

    @Test("A copy write error leaves the source intact and pending, with no parser-to-remove fallback")
    func writeFailure() throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: CocoaError(.fileWriteOutOfSpace)) { try f.example.service.commit(preview, fault: .copyWriteFailure) }
        #expect(try f.files.manifest()?.completed == false)
        for (path, bytes) in f.sources { #expect(try Data(contentsOf: f.root.appending(path: path)) == bytes) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).allSatisfy { !$0.hasPrefix(".history-write-") })
        _ = try f.example.reopen()
        try f.expectCopies()
    }

    @Test("Manifest write failures cannot commit authority or copies; a pending result-write failure retries",
          arguments: [M3HistoryRetention.Fault.manifestWriteFailure, .resultJournalWriteFailure])
    func manifestWriteFailure(_ fault: M3HistoryRetention.Fault) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let snapshot = try f.example.repository.loadSnapshot()
        let database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: CocoaError(.fileWriteOutOfSpace)) { try f.example.service.commit(preview, fault: fault) }
        #expect(try f.example.repository.loadSnapshot() == snapshot)
        #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
        for (path, bytes) in f.sources { #expect(try Data(contentsOf: f.root.appending(path: path)) == bytes) }
        if fault == .manifestWriteFailure {
            #expect(try f.files.manifest() == nil)
            // Staging changed the directory observation: obtain fresh consent.
            #expect(throws: M3HistoryRetentionError.stalePreview) { try f.example.service.commit(preview) }
            _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        } else {
            #expect(try f.files.manifest()?.execution?.authorityResultDigest == nil)
            _ = try f.example.reopen()
        }
        try f.expectCopies()
    }

    @Test("An unchanged supported copy retains its exact bytes and inode while other copies execute")
    func unchangedCopy() throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let url = f.root.appending(path: "session-v1.backup.json")
        let original = try FileSessionSnapshotStore.decodeSnapshot(from: #require(f.sources["session-v1.backup.json"]))
        var state = original.state
        state.completedIntents.removeAll { $0.endedAt <= HistoryRetentionLabScenario.cutoff }
        let retained = SessionSnapshot(state: state, lastDurableObservation: original.lastDurableObservation,
            greatestTrustedWallTime: original.greatestTrustedWallTime, processLifecycle: original.processLifecycle,
            timeZoneIdentifier: original.timeZoneIdentifier)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(retained)
        try bytes.write(to: url, options: .atomic)
        let metadata = try FileManager.default.attributesOfItem(atPath: url.path)
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
            == metadata[.systemFileNumber] as? NSNumber)
        let entry = try #require(try f.files.manifest()?.execution?.entries.first { $0.path == "session-v1.backup.json" })
        #expect(entry.sourceDigest == entry.resultDigest && entry.removed == [0, 0, 0, 0])
        _ = try f.example.reopen()
    }

    @Test("Unsupported source content is preserved and blocks the actual clear before any manifest",
          arguments: ["malformed", "old-schema", "unknown-field"])
    func unsupportedSource(_ kind: String) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let url = f.root.appending(path: "session-v1.json")
        if kind == "malformed" { try Data("unreadable".utf8).write(to: url, options: .atomic) }
        else {
            var value = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            if kind == "old-schema" { value["schemaVersion"] = 5 } else { value["unrecognizedHistory"] = [] }
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: url, options: .atomic)
        }
        let before = try copyTree(f.root)
        #expect(throws: (any Error).self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try copyTree(f.root) == before)
        #expect(try f.files.manifest() == nil)
        #expect(try f.example.repository.loadSnapshot() == f.example.original)
    }

    @Test("Source or authority changes after confirmation sampling refuse before manifest publication",
          arguments: [false, true])
    func staleConfirmation(changeAuthority: Bool) throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        if changeAuthority {
            let old = f.example.original
            try f.example.repository.install(M3DataSnapshot(plannedOccurrences: old.plannedOccurrences,
                actualIntervals: old.actualIntervals, runtime: old.runtime, quarantine: [],
                planDocuments: old.planDocuments, reminderDocuments: old.reminderDocuments,
                actionReceipts: old.actionReceipts, lifecycleIntervals: old.lifecycleIntervals,
                actionEvents: old.actionEvents, deviceIdentities: old.deviceIdentities,
                retentionState: old.retentionState, planProposals: old.planProposals))
        } else {
            try #require(f.sources["session-v1.json"]).write(to: f.root.appending(path: "session-v1.json"), options: .atomic)
        }
        let before = try copyTree(f.root)
        #expect(throws: M3HistoryRetentionError.stalePreview) { try f.example.service.commit(preview) }
        #expect(try copyTree(f.root) == before)
        #expect(try f.files.manifest() == nil)
    }

    @Test("A genuinely confirmed newer operation accepts its recorded prior backup and replays its higher cutoff")
    func newerConfirmedOperation() throws {
        let f = try CopyExecutionFixture(); defer { f.remove() }
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let beforeBackup = try Data(contentsOf: f.root.appending(path: M3HistoryRetention.backupFilename))
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now.addingTimeInterval(7 * 86_400))
        #expect(preview.retention.historyClearedBefore > HistoryRetentionLabScenario.cutoff)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: .afterManifest) }
        #expect(try f.files.manifest()?.execution?.priorBackupDigest == M3HistoryFiles.digest(beforeBackup))
        let reopened = try f.example.reopen()
        #expect(reopened.retentionState == preview.retention)
        #expect(reopened.actualIntervals.allSatisfy { $0.endedAt == nil })
        for path in f.sources.keys {
            #expect(try FileSessionSnapshotStore.decodeSnapshot(from: Data(contentsOf: f.root.appending(path: path)))
                .state.completedIntents.isEmpty)
        }
    }

    @Test("A peer changing authority before maintenance admission makes the sampled confirmation stale")
    func peerBeforeAdmission() throws {
        let f = try CopyExecutionFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let peer = try CoreDataM3DataRepository.open(storeURL: f.example.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let service = f.example.service
        let worker = RetentionTestWorker { _ = try service.commit(preview) }
        defer {
            safeToClean = worker.join(timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining owned root \(f.root.path)")
        }
        try peer.withHistoryAccess { snapshot in
            try worker.start()
            try #require(worker.started.wait(timeout: .now() + 5) == .success)
            #expect(worker.wait(timeout: .now() + 0.15) == .timedOut)
            try peer.install(.init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
                runtime: snapshot.runtime, quarantine: [], planDocuments: snapshot.planDocuments,
                reminderDocuments: snapshot.reminderDocuments, actionReceipts: snapshot.actionReceipts,
                lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: snapshot.actionEvents,
                deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState,
                planProposals: snapshot.planProposals))
        }
        try #require(worker.wait(timeout: .now() + 5) == .success)
        #expect(worker.error as? M3HistoryRetentionError == .stalePreview)
        #expect(try f.files.manifest() == nil)
        for (path, bytes) in f.sources { #expect(try Data(contentsOf: f.root.appending(path: path)) == bytes) }
    }

    @Test("Owned maintenance uses physical root and same-instance admission")
    func maintenanceAdmission() throws {
        let ownership = try M3HistoryExampleOwnership.create()
        let repository = try CoreDataM3DataRepository.open(storeURL: ownership.root.appending(path: M3DataBootstrap.storeFilename))
        defer { try? repository.shutdown(); try? FileManager.default.removeItem(at: ownership.root) }
        try Data().write(to: ownership.root.appending(path: ".selected-day-plans-v1.lock"))
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            _ = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
        }
        #expect(throws: M3RetentionReaderError.nestedAuthorityLease) {
            try repository.withHistoryAccess { _ in
                try repository.withOwnedHistoryMaintenance(ownership: ownership) { _, _ in () }
            }
        }
        let other = try M3HistoryExampleOwnership.create()
        let otherRepository = try CoreDataM3DataRepository.open(storeURL: other.root.appending(path: M3DataBootstrap.storeFilename))
        defer { try? otherRepository.shutdown(); try? FileManager.default.removeItem(at: other.root) }
        try Data().write(to: other.root.appending(path: ".selected-day-plans-v1.lock"))
        let otherReader = try M3RetentionInventoryReader(repository: otherRepository, ownership: other)
        try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            #expect(throws: M3RetentionReaderError.repositoryUnavailable) {
                try otherReader.captureOwnedHistory(snapshot: snapshot, under: lease)
            }
        }
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) {
            try repository.withOwnedHistoryMaintenance(ownership: other) { _, _ in () }
        }
        let fd = open(ownership.root.appending(path: ".selected-day-plans-v1.lock").path, O_RDWR)
        try #require(fd >= 0); defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: M3RetentionReaderError.leaseBusy("legacy")) {
            try repository.withOwnedHistoryMaintenance(ownership: ownership) { _, _ in () }
        }
        flock(fd, LOCK_UN)
        try repository.withOwnedHistoryMaintenance(ownership: ownership) { _, _ in () }
    }
}

private final class CopyExecutionFixture {
    let example: HistoryRetentionLabScenario
    let sources: [String: Data]
    var root: URL { example.ownership.root }
    var files: M3HistoryFiles { .init(root: root, ownership: example.ownership) }

    init() throws {
        example = try HistoryRetentionLabScenario()
        let producer = try M3HistoryExampleOwnership.create()
        defer { try? FileManager.default.removeItem(at: producer.root) }
        let store = FileSessionSnapshotStore(url: producer.root.appending(path: "session-v1.json"))
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: #require(example.original.runtime?.session))
        func variant(_ count: Int) -> SessionSnapshot {
            var state = session.state; state.routineCompletedFocusCount = count
            let start = HistoryRetentionLabScenario.cutoff.addingTimeInterval(-60)
            let crossing = CompletedIntent(intent: Intent(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: .init(wallStartedAt: start, continuousStartedAt: .init(scopeID: UUID(), seconds: 0),
                                   plannedDuration: 120)), endedAt: start.addingTimeInterval(120), reason: .completed)
            state.completedIntents.insert(crossing, at: 2)
            return .init(state: state, lastDurableObservation: session.lastDurableObservation,
                greatestTrustedWallTime: session.greatestTrustedWallTime, processLifecycle: session.processLifecycle,
                timeZoneIdentifier: session.timeZoneIdentifier)
        }
        try store.save(variant(7)); try store.save(variant(8))
        let primary = try Data(contentsOf: producer.root.appending(path: "session-v1.json"))
        let backup = try Data(contentsOf: producer.root.appending(path: "session-v1.backup.json"))
        try store.save(variant(9))
        let generations = example.ownership.root.appending(path: "legacy-json-backups")
        let generation = try #require(try FileManager.default.contentsOfDirectory(atPath: generations.path).first)
        sources = ["session-v1.json": primary, "session-v1.backup.json": backup,
            "legacy-json-backups/\(generation)/session-v1.json": try Data(contentsOf: producer.root.appending(path: "session-v1.json"))]
        for (path, bytes) in sources { try bytes.write(to: example.ownership.root.appending(path: path), options: .atomic) }
    }

    func expectCopies() throws {
        for (path, original) in sources {
            let before = try FileSessionSnapshotStore.decodeSnapshot(from: original)
            let after = try FileSessionSnapshotStore.decodeSnapshot(from: Data(contentsOf: root.appending(path: path)))
            #expect(after.state.completedIntents == before.state.completedIntents.filter { $0.endedAt > HistoryRetentionLabScenario.cutoff })
            var restored = after.state; restored.completedIntents = before.state.completedIntents
            #expect(restored == before.state)
            #expect(after.lastDurableObservation == before.lastDurableObservation)
            #expect(after.greatestTrustedWallTime == before.greatestTrustedWallTime)
        }
    }

    func writeAuxiliaryFiles() throws {
        let store = FileEntitlementLedgerStore(url: root.appending(path: "entitlement-v1.json"))
        try store.save(.empty); try store.save(.empty) // The real second save produces its last-good backup.
        try FileLocalDiagnosticsStorage(url: root.appending(path: "diagnostics-v1.json")).save([
            .init(dayBucket: "2026-09-01", category: .lifecycle, reason: .launchRecovery,
                  durationBucket: .underOneSecond)
        ])
    }

    func auxiliaryObservation() throws -> [M3RetentionCopyEntry] {
        let reader = try M3RetentionInventoryReader(repository: example.repository, ownership: example.ownership)
        return try example.repository.withOwnedHistoryMaintenance(ownership: example.ownership) { snapshot, lease in
            let sample = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
            return sample.authority.copies.inventory.entries.filter {
                ["entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"].contains($0.relativePath)
            }
        }
    }

    func remove() { try? example.close(); try? FileManager.default.removeItem(at: root) }
}

private func copyTree(_ root: URL) throws -> [String: Data] {
    var values: [String: Data] = [:]
    func visit(_ directory: URL, _ prefix: String) throws {
        for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) {
            let path = prefix + child.lastPathComponent
            if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { try visit(child, path + "/") }
            else { values[path] = try Data(contentsOf: child) }
        }
    }
    try visit(root, "")
    return values
}
#endif
