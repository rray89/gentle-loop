import CoreData
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 coherent session-copy content preview", .serialized)
struct CoherentCopyPreviewTests {
    let cutoff = Date(timeIntervalSince1970: 1_789_344_000)

    @Test("Real primary, backup and generation bytes compose after capture without modifying the tree")
    func realCopiesAndReuse() throws {
        let f = try PreviewFixture(); defer { f.remove() }
        try f.store.save(session(counter: 1)); try f.store.save(session(counter: 2))
        try f.write(f.generation + "/session-v1.backup.json", f.bytes("session-v1.backup.json"))
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let before = try f.tree(), ordinary = try reader.sampleAuthority()
        let preview = try reader.previewSessionCopies(cutoff: cutoff)
        #expect(preview.authority == ordinary && preview.cutoff == cutoff)
        #expect(preview.entries.map(\.observation) == ordinary.copies.inventory.entries)
        #expect(preview.authority.copies.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        let sessions = preview.entries.filter { $0.observation.role == .legacySession }
        #expect(sessions.count == 3)
        for entry in sessions {
            let (plan, bytes) = try candidate(entry)
            let source = try f.bytes(entry.observation.relativePath)
            let original = try FileSessionSnapshotStore.decodeSnapshot(from: source)
            let selected = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
            #expect(selected.state.completedIntents == Array(original.state.completedIntents.suffix(1)))
            #expect(selected.state.activeIntent == original.state.activeIntent)
            #expect(selected.state.pendingScheduleOccurrence == original.state.pendingScheduleOccurrence)
            #expect(selected.state.routineCompletedFocusCount == original.state.routineCompletedFocusCount)
            #expect(plan.observation.sample == ordinary.copies.inventory)
            #expect(plan.observation.entry.requiredProof.contains(.copyProvenance))
            #expect(plan.observation.entry.requiredProof.contains(.nestedHistoryClassification))
            try M3RetentionSessionCopyPlanner.verify(plan, observation: plan.observation, source: source, cutoff: cutoff)
        }
        for _ in 0..<3 {
            #expect(try reader.previewSessionCopies(cutoff: cutoff) == preview)
            try reader.revalidate(preview.authority)
            #expect(try reader.sample() == ordinary.copies)
        }
        #expect(try f.tree() == before)
        // A noncanonical already-selected source must pass through unchanged.
        let (_, selected) = try candidate(#require(sessions.first))
        let formatted = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: selected), options: [.prettyPrinted])
        try f.write("session-v1.json", formatted)
        let current = try reader.previewSessionCopies(cutoff: cutoff)
        guard case let .session(plan) = try #require(current.entries.first { $0.observation.relativePath == "session-v1.json" }).disposition,
              case let .unchanged(bytes, _) = plan.disposition else { Issue.record("Expected exact unchanged bytes"); return }
        #expect(bytes == formatted)
        #expect(throws: M3RetentionInventoryError.staleSample) { try reader.revalidate(preview.authority) }
        // The returned source-bound capture is only values: composing it while
        // this thread holds M3 succeeds, proving composition does not reacquire.
        let capture = try f.repository.captureRetentionSessionSources(reader, limits: .init())
        _ = try f.repository.withHistoryAccess { _ in
            let composed = try M3RetentionContentPreview.compose(capture, cutoff: cutoff)
            #expect(composed == current)
        }
    }

    @Test("Peer paired changes refuse intermediate state and refresh retained typed cache before planning")
    func peerCoherence() throws {
        let f = try PreviewFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        try f.store.save(session(counter: 1))
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let initial = try reader.previewSessionCopies(cutoff: cutoff)
        let context = try storedContext(f.repository)
        let retained = try context.performAndWait {
            let object = try runtime(in: context); _ = object.value(forKey: "configuration"); return object
        }
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let other = try PreviewFixture(); defer { if safeToClean { other.remove() } }
        let updated = try f.configurationBytes(revision: 3), source = try legacyBytes(session(counter: 3))
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let worker = RetentionTestWorker {
            try peer.withHistoryAccess { _ in
                try peer.updateConfiguration(updated) { _, _ in }
                entered.signal()
                guard resume.wait(timeout: .now() + 10) == .success else { throw PreviewTestError.timeout }
                try source.write(to: f.root.appending(path: "session-v1.json"))
            }
        }
        defer {
            safeToClean = worker.join(releasing: { resume.signal() }, timeout: .now() + 10)
            #expect(safeToClean, "Retaining unfinished worker fixtures \(f.root.path), \(other.root.path)")
        }
        try worker.start(); try #require(entered.wait(timeout: .now() + 10) == .success)
        #expect(throws: M3RetentionReaderError.leaseBusy(".gentle-loop-v1.lock")) { try reader.previewSessionCopies(cutoff: cutoff) }
        try f.expectAvailableLease(".selected-day-plans-v1.lock")
        #expect(try M3RetentionInventoryReader(repository: other.repository).previewSessionCopies(cutoff: cutoff).authority.snapshot == other.snapshot)
        let cached = context.performAndWait {
            context.registeredObjects.first { $0.entity.name == "M3RuntimeState" }?.value(forKey: "configuration") as? Data
        }
        #expect(cached == initial.authority.snapshot.runtime?.configuration)
        resume.signal(); try #require(worker.wait(timeout: .now() + 10) == .success); #expect(worker.error == nil)
        let before = try f.tree()
        let after = try withExtendedLifetime(retained) { try reader.previewSessionCopies(cutoff: cutoff) }
        #expect(after.authority.snapshot.runtime?.configuration == updated)
        let (plan, bytes) = try candidate(#require(after.entries.first { $0.observation.role == .legacySession }))
        #expect(plan.observation.entry.digest == M3HistoryFiles.digest(source))
        #expect(try FileSessionSnapshotStore.decodeSnapshot(from: bytes).state.routineCompletedFocusCount == 3)
        #expect(try f.tree() == before)
    }

    @Test("New admission preserves pending changes and releases errors without repository reentry")
    func admissionErrors() throws {
        let f = try PreviewFixture(); defer { f.remove() }
        let other = try PreviewFixture(); defer { other.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) {
            try other.repository.captureRetentionSessionSources(reader, limits: .init())
        }
        _ = try f.repository.withHistoryAccess { _ in
            #expect(throws: M3RetentionReaderError.nestedAuthorityLease) { try reader.previewSessionCopies(cutoff: cutoff) }
        }
        _ = try FileSelectedDayPlanStore.withAuthorityLock(at: f.root.appending(path: "selected-day-plans-v1")) {
            #expect(throws: M3RetentionReaderError.leaseBusy(".selected-day-plans-v1.lock")) { try reader.previewSessionCopies(cutoff: cutoff) }
        }
        let context = try storedContext(f.repository), pending = try f.configurationBytes(revision: 4)
        try context.performAndWait { try runtime(in: context).setValue(pending, forKey: "configuration") }
        defer { context.performAndWait { context.rollback() } }
        let before = try f.tree(), metadataOnly = try reader.sample()
        #expect(throws: M3RetentionReaderError.unsavedContextChanges) { try reader.previewSessionCopies(cutoff: cutoff) }
        try context.performAndWait {
            #expect(context.hasChanges)
            let value = try runtime(in: context).value(forKey: "configuration") as? Data
            #expect(value == pending)
        }
        #expect(try reader.sample() == metadataOnly); #expect(try f.tree() == before)
        try f.expectAvailableLease(".selected-day-plans-v1.lock"); try f.expectAvailableLease(".gentle-loop-v1.lock")
        context.performAndWait { context.rollback() }
        #expect(try reader.previewSessionCopies(cutoff: cutoff).authority.snapshot == f.snapshot)
        for invalid in [Double.infinity, -.infinity, .nan] {
            #expect(throws: M3RetentionPreviewError.invalidCutoff) {
                try reader.previewSessionCopies(cutoff: Date(timeIntervalSinceReferenceDate: invalid))
            }
        }
        // A real typed fetch conversion failure must unwind the new route too.
        try f.repository.withHistoryAccess { _ in
            let object = try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "M3ActualInterval")).first)
            object.setValue("invalid-fixture-kind", forKey: "kind"); try context.save()
        }
        #expect(throws: M3DataRepositoryError.self) { try reader.previewSessionCopies(cutoff: cutoff) }
        try f.expectAvailableLease(".selected-day-plans-v1.lock"); try f.expectAvailableLease(".gentle-loop-v1.lock")
        try f.repository.shutdown()
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try reader.previewSessionCopies(cutoff: cutoff) }
    }

    @Test("Pinned namespace replacements fail before discarding pending state", arguments: ["root", "gentle-loop-v1.sqlite", ".gentle-loop-v1.lock"])
    func replacedNamespace(_ name: String) throws {
        let f = try PreviewFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository), context = try storedContext(f.repository)
        let pending = try f.configurationBytes(revision: 5)
        try context.performAndWait { try runtime(in: context).setValue(pending, forKey: "configuration") }
        defer { context.performAndWait { context.rollback() } }
        let target = name == "root" ? f.root : f.root.appending(path: name), saved = f.parent.appending(path: "original")
        try FileManager.default.moveItem(at: target, to: saved)
        defer {
            do { try FileManager.default.removeItem(at: target); try FileManager.default.moveItem(at: saved, to: target) }
            catch { Issue.record(error, "Restore original before shutdown") }
        }
        try FileManager.default.copyItem(at: saved, to: target)
        let before = try f.tree()
        #expect(throws: M3RetentionReaderError.identityChanged) { try reader.previewSessionCopies(cutoff: cutoff) }
        context.performAndWait {
            #expect(context.hasChanges)
            let value = context.registeredObjects.first { $0.entity.name == "M3RuntimeState" }?.value(forKey: "configuration") as? Data
            #expect(value == pending)
        }
        #expect(try f.tree() == before)
    }

    @Test("Second-pass exact bytes bind to the final observation and reject same-metadata changes")
    func sourceBinding() throws {
        let bytes = try legacyBytes(session(counter: 1))
        let reader = RecordingSourceReader(bytes: bytes)
        let stable = try M3RetentionCopyInventory.sampleSessionSources(using: reader, limits: .init())
        #expect(stable.sources["session-v1.json"] == bytes)
        #expect(reader.reads == ["session-v1.json", "session-v1.json"])
        #expect(stable.sample == (try M3RetentionCopyInventory.sample(using: RecordingSourceReader(bytes: bytes))))
        let changing = RecordingSourceReader(bytes: bytes)
        // Same advertised length/metadata in both rounds, but different digest.
        let originalText = try #require(String(data: bytes, encoding: .utf8))
        let changed = Data(originalText.replacingOccurrences(of: "\"routineCompletedFocusCount\":1",
            with: "\"routineCompletedFocusCount\":2").utf8)
        #expect(changed.count == bytes.count && changed != bytes)
        #expect(try FileSessionSnapshotStore.decodeSnapshot(from: changed).state.routineCompletedFocusCount == 2)
        changing.secondBytes = changed
        #expect(throws: M3RetentionInventoryError.staleSample) {
            try M3RetentionCopyInventory.sampleSessionSources(using: changing, limits: .init())
        }
        let wrongSize = RecordingSourceReader(bytes: bytes); wrongSize.secondBytes = bytes + Data(" ".utf8)
        #expect(throws: M3RetentionPreviewError.sourceMismatch) {
            try M3RetentionCopyInventory.sampleSessionSources(using: wrongSize, limits: .init())
        }
        let f = try PreviewFixture(); defer { f.remove() }
        try f.store.save(session(counter: 1))
        let actual = try M3RetentionInventoryReader(repository: f.repository)
        let captured = try f.repository.captureRetentionSessionSources(actual, limits: .init())
        var sources = captured.sources; sources["session-v1.json"] = Data("wrong".utf8)
        #expect(throws: M3RetentionPreviewError.sourceMismatch) {
            try M3RetentionContentPreview.compose(.init(authority: captured.authority, sources: sources), cutoff: cutoff)
        }
        let sample = captured.authority.copies.inventory
        let duplicate = try #require(sample.entries.first { $0.role == .legacySession })
        let copies = captured.authority.copies
        let ambiguous = M3RetentionAuthoritySample(snapshot: captured.authority.snapshot,
            copies: .init(inventory: .init(root: sample.root, entries: sample.entries + [duplicate], fingerprint: sample.fingerprint, issues: []),
                boundRoot: copies.boundRoot, boundStore: copies.boundStore, lockedFiles: copies.lockedFiles))
        #expect(throws: M3RetentionPreviewError.sourceMismatch) {
            try M3RetentionContentPreview.compose(.init(authority: ambiguous, sources: captured.sources), cutoff: cutoff)
        }
    }

    @Test("Supported peers stay preserved or blocked and unsupported original sessions never yield candidates")
    func mixedRoles() throws {
        let f = try PreviewFixture(); defer { f.remove() }
        try f.store.save(session(counter: 1)); try f.writePreservedRoles()
        let bytes = try f.bytes("session-v1.json")
        for version in 1...5 { try f.write(f.generationFor(version) + "/session-v1.json", modified(bytes, key: "schemaVersion", value: version)) }
        try f.write(f.generationFor(6) + "/session-v1.json", modified(bytes, key: "future", value: ["history": [1]]))
        let text = try #require(String(data: bytes, encoding: .utf8))
        try f.write(f.generationFor(7) + "/session-v1.json", Data((String(text.dropLast()) + ",\"schemaVersion\":6}").utf8))
        try f.write(f.generationFor(8) + "/session-v1.json", Data("{".utf8))
        try FileManager.default.createSymbolicLink(at: f.root.appending(path: "session-v1.backup.json"), withDestinationURL: f.root.appending(path: "session-v1.json"))
        try f.write(f.generationFor(9) + "/placeholder", Data())
        try FileManager.default.linkItem(at: f.root.appending(path: "configuration-v1.json"), to: f.root.appending(path: f.generationFor(9) + "/configuration-v1.json"))
        try f.write("history-sanitized-backup-v1.json", Data("opaque evidence".utf8))
        try f.write("reset-in-progress-v1.json", Data("opaque reset".utf8))
        try f.write("unknown/session-v1.json", bytes)
        let reader = try M3RetentionInventoryReader(repository: f.repository), before = try f.tree()
        let preview = try reader.previewSessionCopies(cutoff: cutoff)
        #expect(preview.entries.map(\.observation) == preview.authority.copies.inventory.entries)
        #expect(!preview.entries.contains { $0.observation.relativePath.hasPrefix("unknown/") })
        var candidates = 0
        for entry in preview.entries {
            switch entry.disposition {
            case let .session(plan):
                if case .candidate = plan.disposition { candidates += 1; #expect(entry.observation.relativePath == "session-v1.json") }
                else if case .blocked = plan.disposition { /* Original bytes are unsupported. */ }
                else { Issue.record("All supported fixture sessions contain eligible history") }
            case .preserved:
                #expect([.directory, .lock, .plan, .onboarding].contains(entry.observation.role))
            case .blocked:
                #expect(entry.observation.role != .plan && entry.observation.role != .onboarding)
            }
            if [.proposal, .reminderLedger].contains(entry.observation.role) {
                #expect(entry.disposition == .blocked(.unsupportedTransformation))
                #expect(entry.observation.payload == .supportedHistoryAndRuntime)
                #expect(entry.observation.requiredProof.contains(.nestedHistoryClassification))
            }
        }
        #expect(candidates == 1)
        #expect(preview.entries.contains { $0.observation.issues.contains(.hardLink) })
        #expect(preview.entries.contains { $0.observation.issues.contains(.symbolicLink) })
        #expect(preview.entries.contains { $0.observation.requiredProof.contains(.physicalStoreSnapshot) })
        #expect(preview.authority.copies.inventory.requiredProof.count == 2)
        #expect(try f.tree() == before)
    }

    @Test("The real bootstrap marker is preserved with proofs, while unknown marker content remains blocked")
    func supportedAuthorityMarker() throws {
        let f = try PreviewFixture(); defer { f.remove() }
        let opened = try M3DataBootstrap.open(dataRootURL: f.root, now: cutoff,
            fallbackTimeZone: try #require(TimeZone(secondsFromGMT: 0)), makeID: UUID.init)
        try opened.repository.shutdown()
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let before = try f.tree(), preview = try reader.previewSessionCopies(cutoff: cutoff)
        let marker = try #require(preview.entries.first { $0.observation.role == .authorityMarker })
        #expect(marker.observation.payload == .supportedPreservedData)
        #expect(marker.disposition == .preserved)
        #expect(marker.observation.requiredProof == [.copyProvenance])
        #expect(preview.authority.copies.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(try f.tree() == before)
        try f.write("gentle-loop-v1-authority.json", modified(f.bytes("gentle-loop-v1-authority.json"),
            key: "unknownHistory", value: [1]))
        let unknown = try reader.previewSessionCopies(cutoff: cutoff)
        let blocked = try #require(unknown.entries.first { $0.observation.role == .authorityMarker })
        #expect(blocked.disposition == .blocked(.observedIssues))
        #expect(blocked.observation.requiredProof.contains(.supportedPayloadEnvelope))
    }

    @Test("Each opt-in budget aborts the real reader, releases leases and preserves ordinary sampling")
    func realBudgetRefusal() throws {
        let f = try PreviewFixture(); defer { f.remove() }
        try f.store.save(session(counter: 1))
        let reader = try M3RetentionInventoryReader(repository: f.repository), ordinary = try reader.sample(), before = try f.tree()
        let variants: [(M3RetentionPreviewLimits, M3RetentionPreviewError.Resource)] = [
            (.init(fileBytes: 0), .fileBytes), (.init(retainedBytes: 0), .retainedBytes),
            (.init(readBytes: 0), .readBytes), (.init(entries: 1), .entries)]
        for (limits, resource) in variants {
            #expect(throws: M3RetentionPreviewError.budgetExceeded(resource)) { try reader.previewSessionCopies(cutoff: cutoff, limits: limits) }
            try f.expectAvailableLease(".selected-day-plans-v1.lock"); try f.expectAvailableLease(".gentle-loop-v1.lock")
            #expect(try reader.sample() == ordinary)
            #expect(try f.tree() == before)
        }
        _ = try reader.previewSessionCopies(cutoff: cutoff)
    }

    @Test("Two-pass budgets stop in catches and directory collection, with no later reads or partial capture")
    func exactBudgetBoundaries() throws {
        let bytes = try legacyBytes(session(counter: 1)), length = bytes.count
        let exact = M3RetentionPreviewLimits(fileBytes: length, retainedBytes: length, readBytes: 2 * length, entries: 4)
        let result = try M3RetentionCopyInventory.sampleSessionSources(using: RecordingSourceReader(bytes: bytes), limits: exact)
        #expect(result.sources.count == 1)
        for (limits, reason, reads) in [
            (M3RetentionPreviewLimits(fileBytes: length - 1), M3RetentionPreviewError.Resource.fileBytes, 0),
            (.init(retainedBytes: length - 1), .retainedBytes, 2),
            (.init(readBytes: 2 * length - 1), .readBytes, 1),
            (.init(entries: 3), .entries, 1)] {
            let reader = RecordingSourceReader(bytes: bytes)
            #expect(throws: M3RetentionPreviewError.budgetExceeded(reason)) {
                try M3RetentionCopyInventory.sampleSessionSources(using: reader, limits: limits)
            }
            #expect(reader.reads.count == reads)
        }
        let many = RecordingSourceReader(bytes: bytes); many.names = ["session-v1.json", "z-unknown", "zz-unknown"]
        #expect(throws: M3RetentionPreviewError.budgetExceeded(.entries)) {
            try M3RetentionCopyInventory.sampleSessionSources(using: many, limits: .init(entries: 1))
        }
        #expect(many.collected == 1 && many.reads.isEmpty)
        let catchFailure = RecordingSourceReader(bytes: bytes); catchFailure.names = ["session-v1.backup.json", "session-v1.json"]
        #expect(throws: M3RetentionPreviewError.budgetExceeded(.retainedBytes)) {
            try M3RetentionCopyInventory.sampleSessionSources(using: catchFailure, limits: .init(retainedBytes: 0))
        }
        #expect(catchFailure.reads == ["session-v1.backup.json", "session-v1.json", "session-v1.backup.json"])
        let malformed = RecordingSourceReader(bytes: bytes); malformed.names = ["../escape"]
        #expect(throws: M3RetentionPreviewError.incompleteInventory) {
            try M3RetentionCopyInventory.sampleSessionSources(using: malformed, limits: .init())
        }
        #expect(malformed.reads.isEmpty)
        let unknown = RecordingSourceReader(bytes: bytes); unknown.names.append("unknown")
        let limited = try M3RetentionCopyInventory.sampleSessionSources(using: unknown, limits: .init())
        #expect(unknown.listed == [[], []])
        #expect(unknown.reads == ["session-v1.json", "session-v1.json"])
        #expect(limited.sample.entries.contains { $0.relativePath == "unknown" && $0.issues.contains(.unknownPath) })
        #expect(throws: M3RetentionPreviewError.invalidLimits) {
            try M3RetentionCopyInventory.sampleSessionSources(using: unknown, limits: .init(entries: 4_097))
        }
    }

    private func session(counter: Int) -> SessionSnapshot {
        let now = cutoff.addingTimeInterval(600), scope = UUID()
        func intent(_ start: Double) -> Intent {
            .init(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: .init(wallStartedAt: cutoff.addingTimeInterval(start),
                    continuousStartedAt: .init(scopeID: scope, seconds: 0), plannedDuration: 600))
        }
        var state = SessionState(activeIntent: intent(500), automation: .running,
            completedIntents: [.init(intent: intent(-60), endedAt: cutoff, reason: .completed),
                               .init(intent: intent(-30), endedAt: cutoff.addingTimeInterval(30), reason: .completed)],
            routineCompletedFocusCount: counter, commandResultsByID: [:])
        let pending = ScheduleOccurrence(id: .init(ruleID: UUID(), ruleRevision: 0, logicalLocalDate: "2026-09-14"),
            kind: .focus, startPolicy: .notify, scheduledStartAt: now, scheduledEndAt: now.addingTimeInterval(600),
            graceEndsAt: now.addingTimeInterval(300), timeZoneIdentifier: "America/Vancouver", utcOffsetAtStart: -25_200)
        state.lastScheduleEvaluationAt = now
        state.pendingScheduleOccurrence = .init(occurrence: pending, reason: .protectionBlocked, eligibleAt: now, totalProtectionDeferredDuration: 60)
        return .init(state: state, lastDurableObservation: .init(wallTime: now, continuousTime: .init(scopeID: scope, seconds: 100)),
            greatestTrustedWallTime: now, processLifecycle: .running, timeZoneIdentifier: "America/Vancouver")
    }
    private func candidate(_ entry: M3RetentionContentPreview.Entry) throws -> (M3RetentionSessionCopyPlanner.Plan, Data) {
        guard case let .session(plan) = entry.disposition, case let .candidate(bytes, _) = plan.disposition else {
            throw PreviewTestError.expectedCandidate
        }
        return (plan, bytes)
    }
    private func legacyBytes(_ value: SessionSnapshot) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(value)
    }
    private func modified(_ bytes: Data, key: String, value: Any) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any]); object[key] = value
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

private enum PreviewTestError: Error { case timeout, expectedCandidate }

/// Pure synthetic seam with fixed metadata and observable enumeration/read order.
/// It never reads a URL; real descriptor behavior is exercised by PreviewFixture.
private final class RecordingSourceReader: M3RetentionSessionSourceReading {
    let bytes: Data
    var secondBytes: Data?, names = ["session-v1.json"], reads: [String] = [], collected = 0
    var listed: [[String]] = []
    private var rounds = 0
    init(bytes: Data) { self.bytes = bytes }
    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata {
        if path.isEmpty { rounds += 1 }
        return .init(kind: path.isEmpty || path == ["unknown"] ? .directory : .regular, device: 1, inode: path.isEmpty ? 1 : 2,
            links: 1, size: path.isEmpty ? 0 : Int64(bytes.count), modifiedSeconds: 0, modifiedNanoseconds: 0,
            changedSeconds: 0, changedNanoseconds: 0)
    }
    func children(_ path: [String]) throws -> [String] { listed.append(path); return path.isEmpty ? names : [] }
    func children(_ path: [String], budget: M3RetentionPreviewBudget) throws -> [String] {
        var result: [String] = []
        for name in try children(path) { try budget.entry(); collected += 1; result.append(name) }
        return result
    }
    func contents(_ path: [String], maximumBytes: Int) throws -> Data { try contents(path, expectedSize: maximumBytes) }
    func contents(_ path: [String], expectedSize: Int) throws -> Data {
        reads.append(path.joined(separator: "/")); return rounds > 1 ? secondBytes ?? bytes : bytes
    }
}

// White-box access is limited to our own Swift object's stored context in this
// test file. It avoids adding a mutable production/debug callback or exposing a
// Core Data context through the read-only API. All callers use fresh fixtures.
private func storedContext(_ repository: CoreDataM3DataRepository) throws -> NSManagedObjectContext {
    try #require(Mirror(reflecting: repository).children.first { $0.label == "context" }?.value as? NSManagedObjectContext)
}

private func runtime(in context: NSManagedObjectContext) throws -> NSManagedObject {
    try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "M3RuntimeState")).first)
}

private struct PreviewFixture: Sendable {
    let ownership: RetentionTestDirectory
    let parent: URL
    let root: URL
    let repository: CoreDataM3DataRepository
    let configuration: GentleLoopConfiguration
    let snapshot: M3DataSnapshot
    init() throws {
        ownership = try .create()
        guard let physical = realpath(ownership.root.path, nil) else { throw CocoaError(.fileReadUnknown) }
        parent = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        free(physical)
        root = parent.appending(path: "data")
        configuration = .fresh(makeID: UUID.init)
        try FileGentleLoopConfigurationStore(url: root.appending(path: "configuration-v1.json")).save(configuration)
        let bytes = try JSONEncoder().encode(configuration)
        // Keep the ordinary file and Runtime byte representation identical.
        try bytes.write(to: root.appending(path: "configuration-v1.json"))
        let unknown = root.appending(path: "unknown")
        try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: false)
        try Data("preserved synthetic evidence".utf8).write(to: unknown.appending(path: "evidence"))
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
        snapshot = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: UUID(), kind: .focus, startedAt: Date(timeIntervalSince1970: 10),
                  endedAt: Date(timeIntervalSince1970: 20), plannedOccurrenceID: nil)
        ], runtime: .init(deviceID: UUID(), configuration: bytes, session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [])
        try repository.install(snapshot)
    }
    func configurationBytes(revision: Int) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        object["revision"] = revision
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try JSONDecoder().decode(GentleLoopConfiguration.self, from: bytes).validate()
        return bytes
    }
    let generation = "legacy-json-backups/2026-09-19T03-00-00Z-51A79FF2-5550-4ECD-B2C2-C5241A405900"
    func generationFor(_ number: Int) -> String {
        "legacy-json-backups/2026-09-19T03-00-00Z-51A79FF2-5550-4ECD-B2C2-C5241A4059\(String(format: "%02d", number))"
    }
    var store: FileSessionSnapshotStore { .init(url: root.appending(path: "session-v1.json")) }
    func bytes(_ path: String) throws -> Data { try Data(contentsOf: root.appending(path: path)) }
    func write(_ path: String, _ bytes: Data) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }
    func writePreservedRoles() throws {
        let progress = OnboardingProgress.fresh(configuration: configuration, launchAtLoginEnabled: false)
        try FileOnboardingProgressStore(url: root.appending(path: "onboarding-v1.json")).save(progress)
        let day = SelectedDayPlanDate(year: 2026, month: 9, day: 19), sourceID = UUID(), nextID = UUID()
        let blocks: [SelectedDayPlanBlock] = [.init(id: sourceID, kind: .focus, startMinute: 540, endMinute: 600, note: "Keep"),
                                             .init(id: nextID, kind: .rest, startMinute: 600, endMinute: 615, note: "Keep")]
        let planStore = FileSelectedDayPlanStore(rootURL: root.appending(path: "selected-day-plans-v1"))
        let service = PlanCommandService(store: planStore, workdayProvider: PreviewWorkday())
        _ = try service.save(blocks: blocks, for: day, expectedRevision: 0, within: PreviewWorkday().workday(for: day))
        let proposals = PlanProposalService(planService: service,
            proposalStore: FilePlanProposalStore(rootURL: root.appending(path: "selected-day-plans-v1/proposals-v1")))
        _ = try proposals.propose(.init(date: day, operation: .move,
            block: .init(id: sourceID, kind: .focus, startMinute: 530, endMinute: 590, note: "Keep")))
        var runtime = try SelectedDayPlanReminderRuntime(plan: .init(date: day, revision: 1, blocks: blocks), currentBlockID: sourceID)
        runtime.advance(to: 600)
        try FileSelectedDayPlanReminderOccurrenceStore(rootURL: root.appending(path: "selected-day-reminder-occurrences-v1"))
            .save(try #require(runtime.occurrence))
    }
    func remove() { try? repository.shutdown(); try? FileManager.default.removeItem(at: ownership.root) }
    func expectAvailableLease(_ name: String) throws {
        let fd = open(root.appending(path: name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { flock(fd, LOCK_UN); close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    }
    struct State: Equatable {
        let inode: UInt64, device: Int32, mode: UInt16, links: UInt16, size: Int64
        let modified: [Int], changed: [Int], bytes: Data?
    }
    func tree() throws -> [String: State] {
        var result: [String: State] = [:]
        func walk(_ url: URL, _ path: String) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            let bytes = info.st_mode & S_IFMT == S_IFREG ? try Data(contentsOf: url) : nil
            result[path] = .init(inode: info.st_ino, device: info.st_dev, mode: info.st_mode,
                links: info.st_nlink, size: info.st_size,
                modified: [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec],
                changed: [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec], bytes: bytes)
            if info.st_mode & S_IFMT == S_IFDIR {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try walk(url.appending(path: name), path + "/" + name)
                }
            }
        }
        try walk(root, ""); return result
    }
}

private struct PreviewWorkday: SelectedDayPlanWorkdayProviding {
    func workday(for date: SelectedDayPlanDate) -> SelectedDayPlanWorkday {
        .init(isEnabled: true, startMinute: 480, endMinute: 1_200)
    }
}
