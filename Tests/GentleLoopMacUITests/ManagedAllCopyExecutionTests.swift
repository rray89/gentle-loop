#if DEBUG
// Every case uses managed Lab ownership, Debug copy producers or transition fault injection.
import CryptoKit
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 managed all-copy confirmed execution")
struct ManagedAllCopyExecutionTests {
    @Test("Appending receipts cannot authorize alteration or removal of a previous producer unit",
          arguments: [false, true])
    func priorUnitTamper(_ remove: Bool) throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let url = f.root.appending(path: M3RetentionCopyRegistry.filename)
        var value = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var units = try #require(value["units"] as? [[String: Any]])
        let index = try #require(units.firstIndex { ($0["producer"] as? String) == "ownedExampleSession" })
        if remove { units.remove(at: index) }
        else {
            var members = try #require(units[index]["members"] as? [[String: Any]])
            var metadata = try #require(members[0]["metadata"] as? [String: Any])
            metadata["changedSeconds"] = try #require(metadata["changedSeconds"] as? Int64) + 1
            members[0]["metadata"] = metadata; units[index]["members"] = members
        }
        value["units"] = units
        var changed = try JSONDecoder().decode(M3RetentionCopyRegistry.self, from: JSONSerialization.data(withJSONObject: value))
        changed.seal = nil
        let key = SymmetricKey(data: try Data(contentsOf: f.root.appending(path: ".history-example-owner")))
        changed.seal = try HMAC<SHA256>.authenticationCode(for: M3HistoryFiles.encode(changed), using: key)
            .map { String(format: "%02x", $0) }.joined()
        let bytes = try M3HistoryFiles.encode(changed), manifest = try f.files.manifestBytes()
        try bytes.write(to: url, options: .atomic)
        let snapshot = try f.example.repository.loadSnapshot()
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try f.files.manifestBytes() == manifest)
        #expect(try f.example.repository.loadSnapshot() == snapshot)
    }

    @Test("Real successor producers may append new retired units while prior absence proofs remain exact",
          arguments: ["store", "generation"])
    func subsequentProducer(_ producer: String) throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        if producer == "store" {
            _ = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: f.example.ownership,
                admission: #require(f.example.repository.rootAdmission), snapshot: f.example.repository.loadSnapshot())
        } else {
            _ = try M3DataBootstrap.backUpHistoryExampleSources(repository: f.example.repository,
                ownership: f.example.ownership, now: HistoryRetentionLabScenario.now)
        }
        let registry = try Data(contentsOf: f.root.appending(path: M3RetentionCopyRegistry.filename))
        for generation in 3...4 {
            _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
            #expect(f.example.repository.rootAdmission?.stamp.generation == UInt64(generation))
            #expect(try Data(contentsOf: f.root.appending(path: M3RetentionCopyRegistry.filename)) == registry)
            _ = try f.example.reopen()
        }
    }

    @Test("Three distinct confirmed operations retain the original explicit retired-copy absence proof")
    func successiveRetirement() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let admission = try #require(f.example.repository.rootAdmission)
        _ = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: f.example.ownership,
            admission: admission, snapshot: f.example.original)
        let source = try Data(contentsOf: f.root.appending(path: "session-v1.json"))
        try f.writeActive(Data("owned retired unsupported generation".utf8), name: "session-v1.json")
        _ = try M3DataBootstrap.backUpHistoryExampleSources(repository: f.example.repository,
            ownership: f.example.ownership, now: HistoryRetentionLabScenario.now)
        try f.writeActive(source, name: "session-v1.json")
        let registryBytes = try Data(contentsOf: f.root.appending(path: M3RetentionCopyRegistry.filename))
        var operations = Set<UUID>()
        for generation in 2...4 {
            let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
            try #require(operations.insert(preview.id).inserted)
            _ = try f.example.service.commit(preview)
            #expect(f.example.repository.rootAdmission?.stamp.generation == UInt64(generation))
            #expect(try Data(contentsOf: f.root.appending(path: M3RetentionCopyRegistry.filename)) == registryBytes)
            _ = try f.example.reopen()
        }
        let manifest = try #require(try f.files.manifest())
        let removals = try #require(manifest.execution?.catalog?.units.filter { $0.action == .remove })
        #expect(Set(removals.map(\.producer)) == [.ownedExampleSession, .ownedExampleStore, .legacyBootstrap])
        for path in removals.flatMap(\.members) {
            #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: path).path))
        }
    }

    @Test("Successor ordinary plan writes reopen without pretending they are part of the previous completion")
    @MainActor
    func successorWrites() throws {
        let f = try CatalogFixture(); defer { f.remove() }
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let prior = try f.files.manifestBytes()
        let service = PlanCommandService(store: M3SelectedDayPlanStore(repository: f.example.repository,
            timeZone: TimeZone(secondsFromGMT: 0)!), workdayProvider: CatalogWorkday())
        let day = SelectedDayPlanDate(year: 2099, month: 1, day: 5)
        let plan = try service.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 540,
            endMinute: 600, note: "Keep the successor generation's authored plan")], for: day,
            expectedRevision: 0, within: CatalogWorkday().workday(for: day))
        let expected = try f.example.repository.loadSnapshot()
        let reopened = try f.reopenRepository()
        #expect(try reopened.loadSnapshot() == expected)
        #expect(try f.files.manifestBytes() == prior)
        #expect(reopened.rootAdmission?.stamp.generation == 2)
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let after = try f.example.repository.loadSnapshot()
        let saved = try #require(after.planDocuments.first { $0.dateKey == day.storageKey })
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: saved.payload).blocks == plan.blocks)
        #expect(f.example.repository.rootAdmission?.stamp.generation == 3)
    }

    @Test("A resealed prior receipt cannot seed a new clear when it differs from the Core completion digest")
    func priorReceiptTamper() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let manifest = try #require(try f.files.manifest())
        var value = try #require(JSONSerialization.jsonObject(with: M3HistoryFiles.encode(manifest)) as? [String: Any])
        var journal = try #require(value["execution"] as? [String: Any])
        var entries = try #require(journal["entries"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { ($0["action"] as? String) == "preserve" })
        entries[index]["reason"] = "edited-prior-receipt"
        journal["entries"] = entries; value["execution"] = journal
        try f.files.writeManifest(JSONDecoder().decode(M3HistoryRecoveryManifest.self,
            from: JSONSerialization.data(withJSONObject: value)))
        let bytes = try f.files.manifestBytes(), snapshot = try f.example.repository.loadSnapshot()
        #expect(throws: M3HistoryRetentionError.invalidManifest) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try f.files.manifestBytes() == bytes)
        #expect(try f.example.repository.loadSnapshot() == snapshot)
    }

    @Test("Directory synchronization failure remains pending even when all copy actions are already at their result")
    func directoryDurability() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let hook = M3HistoryExecutionHooks { event in
            if case .directorySync = event { throw CocoaError(.fileWriteUnknown) }
        }
        #expect(throws: (any Error).self) { try f.example.service.commit(preview, fault: .none, hooks: hook) }
        let manifest = try #require(try f.files.manifest())
        #expect(!manifest.completed && manifest.execution?.authorityResultDigest != nil)
        for entry in manifest.execution!.entries where entry.action == .session {
            #expect(M3HistoryFiles.digest(try Data(contentsOf: f.root.appending(path: entry.path))) == entry.resultDigest)
        }
        #expect(try f.example.reopen().actualIntervals.count == 3)
        #expect(f.example.repository.rootAdmission?.completedHistory?.binding.operationID == preview.id)
    }

    @Test("Executing recovery preserves pending evidence for a missing or unknown journal and new or replaced sources",
          arguments: ["missing", "version", "newEntry", "replacedSource"])
    func pendingRefusal(_ change: String) throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: .afterAuthority) }
        let manifestURL = f.root.appending(path: M3HistoryRetention.manifestFilename)
        let witness: URL
        switch change {
        case "missing":
            try FileManager.default.removeItem(at: manifestURL)
            witness = f.root.appending(path: StorageRootAdmission.namespace + "/state.json")
        case "version":
            var value = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
            value["version"] = 4
            try JSONSerialization.data(withJSONObject: value).write(to: manifestURL, options: .atomic)
            witness = manifestURL
        case "newEntry":
            witness = f.root.appending(path: "unregistered-history.json")
            try Data("preserve unknown history".utf8).write(to: witness)
        default:
            // Equal payload bytes do not preserve the originally frozen inode.
            witness = f.root.appending(path: "session-v1.json")
            try Data(contentsOf: witness).write(to: witness, options: .atomic)
        }
        let evidence = try Data(contentsOf: witness), database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: (any Error).self) { try f.example.reopen() }
        #expect(try Data(contentsOf: witness) == evidence)
        #expect(try Data(contentsOf: f.root.appending(path: M3DataBootstrap.storeFilename)) == database)
        #expect(try f.files.manifestBytes().map { String(decoding: $0, as: UTF8.self).contains("\"completed\":true") } != true)
    }

    @Test("Real content completion retries each exact interrupted ready transition once",
          arguments: [StorageRootAdmission.TransitionFault.afterBinding, .afterStaging, .afterRename, .afterStateSync])
    func readyTransition(_ fault: StorageRootAdmission.TransitionFault) throws {
        let f = try ManagedCatalogFixture(); var retain = false
        defer { if !retain { f.remove() } }
        let owner = try #require(f.example.repository.rootAdmission)
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        owner.setTransitionFaultForTesting(fault, ready: true)
        do {
            _ = try f.example.service.commit(preview)
            Issue.record("Expected the exact injected ready interruption")
        } catch StorageRootAdmissionError.unavailable {
            // Expected fault after the exact ready transition was published.
        } catch {
            retain = true
            let state = try? String(contentsOf: f.root.appending(path: StorageRootAdmission.namespace + "/state.json"), encoding: .utf8)
            Issue.record("Unexpected managed ready error \(error); retained \(f.root.path), state \(state ?? "unreadable")")
            try? f.example.close()
            throw error
        }
        #expect(try f.files.manifest()?.completed == true)
        #expect(FileManager.default.fileExists(atPath: f.root.appending(path: StorageRootAdmission.namespace + "/state.transition").path))
        let result = try f.example.reopen()
        #expect(result.actualIntervals.count == 3)
        #expect(f.example.repository.rootAdmission?.completedHistory?.binding.operationID == preview.id)
        #expect(f.example.repository.rootAdmission?.stamp.generation == owner.stamp.generation + 1)
        #expect(try f.example.reopen() == result)
        #expect(f.example.repository.rootAdmission?.stamp.generation == owner.stamp.generation + 1)
    }

    @Test("A live command attachment blocks retired-store removal until it actually closes")
    func peerAttachment() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let owner = try #require(f.example.repository.rootAdmission)
        let id = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: f.example.ownership,
            admission: owner, snapshot: f.example.original)
        let registry = try #require(try M3RetentionCopyRegistry.load(at: f.root))
        let retired = try #require(registry.units.first { $0.id == id })
        let peer = try #require(try StorageRootAdmission.join(at: f.root, role: .command))
        let repository = try CoreDataM3DataRepository.open(storeURL: f.example.repository.storeURL, admission: peer)
        defer { try? repository.shutdown(); try? peer.close() }
        #expect(try repository.loadSnapshot() == f.example.original)
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let before = try Data(contentsOf: repository.storeURL)
        #expect(throws: StorageRootAdmissionError.busy) { try f.example.service.commit(preview) }
        #expect(try Data(contentsOf: repository.storeURL) == before)
        #expect(FileManager.default.fileExists(atPath: f.root.appending(path: retired.path).path))
        #expect(try f.files.manifest()?.completed == false)
        try repository.shutdown(); try peer.close()
        let after = try f.example.reopen()
        #expect(after.actualIntervals.count == 3)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: retired.path).path))
        #expect(f.example.repository.rootAdmission?.completedHistory?.binding.operationID == preview.id)
    }

    @Test("A valid owner seal cannot retarget the frozen source-to-result journal relation")
    func boundJournalTamper() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(preview, fault: .afterAuthority) }
        let manifest = try #require(try f.files.manifest())
        var object = try #require(JSONSerialization.jsonObject(with: M3HistoryFiles.encode(manifest)) as? [String: Any])
        var execution = try #require(object["execution"] as? [String: Any])
        var entries = try #require(execution["entries"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { ($0["action"] as? String) == "session" && $0["sourceDigest"] as? String != $0["resultDigest"] as? String })
        entries[index]["sourceDigest"] = String(repeating: "a", count: 64)
        execution["entries"] = entries; object["execution"] = execution
        let changed = try JSONDecoder().decode(M3HistoryRecoveryManifest.self, from: JSONSerialization.data(withJSONObject: object))
        try f.files.writeManifest(changed)
        let evidence = try #require(try f.files.manifestBytes()), database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: M3HistoryRetentionError.invalidManifest) { try f.example.reopen() }
        #expect(try f.files.manifestBytes() == evidence)
        #expect(try Data(contentsOf: f.root.appending(path: M3DataBootstrap.storeFilename)) == database)
    }

    @Test("Foreign and previous-generation confirmations do not mutate either root")
    func requestBinding() throws {
        let f = try ManagedCatalogFixture(), other = try ManagedCatalogFixture()
        defer { f.remove(); other.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let stale = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let bytes = try Data(contentsOf: other.example.repository.storeURL)
        #expect(throws: (any Error).self) { try other.example.service.commit(preview) }
        #expect(try Data(contentsOf: other.example.repository.storeURL) == bytes)
        #expect(try other.files.manifest() == nil)
        _ = try f.example.service.commit(preview)
        let completed = try #require(try f.files.manifestBytes())
        #expect(throws: (any Error).self) { try f.example.service.commit(stale) }
        #expect(try f.files.manifestBytes() == completed)
        #expect(try other.example.repository.loadSnapshot() == other.example.original)
    }

    @Test("Pre-action abort preserves the prior completed operation and advances only an aborted generation")
    func priorCompletedAbort() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let first = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        _ = try f.example.service.commit(first)
        let before = try f.example.repository.loadSnapshot(), manifest = try f.files.manifestBytes()
        let second = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try f.example.service.commit(second, fault: .afterPending) }
        #expect(try f.example.reopen() == before)
        #expect(try f.files.manifestBytes() == manifest)
        #expect(f.example.repository.rootAdmission?.completedHistory?.binding.operationID == first.id)
        #expect(f.example.repository.rootAdmission?.abortedHistoryOperationID == second.id)
        #expect(f.example.repository.rootAdmission?.stamp.generation == 3)
        #expect(throws: (any Error).self) { try f.example.service.commit(second) }
    }

    @Test("Managed confirmed clear preserves six real reminder states, authored files and three distinct session copies",
          arguments: ["headsUp", "pending", "final", "started", "skipped", "continued"])
    @MainActor
    func mixedProducers(_ state: String) async throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        try f.produceMixed(state)
        let before = try f.preserved()
        let snapshots = try f.sessionCopies()
        let authority = try f.example.repository.loadSnapshot()
        let service = f.example.service
        let model = HistorySettingsModel(prepare: { try service.preview(at: HistoryRetentionLabScenario.now) },
                                         commit: { try service.commit($0) })
        await model.openPreview(); try #require(model.preview != nil)
        await model.confirm(); try #require(model.result != nil && model.error == nil)
        #expect(try f.preserved() == before)
        let after = try f.example.repository.loadSnapshot()
        #expect(after.runtime?.configuration == authority.runtime?.configuration)
        #expect(after.runtime?.onboarding == authority.runtime?.onboarding)
        #expect(after.plannedOccurrences == authority.plannedOccurrences)
        try f.expectSessions(snapshots)
        _ = try f.example.reopen()
        #expect(try f.preserved() == before)
        try f.expectSessions(snapshots)
        // A subsequent confirmation understands already rewritten/removed
        // registered members; the immutable producer registry is not rewritten.
        let generation = f.example.repository.rootAdmission!.stamp.generation
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        #expect(f.example.repository.rootAdmission?.stamp.generation == generation + 1)
        #expect(try f.preserved() == before)
    }

    @Test("Settings confirmation clears registered session copies and transfers exactly one root generation")
    @MainActor
    func confirmedClear() async throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let oldRepository = f.example.repository
        let sourceStamp = try #require(oldRepository.rootAdmission?.stamp)
        let source = try oldRepository.loadSnapshot()
        let registryBytes = try Data(contentsOf: f.root.appending(path: M3RetentionCopyRegistry.filename))
        let service = f.example.service
        let model = HistorySettingsModel(prepare: { try service.preview(at: HistoryRetentionLabScenario.now) },
                                         commit: { try service.commit($0) })
        await model.openPreview()
        let preview = try #require(model.preview)
        await model.confirm()
        try #require(model.error == nil && model.result != nil)
        let result = try f.example.repository.loadSnapshot()
        #expect(result.actualIntervals.count == 3)
        #expect(result.runtime?.configuration == source.runtime?.configuration)
        #expect(result.plannedOccurrences == source.plannedOccurrences)
        #expect(f.example.repository.rootAdmission?.stamp.generation == sourceStamp.generation + 1)
        #expect(f.example.repository.rootAdmission?.completedHistory?.binding.operationID == preview.id)
        #expect(throws: (any Error).self) { try oldRepository.loadSnapshot() }
        #expect(try Data(contentsOf: f.root.appending(path: M3RetentionCopyRegistry.filename)) == registryBytes)
        let manifest = try #require(try f.files.manifest())
        #expect(manifest.completed && manifest.rootBinding?.rootID == sourceStamp.rootID)
        #expect(manifest.execution?.catalog?.units.count == 2)
        #expect(try f.files.verifiedBackup() == result)
        #expect(try f.example.reopen() == result)
        let repeated = try f.example.service.commit(preview)
        #expect(repeated.removedCount == 0)
        #expect(f.example.repository.rootAdmission?.stamp.generation == sourceStamp.generation + 1)
    }

    @Test("Actual SDK create and close receipt authorizes only its registered retired store under real EX")
    func retiredStore() throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let admission = try #require(f.example.repository.rootAdmission)
        let id = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: f.example.ownership,
            admission: admission, snapshot: f.example.original)
        let registry = try #require(try M3RetentionCopyRegistry.load(at: f.root))
        let unit = try #require(registry.units.first { $0.id == id })
        #expect(unit.state == .retired && unit.closedStoreDigests?.count == 1)
        try #require(FileManager.default.fileExists(atPath: f.root.appending(path: unit.path).path))
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        _ = try f.example.service.commit(preview)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: unit.path).path))
        let manifest = try #require(try f.files.manifest())
        #expect(manifest.execution?.entries.first { $0.path == unit.path }?.reason == "owned-retired-closed-store")
        _ = try f.example.reopen()
        #expect(f.example.repository.rootAdmission?.completedHistory?.binding.operationID == preview.id)
    }

    @Test("Only a producer-registered retired generation may remove unsupported session content",
          arguments: ["malformed", "oldSchema", "unknownField"])
    func retiredUnsupported(_ shape: String) throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let url = f.root.appending(path: "session-v1.json")
        let original = try Data(contentsOf: url)
        let bad: Data
        if shape == "malformed" { bad = Data("retired-private-history {".utf8) }
        else {
            var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            if shape == "oldSchema" { object["schemaVersion"] = 5 }
            else { object["unknownActualHistory"] = "retired-private-history" }
            bad = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        try f.writeActive(bad, name: "session-v1.json")
        let generation = try M3DataBootstrap.backUpHistoryExampleSources(repository: f.example.repository,
            ownership: f.example.ownership, now: HistoryRetentionLabScenario.now)
        try f.writeActive(original, name: "session-v1.json")
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        _ = try f.example.service.commit(preview)
        #expect(!FileManager.default.fileExists(atPath: generation.path))
        let manifest = try #require(try f.files.manifest())
        #expect(manifest.execution?.catalog?.units.contains { $0.path.hasSuffix(generation.lastPathComponent)
            && $0.action == .remove && $0.reason == "owned-retired-unsupported-content" } == true)
        let bytes = try #require(try f.files.manifestBytes())
        #expect(!String(decoding: bytes, as: UTF8.self).contains("retired-private-history"))
        _ = try f.example.reopen()
    }

    @Test("Unknown, active, replaced or extra members never gain removal authority from their name",
          arguments: ["unregisteredStore", "extraCompanion", "active", "sourceChanged", "missingUnrecorded", "unknownOrphan"])
    func ownershipRefusal(_ change: String) throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let admission = try #require(f.example.repository.rootAdmission)
        var witness: URL
        if change == "unregisteredStore" {
            let receipt = try CoreDataM3DataRepository.produceManagedRetiredCopy(ownership: f.example.ownership,
                admission: admission, copyID: UUID(), snapshot: f.example.original, registerProducing: { _ in })
            witness = f.root.appending(path: receipt.producer.relativePath)
        } else if change == "extraCompanion" {
            let id = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: f.example.ownership,
                admission: admission, snapshot: f.example.original)
            witness = f.root.appending(path: "gentle-loop-v1.sqlite.pre-v2-\(id.uuidString).sqlite-wal")
            try Data("unregistered companion".utf8).write(to: witness)
        } else if change == "active" {
            let id = UUID(), generation = f.root.appending(path: "legacy-json-backups/2026-09-18T18-00-00Z-\(id.uuidString)")
            try StorageRootAdmission.withCall(at: f.root, admission: admission) { _ in
                try M3AuthorityLock.withLock(at: f.root) {
                    try M3RetentionCopyRegistry.beginLegacyGeneration(at: f.root, generation: generation, id: id)
                }
            }
            witness = f.root.appending(path: M3RetentionCopyRegistry.filename)
        } else if change == "sourceChanged" {
            let registry = try #require(try M3RetentionCopyRegistry.load(at: f.root))
            let generation = try #require(registry.units.first { $0.producer == .legacyBootstrap })
            witness = f.root.appending(path: generation.path + "/session-v1.json")
            try Data(contentsOf: witness).write(to: witness, options: .atomic)
        } else if change == "missingUnrecorded" {
            try FileManager.default.removeItem(at: f.root.appending(path: "session-v1.corrupt-example.json"))
            witness = f.root.appending(path: M3RetentionCopyRegistry.filename)
        } else {
            witness = f.root.appending(path: ".history-write-\(UUID().uuidString)")
            try Data("unknown orphan".utf8).write(to: witness)
        }
        let bytes = try Data(contentsOf: witness), database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: (any Error).self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: M3HistoryRetention.manifestFilename).path))
        #expect(try Data(contentsOf: witness) == bytes)
        #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
        #expect(admission.pendingHistory == nil)
        #expect(try f.example.repository.loadSnapshot() == f.example.original)
    }

    @Test("Interrupted managed operation reopens its bound journal or explicitly aborts unchanged preparing sources",
          arguments: [M3HistoryRetention.Fault.afterPending, .afterManifest, .afterAuthority, .afterBackup,
                      .afterCopyRename, .afterRemove, .beforeCompleted, .beforeReady, .manifestWriteFailure,
                      .copyWriteFailure, .resultJournalWriteFailure, .duringAuthority])
    func interrupted(_ fault: M3HistoryRetention.Fault) throws {
        let f = try ManagedCatalogFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: (any Error).self) { try f.example.service.commit(preview, fault: fault) }
        let snapshot = try f.example.reopen()
        let admission = try #require(f.example.repository.rootAdmission)
        if fault == .afterPending || fault == .manifestWriteFailure {
            #expect(snapshot == f.example.original)
            #expect(admission.abortedHistoryOperationID == preview.id)
            #expect(admission.completedHistory == nil)
            #expect(throws: (any Error).self) { try f.example.service.commit(preview) }
            _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        } else {
            #expect(snapshot.actualIntervals.count == 3)
            #expect(admission.completedHistory?.binding.operationID == preview.id)
            #expect(try f.files.manifest()?.completed == true)
        }
    }
}

private final class ManagedCatalogFixture {
    let example: HistoryRetentionLabScenario
    var root: URL { example.ownership.root }
    var files: M3HistoryFiles { .init(root: root, ownership: example.ownership) }
    init() throws { example = try HistoryRetentionLabScenario(managed: true) }
    func writeActive(_ bytes: Data, name: String) throws {
        let admission = try #require(example.repository.rootAdmission)
        try StorageRootAdmission.withCall(at: root, admission: admission) { _ in
            try M3AuthorityLock.withLock(at: root) { try files.durableWrite(bytes, to: root.appending(path: name)) }
        }
    }
    struct Preserved: Equatable {
        let entries: [M3RetentionCopyEntry]
        let bytes: [String: Data]
    }
    func preserved() throws -> Preserved {
        let entries = try M3RetentionInventoryReader(repository: example.repository, ownership: example.ownership)
            .sample().inventory.entries.filter {
                [.configuration, .onboarding, .plan, .proposal, .reminderLedger, .entitlement, .diagnostics].contains($0.role)
            }
        return .init(entries: entries, bytes: try Dictionary(uniqueKeysWithValues: entries.map {
            ($0.relativePath, try Data(contentsOf: root.appending(path: $0.relativePath)))
        }))
    }
    func sessionCopies() throws -> [String: Data] {
        let entries = try M3RetentionInventoryReader(repository: example.repository, ownership: example.ownership)
            .sample().inventory.entries.filter { $0.role == .legacySession }
        return try Dictionary(uniqueKeysWithValues: entries.map {
            ($0.relativePath, try Data(contentsOf: root.appending(path: $0.relativePath)))
        })
    }
    func expectSessions(_ before: [String: Data]) throws {
        for (path, bytes) in before {
            let original = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
            let actual = try FileSessionSnapshotStore.decodeSnapshot(from: Data(contentsOf: root.appending(path: path)))
            #expect(actual.state.completedIntents == original.state.completedIntents.filter { $0.endedAt > HistoryRetentionLabScenario.cutoff })
            var restored = actual.state; restored.completedIntents = original.state.completedIntents
            #expect(restored == original.state)
            #expect(actual.lastDurableObservation == original.lastDurableObservation)
            #expect(actual.greatestTrustedWallTime == original.greatestTrustedWallTime)
        }
    }
    @MainActor
    func produceMixed(_ state: String) throws {
        let producer = try CatalogFixture(managed: false); defer { producer.remove() }
        try producer.produce(state)
        let names = ["configuration-v1.json", "configuration-v1.backup.json", "onboarding-v1.json", "onboarding-v1.backup.json",
                     "session-v1.json", "session-v1.backup.json", "entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"]
        let admission = try #require(example.repository.rootAdmission)
        let generationSource = try #require(producer.sessionSources.first { $0.key.hasPrefix("legacy-json-backups/") }?.value)
        let primary = try Data(contentsOf: producer.root.appending(path: "session-v1.json"))
        try StorageRootAdmission.withCall(at: root, admission: admission) { _ in
            try M3AuthorityLock.withLock(at: root) {
                for name in names {
                    try files.durableWrite(Data(contentsOf: producer.root.appending(path: name)), to: root.appending(path: name))
                }
                for directory in ["selected-day-plans-v1", "selected-day-reminder-occurrences-v1"] {
                    try FileManager.default.copyItem(at: producer.root.appending(path: directory), to: root.appending(path: directory))
                }
                try files.durableWrite(generationSource, to: root.appending(path: "session-v1.json"))
            }
        }
        let generation = try M3DataBootstrap.backUpHistoryExampleSources(repository: example.repository,
            ownership: example.ownership, now: HistoryRetentionLabScenario.now)
        try StorageRootAdmission.withCall(at: root, admission: admission) { _ in
            try M3AuthorityLock.withLock(at: root) { try files.durableWrite(primary, to: root.appending(path: "session-v1.json")) }
        }
        let backup = try Data(contentsOf: root.appending(path: "session-v1.backup.json"))
        #expect(Set([primary, backup, try Data(contentsOf: generation.appending(path: "session-v1.json"))]).count == 3)
        _ = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: example.ownership,
            admission: admission, snapshot: example.original)
    }
    func remove() {
        do { try example.close(); try FileManager.default.removeItem(at: root) }
        catch { Issue.record("Owned managed fixture retained after close failure: \(root.path): \(error)") }
    }
}
#endif
