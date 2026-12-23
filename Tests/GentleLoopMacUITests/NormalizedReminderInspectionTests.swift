import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 normalized reminder copy inspection", .serialized)
struct NormalizedReminderInspectionTests {
    @Test("Real coordinator's six persisted states inspect without minute or proof loss",
          arguments: ["headsUp", "pending", "final", "started", "skipped", "continued"])
    @MainActor
    func normalizedProducer(_ state: String) throws {
        let f = try NormalizedReminderFixture(); defer { f.remove() }
        let coordinator = try f.produce(state)
        let bytes = try f.bytes(f.reminderPath)
        let values = try f.reminderStore.load(for: f.day)
        let occurrence = try #require(values.first)
        #expect(values.count == 1 && occurrence.latestMinute == nil)
        let raw = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let records = try #require(raw["occurrences"] as? [[String: Any]])
        #expect(records.count == 1 && records[0]["latestMinute"] == nil)
        #expect(occurrence.phase == f.phase(state))
        #expect(occurrence.transitionStatus == f.status(state))
        let copyPath = f.generation + "/" + f.reminderPath
        try f.write(copyPath, bytes)
        let before = try f.tree()
        // Baseline: the unchanged strict inspector throws for every real
        // producer state here because it requires a non-nil minute.
        let payload = try M3RetentionPayloadInspection.inspect(bytes, role: .reminderLedger, date: f.day.storageKey)
        #expect(payload == .supportedHistoryAndRuntime)
        let sample = try M3RetentionCopyInventory.sample(using: f)
        try M3RetentionCopyInventory.revalidate(sample, using: f)
        let entries = sample.entries.filter { $0.role == .reminderLedger }
        #expect(entries.count == 2)
        for entry in entries {
            #expect(entry.issues.isEmpty && entry.payload == .supportedHistoryAndRuntime)
            #expect(entry.digest == M3HistoryFiles.digest(bytes))
            #expect(entry.requiredProof == [.copyProvenance, .nestedHistoryClassification])
        }
        #expect(sample.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(try f.tree() == before)

        let planBefore = try f.bytes(f.planPath)
        let reopened = f.coordinator()
        try reopened.refresh(at: f.instant(minute: f.minute(state)))
        #expect(reopened.lastDeliveries.isEmpty)
        #expect(reopened.transitionStatus == coordinator.transitionStatus)
        #expect(try f.reminderStore.load(for: f.day) == values)
        #expect(try f.bytes(f.planPath) == planBefore)
        #expect(try f.bytes(copyPath) == bytes)
        // Reopening uses the existing coordinator's ordinary persistence;
        // exact whole-tree preservation above concerns inspection only.
    }

    @Test("Omitted minute never bypasses date, identity, phase or bounded original-field validation")
    @MainActor
    func normalizedValidation() throws {
        let f = try NormalizedReminderFixture(); defer { f.remove() }
        _ = try f.produce("pending")
        let bytes = try f.bytes(f.reminderPath), before = try f.tree()
        let invalid: [([String], Any)] = [
            (["schemaVersion"], 2), (["schemaVersion"], 0),
            (["history"], ["actual": [1]]),
            (["occurrences", "0", "history"], ["actual": [1]]),
            (["occurrences", "0", "date", "day"], 20),
            (["occurrences", "0", "date", "month"], 13),
            (["occurrences", "0", "planRevision"], -1),
            (["occurrences", "0", "planRevision"], Int.max),
            (["occurrences", "0", "sourceBlockID"], "invalid-uuid"),
            (["occurrences", "0", "nextBlockID"], f.sourceID.uuidString),
            (["occurrences", "0", "currentBlockID"], f.nextID.uuidString),
            (["occurrences", "0", "phase"], "resolved"),
            (["occurrences", "0", "phase"], "headsUpDelivered"),
            (["occurrences", "0", "phase"], "future"),
            (["occurrences", "0", "transitionStatus"], "startedNext"),
            (["occurrences", "0", "transitionStatus"], "scheduled"),
            (["occurrences", "0", "reminderGraceMinutes"], 0),
            (["occurrences", "0", "reminderGraceMinutes"], 1_440),
            (["occurrences", "0", "latestMinute"], -1),
            (["occurrences", "0", "latestMinute"], 1_440),
            (["occurrences", "0", "latestMinute"], 600.5),
            (["occurrences", "0", "latestMinute"], "600"),
            // The producer omits nil. Explicit null still fails the original
            // field-coverage check and is not broadened by this compatibility fix.
            (["occurrences", "0", "latestMinute"], NSNull())
        ]
        for (path, value) in invalid {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) {
                try inspect(modified(bytes, path: path, value: value))
            }
        }
        let raw = try #require(String(data: bytes, encoding: .utf8))
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let occurrences = try #require(object["occurrences"] as? [Any])
        object["occurrences"] = occurrences + occurrences
        for value in [
            try JSONSerialization.data(withJSONObject: object),
            Data((String(raw.dropLast()) + ",\"schemaVersion\":1}").utf8),
            Data(raw.replacingOccurrences(of: "\"phase\":", with: "\"\\u0070hase\":\"pending\",\"phase\":").utf8),
            Data((String(raw.dropLast()) + ",\"future\":" + String(repeating: "[", count: 130)
                + "0" + String(repeating: "]", count: 130) + "}").utf8),
            Data(repeating: 32, count: M3RetentionPayloadInspection.maximumBytes + 1),
            Data(), Data("null".utf8), Data(bytes.dropLast())] {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) { try inspect(value) }
        }
        for wrongDate in [nil, "2026-02-30", "2026-09-20"] {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) {
                try M3RetentionPayloadInspection.inspect(bytes, role: .reminderLedger, date: wrongDate)
            }
        }
        #expect(try f.tree() == before)
    }

    @Test("Previously supported non-nil minute bounds retain their classification and bytes")
    @MainActor
    func nonNilCompatibility() throws {
        let f = try NormalizedReminderFixture(); defer { f.remove() }
        _ = try f.produce("pending")
        let bytes = try f.bytes(f.reminderPath), before = try f.tree()
        for minute in [0, 600, 1_439] {
            let value = try modified(bytes, path: ["occurrences", "0", "latestMinute"], value: minute)
            #expect(try inspect(value) == .supportedHistoryAndRuntime)
            let document = try FileSelectedDayPlanReminderOccurrenceStore.decodeDocument(from: value)
            #expect(document.occurrences.first?.latestMinute == minute)
        }
        #expect(try f.tree() == before)
    }

    private func inspect(_ bytes: Data) throws -> M3RetentionCopyEntry.Payload? {
        try M3RetentionPayloadInspection.inspect(bytes, role: .reminderLedger, date: "2026-09-19")
    }
    private func modified(_ bytes: Data, path: [String], value: Any) throws -> Data {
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

private final class NormalizedReminderFixture: M3RetentionInventoryReading {
    let ownership: RetentionTestDirectory
    let day = SelectedDayPlanDate(year: 2026, month: 9, day: 19)
    let sourceID = UUID(), nextID = UUID()
    let generation = "legacy-json-backups/2026-09-19T03-00-00Z-51A79FF2-5550-4ECD-B2C2-C5241A405900"
    let reminderPath = "selected-day-reminder-occurrences-v1/reminder-occurrences-2026-09-19.json"
    let planPath = "selected-day-plans-v1/selected-day-2026-09-19.json"
    init() throws {
        ownership = try .create()
        _ = try planService.save(blocks: [
            .init(id: sourceID, kind: .focus, startMinute: 540, endMinute: 600, note: "Synthetic Focus"),
            .init(id: nextID, kind: .rest, startMinute: 600, endMinute: 615, note: "Synthetic Rest")],
            for: day, expectedRevision: 0, within: NormalizedReminderWorkday().workday(for: day))
    }
    var planService: PlanCommandService {
        .init(store: FileSelectedDayPlanStore(rootURL: url("selected-day-plans-v1")),
            workdayProvider: NormalizedReminderWorkday())
    }
    var reminderStore: FileSelectedDayPlanReminderOccurrenceStore {
        .init(rootURL: url("selected-day-reminder-occurrences-v1"))
    }
    @MainActor
    func coordinator() -> SelectedDayPlanReminderCoordinator {
        .init(planService: planService, timeZone: TimeZone(secondsFromGMT: 0)!, occurrenceStore: reminderStore)
    }
    @MainActor
    func produce(_ state: String) throws -> SelectedDayPlanReminderCoordinator {
        let value = coordinator()
        // A final reminder is reachable only after a real earlier transition;
        // the coordinator deliberately does not fabricate past reminders.
        if state == "final" { try value.refresh(at: instant(minute: 600)) }
        try value.refresh(at: instant(minute: minute(state)))
        if state == "started" { value.respond(.startNext) }
        if state == "skipped" { value.respond(.skipNext) }
        if state == "continued" { value.respond(.continueCurrent) }
        return value
    }
    func minute(_ state: String) -> Int { state == "headsUp" ? 595 : state == "final" ? 605 : 600 }
    func phase(_ state: String) -> SelectedDayPlanReminderOccurrence.Phase {
        switch state {
        case "headsUp": .headsUpDelivered
        case "pending": .pending
        case "final": .finalDelivered
        default: .resolved
        }
    }
    func status(_ state: String) -> SelectedDayPlanTransitionStatus {
        switch state {
        case "headsUp": .headsUpDelivered
        case "pending": .pending
        case "final": .pendingAfterFinalReminder
        case "started": .startedNext
        case "skipped": .skippedNext
        default: .continuedByUser
        }
    }
    func instant(minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day,
            hour: minute / 60, minute: minute % 60))!
    }
    func url(_ path: String) -> URL { ownership.root.appending(path: path) }
    func remove() { try? FileManager.default.removeItem(at: ownership.root) }
    func bytes(_ path: String) throws -> Data { try Data(contentsOf: url(path)) }
    func write(_ path: String, _ bytes: Data) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url(path))
    }
    func children(_ path: [String]) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url(path.joined(separator: "/")).path)
    }
    func contents(_ path: [String], maximumBytes: Int) throws -> Data {
        let value = try bytes(path.joined(separator: "/"))
        guard value.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }; return value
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
                bytes: info.kind == .regular ? try bytes(path.joined(separator: "/")) : nil)
            if info.kind == .directory { for name in try children(path) { try walk(path + [name]) } }
        }
        try walk([]); return result
    }
}

private struct NormalizedReminderWorkday: SelectedDayPlanWorkdayProviding {
    func workday(for date: SelectedDayPlanDate) -> SelectedDayPlanWorkday {
        .init(isEnabled: true, startMinute: 480, endMinute: 1_200)
    }
}
