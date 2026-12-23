#if DEBUG
// Every case uses CatalogFixture, whose owned V2/V3 examples and source-backup producer are Debug-only.
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 supported all-copy execution")
struct AllCopyCatalogTests {
    @Test("Real M3 plan, proposal and normalized bare reminder payloads survive strict authority and backup validation")
    @MainActor
    func typedProducers() throws {
        let f = try CatalogFixture(); defer { f.remove() }
        let day = SelectedDayPlanDate(year: 2026, month: 9, day: 1), source = UUID(), next = UUID()
        let service = PlanCommandService(store: M3SelectedDayPlanStore(repository: f.example.repository,
            timeZone: TimeZone(secondsFromGMT: 0)!), workdayProvider: CatalogWorkday())
        let plan = try service.save(blocks: [
            .init(id: source, kind: .focus, startMinute: 540, endMinute: 600, note: "Keep authored M3 plan"),
            .init(id: next, kind: .rest, startMinute: 600, endMinute: 615, note: "Keep M3 Rest")],
            for: day, expectedRevision: 0, within: CatalogWorkday().workday(for: day))
        let proposals = M3PlanProposalStore(repository: f.example.repository)
        _ = try PlanProposalService(planService: service, proposalStore: proposals).propose(.init(date: day, operation: .edit,
            block: .init(id: source, kind: .focus, startMinute: 540, endMinute: 600, note: "Keep original proposal bytes")))
        let reminders = M3SelectedDayPlanReminderOccurrenceStore(repository: f.example.repository)
        let coordinator = SelectedDayPlanReminderCoordinator(planService: service, timeZone: TimeZone(secondsFromGMT: 0)!,
                                                             occurrenceStore: reminders)
        try coordinator.refresh(at: ISO8601DateFormatter().date(from: "2026-09-01T10:00:00Z")!)
        coordinator.respond(.continueCurrent)
        let before = try f.example.repository.loadSnapshot()
        try #require(before.reminderDocuments.contains { $0.dateKey == day.storageKey })
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let after = try f.example.repository.loadSnapshot()
        #expect(after.planProposals == before.planProposals)
        #expect(after.reminderDocuments == before.reminderDocuments)
        let saved = try #require(after.planDocuments.first { $0.dateKey == day.storageKey })
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: saved.payload).blocks == plan.blocks)
        #expect(try f.files.verifiedBackup() == after)
        try f.example.close()
        let reopened = try f.reopenRepository()
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == after)
    }

    @Test("Real adapter provenance codecs remain exact; unsupported retained payloads block",
          arguments: ["supported", "unknownSchedule", "wrongRoutine", "eligibleOpaque"])
    func actualProvenance(_ shape: String) throws {
        let f = try CatalogFixture(); defer { f.remove() }
        let cutoff = HistoryRetentionLabScenario.cutoff
        let original = try JSONDecoder().decode(SessionSnapshot.self, from: #require(f.example.original.runtime?.session))
        let completed = (0..<2).map { index in
            let start = cutoff.addingTimeInterval(Double(10_000 + index * 1_000))
            return CompletedIntent(intent: Intent(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: .init(wallStartedAt: start, continuousStartedAt: .init(scopeID: UUID(), seconds: 0), plannedDuration: 60),
                workdayInstanceID: nil, routineOccurrenceID: index == 0 ? UUID() : nil,
                scheduleOccurrenceID: index == 1 ? .init(ruleID: UUID(), ruleRevision: 2, logicalLocalDate: "2026-09-14") : nil),
                endedAt: start.addingTimeInterval(60), reason: .completed)
        }
        var state = original.state; state.activeIntent = nil; state.completedIntents = completed
        let encodedByAdapter = try M3SessionSnapshotStore.actuals(from: .init(state: state,
            lastDurableObservation: original.lastDurableObservation, greatestTrustedWallTime: original.greatestTrustedWallTime,
            processLifecycle: original.processLifecycle, timeZoneIdentifier: original.timeZoneIdentifier))
        var object = try #require(try JSONSerialization.jsonObject(with: M3HistoryFiles.encode(f.example.original)) as? [String: Any])
        var actuals = try #require(object["actualIntervals"] as? [[String: Any]])
        var additions = try #require(try JSONSerialization.jsonObject(with: M3HistoryFiles.encode(encodedByAdapter)) as? [[String: Any]])
        if shape == "unknownSchedule" {
            let index = try #require(additions.firstIndex { ($0["provenanceKind"] as? String) == "schedule" })
            let encoded = try #require(additions[index]["provenancePayload"] as? String)
            let bytes = try #require(Data(base64Encoded: encoded))
            var payload = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            payload["actualHistory"] = ["at": 123]
            additions[index]["provenancePayload"] = try JSONSerialization.data(withJSONObject: payload).base64EncodedString()
        } else if shape == "wrongRoutine" {
            let index = try #require(additions.firstIndex { ($0["provenanceKind"] as? String) == "routine" })
            additions[index]["provenancePayload"] = Data("{\"id\":\"not-the-real-UUID-codec\"}".utf8).base64EncodedString()
        } else if shape == "eligibleOpaque" {
            let index = try #require(actuals.firstIndex { ($0["reasonCode"] as? String) == "example.bound" })
            actuals[index]["provenancePayload"] = Data("unknown old attached payload".utf8).base64EncodedString()
        }
        actuals += additions; object["actualIntervals"] = actuals
        let snapshot = try JSONDecoder().decode(M3DataSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        try f.example.repository.install(snapshot)
        let installed = try f.example.repository.loadSnapshot()
        let database = try Data(contentsOf: f.example.repository.storeURL)
        if shape == "supported" || shape == "eligibleOpaque" {
            _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
            let saved = try f.example.repository.loadSnapshot()
            #expect(encodedByAdapter.allSatisfy(saved.actualIntervals.contains))
            #expect(saved.actualIntervals.allSatisfy { !M3HistoryRetention.eligible($0, cutoff: cutoff) })
            #expect(try f.files.verifiedBackup() == saved)
        } else {
            #expect(throws: M3RetentionSupportedAuthority.Failure.self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
            #expect(try f.files.manifest() == nil)
            #expect(try f.example.repository.loadSnapshot() == installed)
            #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
        }
    }

    @Test("A digest-matching backup with unknown outer or nested payload fields is preserved and refused",
          arguments: ["outer", "configuration", "session", "plan"])
    func strictBackup(_ field: String) throws {
        let f = try CatalogFixture(); defer { f.remove() }
        _ = try f.example.service.commit(f.example.service.preview(at: HistoryRetentionLabScenario.now))
        let url = f.root.appending(path: M3HistoryRetention.backupFilename)
        var value = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        if field == "outer" { value["unknownIntervals"] = ["keep": true] }
        else {
            var snapshot = try #require(value["snapshot"] as? [String: Any])
            func change(_ encoded: String) throws -> String {
                let bytes = try #require(Data(base64Encoded: encoded))
                var payload = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                payload["unknownIntervals"] = ["keep": true]
                return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]).base64EncodedString()
            }
            if field == "plan" {
                var plans = try #require(snapshot["planDocuments"] as? [[String: Any]])
                plans[0]["payload"] = try change(try #require(plans[0]["payload"] as? String))
                snapshot["planDocuments"] = plans
            } else {
                var runtime = try #require(snapshot["runtime"] as? [String: Any])
                runtime[field] = try change(try #require(runtime[field] as? String)); snapshot["runtime"] = runtime
            }
            value["snapshot"] = snapshot
        }
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try bytes.write(to: url, options: .atomic)
        var manifest = try #require(try f.files.manifest())
        let digest = M3HistoryFiles.digest(bytes)
        manifest.backupDigest = digest; manifest.execution?.backupResultDigest = digest
        try f.files.writeManifest(manifest) // Digest/owner seal match; content still must pass independently.
        let database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: (any Error).self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
        #expect(try f.files.manifest()?.backupDigest == digest)
    }

    @Test("Real authored proposals and normalized reminder files preserve every byte through confirmed clear",
          arguments: ["headsUp", "pending", "final", "started", "skipped", "continued"])
    @MainActor
    func mixedProducers(_ state: String) async throws {
        let f = try CatalogFixture(); defer { f.remove() }
        try f.produce(state)
        let before = try f.preservedBytes()
        let metadata = try f.preservedObservations()
        let authority = try f.example.repository.loadSnapshot()
        let service = f.example.service
        let model = HistorySettingsModel(prepare: { try service.preview(at: HistoryRetentionLabScenario.now) },
                                         commit: { try service.commit($0) })
        await model.openPreview(); try #require(model.preview != nil)
        await model.confirm()
        #expect(model.error == nil && model.result != nil)
        let manifest = try #require(try f.files.manifest())
        #expect(manifest.version == 3 && manifest.completed && manifest.execution?.content != nil)
        #expect(manifest.execution?.content?.quarantineCount == f.example.original.quarantine.count)
        #expect(!String(decoding: try Data(contentsOf: f.root.appending(path: M3HistoryRetention.manifestFilename)), as: UTF8.self)
            .contains(HistoryRetentionLabScenario.deletedMarker))
        #expect(try f.preservedBytes() == before)
        #expect(try f.preservedObservations() == metadata)
        let after = try f.example.repository.loadSnapshot()
        #expect(after.runtime?.configuration == authority.runtime?.configuration)
        #expect(after.runtime?.onboarding == authority.runtime?.onboarding)
        #expect(after.plannedOccurrences == authority.plannedOccurrences)
        try f.expectSessionCopies()
        _ = try f.example.reopen()
        #expect(try f.preservedBytes() == before)
        #expect(try f.preservedObservations() == metadata)
        try f.expectSessionCopies()
    }

    @Test("Normalized reminder support requires the original same-generation plan and unchanged authored envelopes",
          arguments: ["minute", "revision", "generation", "proposalUnknown", "proposalDuplicate"])
    @MainActor
    func preservedFileRefusal(_ change: String) throws {
        let f = try CatalogFixture(); defer { f.remove() }
        try f.produce("pending")
        let generation = try #require(f.producedGeneration?.lastPathComponent)
        let base = change == "generation" ? f.root.appending(path: "legacy-json-backups/\(generation)") : f.root
        if change.hasPrefix("proposal") {
            let directory = base.appending(path: "selected-day-plans-v1/proposals-v1")
            let name = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first)
            let url = directory.appending(path: name)
            var text = try String(contentsOf: url, encoding: .utf8)
            if change == "proposalUnknown" { text.insert(contentsOf: "\"futureActual\":{\"at\":123},", at: text.index(after: text.startIndex)) }
            else {
                let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                let id = try #require(object["id"] as? String)
                text.insert(contentsOf: "\"id\":\"\(id)\",", at: text.index(after: text.startIndex))
            }
            try Data(text.utf8).write(to: url, options: .atomic)
        } else if change == "generation" {
            let directory = base.appending(path: "selected-day-plans-v1")
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".json") {
                let url = directory.appending(path: name)
                var document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                var plan = try #require(document["plan"] as? [String: Any])
                plan["revision"] = 7; document["plan"] = plan
                try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: url, options: .atomic)
            }
            // The matching original revision still exists at root; it must not
            // be borrowed to justify a different generation's reminder copy.
        } else {
            let url = base.appending(path: "selected-day-reminder-occurrences-v1/reminder-occurrences-2026-09-01.json")
            var document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var occurrences = try #require(document["occurrences"] as? [[String: Any]])
            occurrences[0][change == "minute" ? "latestMinute" : "planRevision"] = change == "minute" ? 600 : 7
            document["occurrences"] = occurrences
            try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: url, options: .atomic)
        }
        let bytes = try f.preservedBytes(), snapshot = try f.example.repository.loadSnapshot()
        let database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: (any Error).self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try f.files.manifest() == nil)
        #expect(try f.preservedBytes() == bytes)
        #expect(try f.example.repository.loadSnapshot() == snapshot)
        #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
    }

    @Test("Runtime rejects duplicate/future tokens while retaining the real producer's explicit nil encoding",
          arguments: ["duplicate", "futureSchema", "explicitNull"])
    func runtimeTokenRefusal(_ change: String) throws {
        let f = try CatalogFixture(); defer { f.remove() }
        var snapshot = try #require(try JSONSerialization.jsonObject(with: M3HistoryFiles.encode(f.example.original)) as? [String: Any])
        var runtime = try #require(snapshot["runtime"] as? [String: Any])
        let encoded = try #require(runtime["session"] as? String)
        let bytes = try #require(Data(base64Encoded: encoded))
        var text = try #require(String(data: bytes, encoding: .utf8))
        if change == "duplicate" {
            text.insert(contentsOf: "\"schemaVersion\":6,", at: text.index(after: text.startIndex))
        } else if change == "futureSchema" {
            text = text.replacingOccurrences(of: "\"schemaVersion\":6", with: "\"schemaVersion\":7")
        } else {
            var session = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var state = try #require(session["state"] as? [String: Any])
            try #require(state["historyDeletionAt"] is NSNull)
            state["historyDeletionAt"] = NSNull(); session["state"] = state
            text = try #require(String(data: JSONSerialization.data(withJSONObject: session, options: [.sortedKeys]), encoding: .utf8))
        }
        runtime["session"] = Data(text.utf8).base64EncodedString(); snapshot["runtime"] = runtime
        let candidate = try JSONDecoder().decode(M3DataSnapshot.self, from: JSONSerialization.data(withJSONObject: snapshot))
        // The normal structural repository boundary may already refuse the
        // future schema; either way no clear operation may reinterpret it.
        do { try f.example.repository.install(candidate) }
        catch { #expect(change == "futureSchema"); return }
        let database = try Data(contentsOf: f.example.repository.storeURL)
        if change == "explicitNull" {
            // SessionState's actual encoder uses encode(nil), unlike the
            // synthesized reminder optional. This is supported producer data.
            _ = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        } else {
            #expect(throws: M3RetentionSupportedAuthority.Failure.self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        }
        #expect(try f.files.manifest() == nil)
        #expect(try f.example.repository.loadSnapshot() == candidate)
        #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
    }

    @Test("New authority content refuses opaque retained fields before manifest or database mutation",
          arguments: ["configuration", "session", "actual", "lifecycle", "receipt", "event"])
    func unsupportedAuthority(_ field: String) throws {
        let f = try CatalogFixture(); defer { f.remove() }
        var object = try #require(try JSONSerialization.jsonObject(with: M3HistoryFiles.encode(f.example.original)) as? [String: Any])
        if field == "configuration" || field == "session" {
            var runtime = try #require(object["runtime"] as? [String: Any])
            let encoded = try #require(runtime[field] as? String)
            let bytes = try #require(Data(base64Encoded: encoded))
            var payload = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            payload["unknownRetainedHistory"] = ["at": 123]
            let changed = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            runtime[field] = changed.base64EncodedString(); object["runtime"] = runtime
            if field == "configuration" {
                let context = try M3HistoryTrackingContext(configuration: changed, anchorTimeZoneIdentifier: "America/Vancouver")
                try f.files.durableWrite(M3HistoryFiles.encode(context), to: f.root.appending(path: M3HistoryRetention.contextFilename))
            }
        } else if field == "actual" {
            var values = try #require(object["actualIntervals"] as? [[String: Any]])
            let index = try #require(values.firstIndex { ($0["kind"] as? String) == "away" })
            values[index]["evidencePayload"] = Data("opaque retained evidence".utf8).base64EncodedString()
            object["actualIntervals"] = values
        } else if field == "lifecycle" {
            object["lifecycleIntervals"] = try JSONSerialization.jsonObject(with: M3HistoryFiles.encode([
                M3LifecycleInterval(intervalID: UUID(), kind: .unknown,
                    startedAt: HistoryRetentionLabScenario.now, endedAt: nil,
                    reasonCode: "synthetic-current", evidencePayload: Data("opaque".utf8))]))
        } else if field == "receipt" {
            let id = UUID()
            object["actionReceipts"] = try JSONSerialization.jsonObject(with: M3HistoryFiles.encode([
                M3ActionReceipt(operationID: id,
                    requestData: M3HistoryFiles.encode(M3ActualTransition(operationID: id, at: HistoryRetentionLabScenario.now, start: nil)),
                    resultData: M3HistoryFiles.encode(M3ActualTransitionResult(endedExecutionID: nil, activeExecutionID: nil)))]))
        } else {
            object["actionEvents"] = try JSONSerialization.jsonObject(with: M3HistoryFiles.encode([
                M3ActionEvent(eventID: UUID(), idempotencyKey: UUID(), occurredAt: HistoryRetentionLabScenario.now,
                              kind: "unsupported-future-event", payload: Data("opaque".utf8))]))
        }
        let snapshot = try JSONDecoder().decode(M3DataSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        try f.example.repository.install(snapshot)
        let database = try Data(contentsOf: f.example.repository.storeURL)
        #expect(throws: M3RetentionSupportedAuthority.Failure.self) { try f.example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try f.files.manifest() == nil)
        #expect(try f.example.repository.loadSnapshot() == snapshot)
        #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
    }

    @Test("A real older v2 pending operation retains its original execution contract")
    func legacyV2Replay() throws {
        let f = try CatalogFixture(managed: false); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        let repository = f.example.repository, ownership = f.example.ownership
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
            let journal = try M3HistoryCopyJournal.freeze(capture, context: preview.context,
                cutoff: preview.retention.historyClearedBefore, priorBackupDigest: nil)
            try M3HistoryFiles(root: ownership.root, ownership: ownership).writeManifest(.init(version: 2,
                operationID: preview.id, retention: preview.retention, completed: false, backupDigest: nil, execution: journal))
        }
        _ = try f.example.reopen()
        #expect(try f.files.manifest()?.version == 2)
        #expect(try f.files.manifest()?.completed == true)
    }

    @Test("Replay recovers only its declared partial slots after validating every source/result",
          arguments: ["journal", "backup", "action", "renamedAction", "foreignOperation", "sourceChanged", "oversized"])
    func declaredStaging(_ shape: String) throws {
        let f = try CatalogFixture(); defer { f.remove() }
        let preview = try f.example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) {
            try f.example.service.commit(preview, fault: shape == "renamedAction" ? .afterCopyRename : .afterManifest)
        }
        let manifest = try #require(try f.files.manifest())
        let stages = try #require(manifest.execution?.staging)
        let path: String
        switch shape {
        case "journal": path = stages.journal
        case "backup": path = stages.backup
        case "foreignOperation": path = ".history-\(UUID().uuidString)-journal.stage"
        default: path = try #require(stages.actions.first?.slot)
        }
        let url = f.root.appending(path: path)
        let partial = shape == "oversized" ? Data(repeating: 120, count: M3RetentionPayloadInspection.maximumBytes + 1)
            : Data("partial owned staged bytes".utf8)
        try partial.write(to: url, options: .atomic)
        if shape == "sourceChanged" {
            let source = f.root.appending(path: "session-v1.json")
            var data = try Data(contentsOf: source); data.append(32); try data.write(to: source, options: .atomic)
        }
        let database = try Data(contentsOf: f.example.repository.storeURL)
        if ["foreignOperation", "sourceChanged", "oversized"].contains(shape) {
            // Managed reopen exposes the precise retention admission refusal;
            // the unchanged legacy bootstrap wrapper maps its own failures.
            if shape == "oversized" {
                #expect(throws: M3RetentionPreviewError.budgetExceeded(.fileBytes)) { try f.example.reopen() }
            } else {
                #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try f.example.reopen() }
            }
            #expect(try Data(contentsOf: url) == partial)
            #expect(try Data(contentsOf: f.example.repository.storeURL) == database)
            #expect(try f.files.manifest()?.completed == false)
        } else {
            _ = try f.example.reopen()
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(try f.files.manifest()?.operationID == preview.id)
            #expect(try f.files.manifest()?.completed == true)
        }
    }
}

@MainActor
extension CatalogFixture {
    func produce(_ state: String) throws {
        let producer = try M3HistoryExampleOwnership.create()
        defer { try? FileManager.default.removeItem(at: producer.root) }
        let configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let configurations = FileGentleLoopConfigurationStore(url: producer.root.appending(path: "configuration-v1.json"))
        try configurations.save(configuration); try configurations.save(configuration)
        let onboarding = FileOnboardingProgressStore(url: producer.root.appending(path: "onboarding-v1.json"))
        let progress = OnboardingProgress.fresh(configuration: configuration, launchAtLoginEnabled: false)
        try onboarding.save(progress); try onboarding.save(progress)
        let entitlement = FileEntitlementLedgerStore(url: producer.root.appending(path: "entitlement-v1.json"))
        try entitlement.save(.empty); try entitlement.save(.empty)
        try FileLocalDiagnosticsStorage(url: producer.root.appending(path: "diagnostics-v1.json")).save([
            .init(dayBucket: "2026-09-01", category: .lifecycle, reason: .launchRecovery, durationBucket: .underOneSecond)
        ])
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: #require(example.original.runtime?.session))
        func variant(_ count: Int) -> SessionSnapshot {
            var value = session.state; value.routineCompletedFocusCount = count
            return .init(state: value, lastDurableObservation: session.lastDurableObservation,
                greatestTrustedWallTime: session.greatestTrustedWallTime, processLifecycle: session.processLifecycle,
                timeZoneIdentifier: session.timeZoneIdentifier)
        }
        let sessions = FileSessionSnapshotStore(url: producer.root.appending(path: "session-v1.json"))
        try sessions.save(variant(21))
        let generationSession = try Data(contentsOf: producer.root.appending(path: "session-v1.json"))
        try sessions.save(variant(22)); try sessions.save(variant(23))
        let day = SelectedDayPlanDate(year: 2026, month: 9, day: 1)
        let plans = FileSelectedDayPlanStore(rootURL: producer.root.appending(path: "selected-day-plans-v1"))
        let service = PlanCommandService(store: plans, workdayProvider: CatalogWorkday())
        let source = UUID(), next = UUID()
        _ = try service.save(blocks: [
            .init(id: source, kind: .focus, startMinute: 540, endMinute: 600, note: "Authored past plan / preserve"),
            .init(id: next, kind: .rest, startMinute: 600, endMinute: 615, note: "Authored Rest")],
            for: day, expectedRevision: 0, within: CatalogWorkday().workday(for: day))
        let proposalService = PlanProposalService(planService: service,
            proposalStore: FilePlanProposalStore(rootURL: producer.root.appending(path: "selected-day-plans-v1/proposals-v1")))
        _ = try proposalService.propose(.init(date: day, operation: .edit,
            block: .init(id: source, kind: .focus, startMinute: 540, endMinute: 600, note: "Retained proposal / note")))
        let store = FileSelectedDayPlanReminderOccurrenceStore(rootURL: producer.root.appending(path: "selected-day-reminder-occurrences-v1"))
        let coordinator = SelectedDayPlanReminderCoordinator(planService: service, timeZone: TimeZone(secondsFromGMT: 0)!, occurrenceStore: store)
        let midnight = ISO8601DateFormatter().date(from: "2026-09-01T00:00:00Z")!
        if state == "final" { try coordinator.refresh(at: midnight.addingTimeInterval(600 * 60)) }
        try coordinator.refresh(at: midnight.addingTimeInterval(Double(state == "headsUp" ? 595 : state == "final" ? 605 : 600) * 60))
        if state == "started" { coordinator.respond(.startNext) }
        if state == "skipped" { coordinator.respond(.skipNext) }
        if state == "continued" { coordinator.respond(.continueCurrent) }
        try #require(try store.load(for: day).first?.latestMinute == nil)
        if let admission = example.repository.rootAdmission {
            let names = ["configuration-v1.json", "configuration-v1.backup.json", "onboarding-v1.json", "onboarding-v1.backup.json",
                         "session-v1.json", "session-v1.backup.json", "entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"]
            let primary = try Data(contentsOf: producer.root.appending(path: "session-v1.json"))
            try StorageRootAdmission.withCall(at: root, admission: admission) { _ in
                try M3AuthorityLock.withLock(at: root) {
                    for name in names {
                        try files.durableWrite(Data(contentsOf: producer.root.appending(path: name)), to: root.appending(path: name))
                    }
                    for directory in ["selected-day-plans-v1", "selected-day-reminder-occurrences-v1"] {
                        try FileManager.default.copyItem(at: producer.root.appending(path: directory), to: root.appending(path: directory))
                    }
                    try files.durableWrite(generationSession, to: root.appending(path: "session-v1.json"))
                }
            }
            producedGeneration = try M3DataBootstrap.backUpHistoryExampleSources(repository: example.repository,
                ownership: example.ownership, now: HistoryRetentionLabScenario.now)
            try StorageRootAdmission.withCall(at: root, admission: admission) { _ in
                try M3AuthorityLock.withLock(at: root) { try files.durableWrite(primary, to: root.appending(path: "session-v1.json")) }
            }
            let copies = try M3RetentionInventoryReader(repository: example.repository, ownership: example.ownership).sample()
            for entry in copies.inventory.entries where entry.role == .legacySession {
                sessionSources[entry.relativePath] = try Data(contentsOf: root.appending(path: entry.relativePath))
            }
            let backup = try Data(contentsOf: root.appending(path: "session-v1.backup.json"))
            #expect(Set([primary, backup, generationSession]).count == 3)
            return
        }
        // The existing freshly owned scenario already created a real-format generation.
        let generation = try #require(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "legacy-json-backups").path).first)
        producedGeneration = root.appending(path: "legacy-json-backups/\(generation)")
        for name in ["configuration-v1.json", "configuration-v1.backup.json", "onboarding-v1.json", "onboarding-v1.backup.json",
                     "session-v1.json", "session-v1.backup.json", "entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"] {
            let bytes = try Data(contentsOf: producer.root.appending(path: name))
            try bytes.write(to: root.appending(path: name), options: .atomic)
            if name.hasPrefix("session-") { sessionSources[name] = bytes }
            if name.hasPrefix("configuration-") || name.hasPrefix("onboarding-") {
                try bytes.write(to: root.appending(path: "legacy-json-backups/\(generation)/\(name)"), options: .atomic)
            }
        }
        let generationPath = "legacy-json-backups/\(generation)/session-v1.json"
        try generationSession.write(to: root.appending(path: generationPath), options: .atomic)
        sessionSources[generationPath] = generationSession
        try #require(Set(sessionSources.values).count == 3)
        for directory in ["selected-day-plans-v1", "selected-day-reminder-occurrences-v1"] {
            try FileManager.default.copyItem(at: producer.root.appending(path: directory), to: root.appending(path: directory))
            try FileManager.default.copyItem(at: producer.root.appending(path: directory),
                to: root.appending(path: "legacy-json-backups/\(generation)/\(directory)"))
        }
    }
}

final class CatalogFixture {
    let example: HistoryRetentionLabScenario
    var sessionSources: [String: Data] = [:]
    var producedGeneration: URL?
    var root: URL { example.ownership.root }
    var files: M3HistoryFiles { .init(root: root, ownership: example.ownership) }
    init(managed: Bool = true) throws { example = try HistoryRetentionLabScenario(managed: managed) }
    func reopenRepository() throws -> CoreDataM3DataRepository {
        let admission = example.repository.rootAdmission
        try example.repository.shutdown(); try admission?.close()
        let repository: CoreDataM3DataRepository
        if admission != nil {
            let joined = try #require(try StorageRootAdmission.join(at: root, role: .application))
            do { repository = try M3HistoryRetention.openManaged(ownership: example.ownership, admission: joined) }
            catch { try? joined.close(); throw error }
        } else {
            repository = try M3DataBootstrap.openHistoryExample(ownership: example.ownership, now: HistoryRetentionLabScenario.now).repository
        }
        example.service.replaceRepository(repository)
        return repository
    }
    func remove() {
        do { try example.close(); try FileManager.default.removeItem(at: root) }
        catch { Issue.record("Owned catalog fixture retained after close failure: \(root.path): \(error)") }
    }
    func preservedObservations() throws -> [M3RetentionCopyEntry] {
        let reader = try M3RetentionInventoryReader(repository: example.repository, ownership: example.ownership)
        return try reader.sample().inventory.entries.filter {
            [.configuration, .onboarding, .plan, .proposal, .reminderLedger, .entitlement, .diagnostics].contains($0.role)
        }
    }
    func expectSessionCopies() throws {
        for (path, bytes) in sessionSources {
            let before = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
            let after = try FileSessionSnapshotStore.decodeSnapshot(from: Data(contentsOf: root.appending(path: path)))
            #expect(after.state.completedIntents == before.state.completedIntents.filter { $0.endedAt > HistoryRetentionLabScenario.cutoff })
            var restored = after.state; restored.completedIntents = before.state.completedIntents
            #expect(restored == before.state)
            #expect(after.lastDurableObservation == before.lastDurableObservation)
            #expect(after.greatestTrustedWallTime == before.greatestTrustedWallTime)
        }
    }
    func preservedBytes() throws -> [String: Data] {
        var result: [String: Data] = [:]
        func walk(_ url: URL, _ prefix: String) throws {
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey]) {
                let path = prefix + child.lastPathComponent
                if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { try walk(child, path + "/") }
                else if path.contains("selected-day-plans-v1/") || path.contains("selected-day-reminder-occurrences-v1/")
                    || ["configuration-v1.json", "configuration-v1.backup.json", "onboarding-v1.json", "onboarding-v1.backup.json",
                        "entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"].contains(child.lastPathComponent) {
                    result[path] = try Data(contentsOf: child)
                }
            }
        }
        try walk(root, ""); return result
    }
}
struct CatalogWorkday: SelectedDayPlanWorkdayProviding {
    func workday(for date: SelectedDayPlanDate) -> SelectedDayPlanWorkday {
        .init(isEnabled: true, startMinute: 480, endMinute: 1_200)
    }
}
#endif
