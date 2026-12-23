import CryptoKit
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 supported copy envelopes", .serialized)
struct RetentionSupportedEnvelopeTests {
    @Test("Production create, edit and move bytes keep their hash and nested-copy blockers",
          arguments: [PlanChangeOperation.create, .edit, .move])
    func proposalCodec(_ operation: PlanChangeOperation) throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let proposal = try f.proposal(operation)
        let id = try #require(proposal.id), bytes = try f.proposalBytes(id)
        #expect(try PlanProposalService.inspectStoredEnvelope(from: bytes, expectedID: id) == bytes)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(hash == proposal.hash)
        #expect(try inspectProposal(bytes, id: id) == .supportedHistoryAndRuntime)
        let before = try f.tree(), sample = try M3RetentionCopyInventory.sample(using: f)
        try M3RetentionCopyInventory.revalidate(sample, using: f)
        let entry = try #require(sample.entries.first { $0.role == .proposal })
        try requireSupportedButBlocked(entry, sample: sample)
        #expect(try f.tree() == before)
        let applied = try f.service.apply(proposalID: id, hash: hash, confirmationAcknowledged: true)
        #expect(applied.plan.blocks.contains(f.requestBlock(operation)))
    }

    @Test("Production reminder phases are runtime evidence, including legacy backup copies",
          arguments: ["headsUp", "pending", "final", "started", "skipped", "continued"])
    func reminderCodec(_ state: String) throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let occurrence = try f.reminder(state)
        let bytes = try f.reminderBytes()
        #expect(try f.reminderStore.load(for: f.day) == [occurrence])
        #expect(try inspectReminder(bytes) == .supportedHistoryAndRuntime)
        let backup = "legacy-json-backups/2026-09-19T03-00-00Z-51A79FF2-5550-4ECD-B2C2-C5241A405900/"
        try f.write(backup + f.reminderPath, bytes)
        let before = try f.tree(), sample = try M3RetentionCopyInventory.sample(using: f)
        try M3RetentionCopyInventory.revalidate(sample, using: f)
        let entries = sample.entries.filter { $0.role == .reminderLedger }
        #expect(entries.count == 2)
        for entry in entries { try requireSupportedButBlocked(entry, sample: sample) }
        #expect(try f.tree() == before)
    }

    @Test("Strict inspection does not tighten production proposal apply or reminder loading")
    func productionCompatibility() throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let proposal = try f.proposal(.create), id = try #require(proposal.id)
        let bytes = try mutated(f.proposalBytes(id), path: ["futureField"], value: ["history": "synthetic"])
        try f.proposalStore.save(bytes, id: id)
        #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectProposal(bytes, id: id) }
        let applied = try f.service.apply(proposalID: id, hash: #require(proposal.hash), confirmationAcknowledged: true)
        #expect(applied.plan.blocks == [f.requestBlock(.create)])
        let occurrence = try f.reminder("pending")
        let reminder = try mutated(f.reminderBytes(), path: ["futureField"], value: ["history": "synthetic"])
        try f.write(f.reminderPath, reminder)
        #expect(try f.reminderStore.load(for: f.day) == [occurrence])
        #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectReminder(reminder) }
    }

    @Test("Proposal unknown, malformed, version, nested-date and identifier mismatches fail closed")
    func invalidProposals() throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let id = try #require(f.proposal(.edit).id), bytes = try f.proposalBytes(id)
        let invalid: [([String], Any)] = [
            (["schemaVersion"], 1), (["schemaVersion"], 999),
            (["request", "history"], ["actual": [1]]),
            (["proposedBlocks", "0", "history"], ["actual": [1]]),
            (["summary", "changes", "0", "before", "history"], ["actual": [1]]),
            (["request", "date", "day"], 32), (["request", "date", "month"], 2),
            (["summary", "date", "day"], 20),
            (["id"], UUID().uuidString), (["request", "block", "id"], UUID().uuidString),
            (["summary", "changes", "0", "before", "id"], UUID().uuidString),
            (["baseRevision"], -1), (["summary", "baseRevision"], 999),
            (["request", "operation"], "delete"), (["summary", "operation"], "move"),
            (["summary", "constraints", "isValid"], false), (["summary", "netChanged"], 0),
            (["proposedBlocks", "0", "startMinute"], -1),
            (["summary", "workday", "endMinute"], 1), (["request", "block", "kind"], "future")
        ]
        for (path, value) in invalid {
            let changed = try mutated(bytes, path: path, value: value)
            #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectProposal(changed, id: id) }
        }
        #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectProposal(bytes, id: UUID()) }
        #expect(throws: M3RetentionPayloadInspection.Failure.self) {
            try M3RetentionPayloadInspection.inspect(bytes, role: .proposal, date: nil)
        }
        for malformed in [Data(), Data("null".utf8), Data("[]".utf8), bytes.dropLast()] {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectProposal(malformed, id: id) }
        }
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        object.removeValue(forKey: "request")
        #expect(throws: M3RetentionPayloadInspection.Failure.self) {
            try inspectProposal(JSONSerialization.data(withJSONObject: object), id: id)
        }
    }

    @Test("Reminder version, date, phase, bounds, identifier and repeated transition evidence fail closed")
    func invalidReminders() throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let occurrence = try f.reminder("pending"), bytes = try f.reminderBytes()
        let invalid: [([String], Any)] = [
            (["schemaVersion"], 0), (["schemaVersion"], 2), (["schemaVersion"], "1"),
            (["history"], [1]), (["occurrences", "0", "history"], ["actual": [1]]),
            (["occurrences", "0", "date", "day"], 20),
            (["occurrences", "0", "date", "month"], 13),
            (["occurrences", "0", "currentBlockID"], UUID().uuidString),
            (["occurrences", "0", "nextBlockID"], occurrence.sourceBlockID.uuidString),
            (["occurrences", "0", "sourceBlockID"], "malformed-uuid"),
            (["occurrences", "0", "phase"], "future"),
            (["occurrences", "0", "phase"], "resolved"),
            (["occurrences", "0", "transitionStatus"], "startedNext"),
            (["occurrences", "0", "planRevision"], -1),
            (["occurrences", "0", "reminderGraceMinutes"], 0),
            (["occurrences", "0", "reminderGraceMinutes"], 1_440),
            (["occurrences", "0", "latestMinute"], -1),
            (["occurrences", "0", "latestMinute"], 1_440),
            (["occurrences", "0", "latestMinute"], NSNull())
        ]
        for (path, value) in invalid {
            let changed = try mutated(bytes, path: path, value: value)
            #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectReminder(changed) }
        }
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let occurrences = try #require(object["occurrences"] as? [Any])
        object["occurrences"] = occurrences + occurrences
        #expect(throws: M3RetentionPayloadInspection.Failure.self) {
            try inspectReminder(JSONSerialization.data(withJSONObject: object))
        }
        for date in [nil, "2026-02-30", "2026-09-20"] {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) {
                try M3RetentionPayloadInspection.inspect(bytes, role: .reminderLedger, date: date)
            }
        }
        for malformed in [Data(), Data("null".utf8), Data("[]".utf8), bytes.dropLast()] {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspectReminder(malformed) }
        }
        let empty = Data(#"{"schemaVersion":1,"occurrences":[]}"#.utf8)
        #expect(try inspectReminder(empty) == .supportedHistoryAndRuntime)
    }

    @Test("Both codecs reject duplicate keys, escaped-equivalent keys, excessive depth and size")
    func boundedOriginalTokens() throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let id = try #require(f.proposal(.create).id)
        _ = try f.reminder("pending")
        for (bytes, role, field) in [(try f.proposalBytes(id), M3RetentionCopyRole.proposal, "id"),
                                     (try f.reminderBytes(), .reminderLedger, "schemaVersion")] {
            let raw = try #require(String(data: bytes, encoding: .utf8))
            let duplicate = String(raw.dropLast()) + ",\"\(field)\":{\"hiddenHistory\":[1]}}"
            let escaped = field == "id" ? #"\u0069d"# : #"\u0073chemaVersion"#
            let hiddenFirst = "{\"\(escaped)\":{\"hiddenHistory\":[1]}," + raw.dropFirst()
            let nestedDuplicate = raw.replacingOccurrences(of: "\"year\":", with: #""\u0079ear":0,"year":"#)
            let depth = String(raw.dropLast()) + ",\"hiddenHistory\":"
                + String(repeating: "[", count: 130) + "0" + String(repeating: "]", count: 130) + "}"
            for malformed in [duplicate, hiddenFirst, nestedDuplicate, depth] {
                #expect(throws: M3RetentionPayloadInspection.Failure.self) {
                    try M3RetentionPayloadInspection.inspect(Data(malformed.utf8), role: role,
                        date: "2026-09-19", proposalID: id)
                }
            }
            var oversized = bytes
            oversized.append(Data(repeating: 32, count: M3RetentionPayloadInspection.maximumBytes - bytes.count + 1))
            #expect(throws: M3RetentionPayloadInspection.Failure.self) {
                try M3RetentionPayloadInspection.inspect(oversized, role: role, date: "2026-09-19", proposalID: id)
            }
            let path = role == .proposal ? f.proposalPath(id) : f.reminderPath
            try f.write(path, oversized)
            f.readPaths.removeAll()
            let sample = try M3RetentionCopyInventory.sample(using: f)
            let entry = try #require(sample.entries.first { $0.relativePath == path })
            #expect(entry.payload == .unknown && entry.issues.contains(.contentLimit))
            #expect(entry.requiredProof.contains(.nestedHistoryClassification))
            #expect(!f.readPaths.contains(path))
        }
    }

    @Test("Filename mismatches and opaque SQLite retain independent proof blockers")
    func inventoryBindingsAndOpaqueCopies() throws {
        let f = try EnvelopeFixture(); defer { f.remove() }
        let id = try #require(f.proposal(.create).id), bytes = try f.proposalBytes(id)
        _ = try f.reminder("final")
        let mismatchedProposal = f.proposalPath(UUID())
        let mismatchedReminder = f.reminderPath.replacingOccurrences(of: "2026-09-19", with: "2026-09-20")
        try f.write(mismatchedProposal, bytes)
        try f.write(mismatchedReminder, f.reminderBytes())
        try f.write("gentle-loop-v1.sqlite", Data("opaque-synthetic-pages".utf8))
        let before = try f.tree(), sample = try M3RetentionCopyInventory.sample(using: f)
        try M3RetentionCopyInventory.revalidate(sample, using: f)
        for path in [mismatchedProposal, mismatchedReminder] {
            let entry = try #require(sample.entries.first { $0.relativePath == path })
            #expect(entry.payload == .unknown)
            #expect(entry.issues == [.unsupportedPayload])
            #expect(entry.requiredProof == [.copyProvenance, .supportedPayloadEnvelope, .nestedHistoryClassification])
        }
        let store = try #require(sample.entries.first { $0.role == .authorityStore })
        #expect(store.payload == .unknown && store.issues.contains(.payloadNotInspected))
        #expect(store.requiredProof.contains(.physicalStoreSnapshot))
        #expect(store.requiredProof.contains(.authorityAndRetentionWatermarks))
        #expect(sample.entries.contains { $0.issues.contains(.authorityPairIncomplete) })
        #expect(sample.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(try f.tree() == before)
    }

    private func inspectProposal(_ bytes: Data, id: UUID) throws -> M3RetentionCopyEntry.Payload? {
        try M3RetentionPayloadInspection.inspect(bytes, role: .proposal, date: nil, proposalID: id)
    }
    private func inspectReminder(_ bytes: Data) throws -> M3RetentionCopyEntry.Payload? {
        try M3RetentionPayloadInspection.inspect(bytes, role: .reminderLedger, date: "2026-09-19")
    }
    private func requireSupportedButBlocked(_ entry: M3RetentionCopyEntry, sample: M3RetentionCopySample) throws {
        #expect(entry.payload == .supportedHistoryAndRuntime && entry.issues.isEmpty)
        #expect(entry.requiredProof == [.copyProvenance, .nestedHistoryClassification])
        #expect(entry.digest != nil)
        #expect(sample.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
    }
    private func mutated(_ bytes: Data, path: [String], value: Any) throws -> Data {
        func replacing(_ object: Any, path: ArraySlice<String>) throws -> Any {
            guard let key = path.first else { return value }
            if var array = object as? [Any], let index = Int(key) {
                array[index] = try replacing(array[index], path: path.dropFirst()); return array
            }
            var object = try #require(object as? [String: Any])
            object[key] = try replacing(object[key] ?? NSNull(), path: path.dropFirst()); return object
        }
        return try JSONSerialization.data(withJSONObject: replacing(JSONSerialization.jsonObject(with: bytes), path: path[...]))
    }
}

/// Only a freshly created test directory admits this test reader. It is
/// intentionally separate from production descriptor admission tests.
private final class EnvelopeFixture: M3RetentionInventoryReading {
    let ownership: RetentionTestDirectory
    let day = SelectedDayPlanDate(year: 2026, month: 9, day: 19)
    let sourceID = UUID(), nextID = UUID()
    var readPaths: Set<String> = []
    init() throws { ownership = try .create() }
    var plans: URL { ownership.root.appending(path: "selected-day-plans-v1") }
    var proposalStore: FilePlanProposalStore { .init(rootURL: plans.appending(path: "proposals-v1")) }
    var reminderStore: FileSelectedDayPlanReminderOccurrenceStore {
        .init(rootURL: ownership.root.appending(path: "selected-day-reminder-occurrences-v1"))
    }
    var planService: PlanCommandService {
        .init(store: FileSelectedDayPlanStore(rootURL: plans), workdayProvider: EnvelopeWorkday())
    }
    var service: PlanProposalService { .init(planService: planService, proposalStore: proposalStore) }
    func requestBlock(_ operation: PlanChangeOperation) -> SelectedDayPlanBlock {
        .init(id: sourceID, kind: .focus, startMinute: operation == .move ? 550 : 540,
              endMinute: operation == .move ? 590 : 580, note: operation == .edit ? "Revised / synthetic" : "Synthetic / original")
    }
    func proposal(_ operation: PlanChangeOperation) throws -> PlanProposal {
        if operation != .create {
            _ = try planService.save(blocks: [requestBlock(.create)], for: day, expectedRevision: 0,
                                     within: EnvelopeWorkday().workday(for: day))
        }
        return try service.propose(.init(date: day, operation: operation, block: requestBlock(operation)))
    }
    func reminder(_ state: String) throws -> SelectedDayPlanReminderOccurrence {
        let plan = SelectedDayPlan(date: day, revision: 1, blocks: [
            .init(id: sourceID, kind: .focus, startMinute: 540, endMinute: 600, note: "Synthetic Focus"),
            .init(id: nextID, kind: .rest, startMinute: 600, endMinute: 615, note: "Synthetic Rest")])
        var runtime = try SelectedDayPlanReminderRuntime(plan: plan, currentBlockID: sourceID)
        runtime.advance(to: state == "headsUp" ? 595 : state == "final" ? 605 : 600)
        if state == "started" { runtime.respond(.startNext) }
        if state == "skipped" { runtime.respond(.skipNext) }
        if state == "continued" { runtime.respond(.continueCurrent) }
        let occurrence = try #require(runtime.occurrence)
        try reminderStore.save(occurrence)
        return occurrence
    }
    func proposalPath(_ id: UUID) -> String { "selected-day-plans-v1/proposals-v1/proposal-\(id.uuidString.lowercased()).json" }
    var reminderPath: String { "selected-day-reminder-occurrences-v1/reminder-occurrences-2026-09-19.json" }
    func proposalBytes(_ id: UUID) throws -> Data { try #require(try proposalStore.load(id: id)) }
    func reminderBytes() throws -> Data { try Data(contentsOf: url(reminderPath)) }
    func url(_ path: String) -> URL { ownership.root.appending(path: path) }
    func write(_ path: String, _ bytes: Data) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url(path))
    }
    func remove() { try? FileManager.default.removeItem(at: ownership.root) }
    func children(_ path: [String]) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url(path.joined(separator: "/")).path)
    }
    func contents(_ path: [String], maximumBytes: Int) throws -> Data {
        readPaths.insert(path.joined(separator: "/"))
        let bytes = try Data(contentsOf: url(path.joined(separator: "/")))
        guard bytes.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        return bytes
    }
    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata {
        var info = stat()
        guard lstat(url(path.joined(separator: "/")).path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return .init(kind: info.st_mode & S_IFMT == S_IFDIR ? .directory : .regular,
            device: UInt64(bitPattern: Int64(info.st_dev)), inode: info.st_ino, links: UInt64(info.st_nlink), size: info.st_size,
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changedSeconds: Int64(info.st_ctimespec.tv_sec), changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
    }
    struct State: Equatable { let metadata: M3RetentionFileMetadata; let bytes: Data? }
    func tree() throws -> [String: State] {
        var result: [String: State] = [:]
        func walk(_ path: [String]) throws {
            let info = try metadata(path)
            result[path.joined(separator: "/")] = .init(metadata: info,
                bytes: info.kind == .regular ? try Data(contentsOf: url(path.joined(separator: "/"))) : nil)
            if info.kind == .directory { for name in try children(path) { try walk(path + [name]) } }
        }
        try walk([]); return result
    }
}

private struct EnvelopeWorkday: SelectedDayPlanWorkdayProviding {
    func workday(for date: SelectedDayPlanDate) -> SelectedDayPlanWorkday {
        .init(isEnabled: true, startMinute: 480, endMinute: 1_200)
    }
}
