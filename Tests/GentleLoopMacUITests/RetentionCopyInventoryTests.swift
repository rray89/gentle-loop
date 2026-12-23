import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 read-only copy inventory", .serialized)
struct RetentionCopyInventoryTests {
    private let uuid = "AE14947C-0F80-439C-A92A-145258358FDB"

    @Test("Known live and backup layouts classify roles without changing bytes or durable metadata")
    func producerLayouts() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        let config = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let day = SelectedDayPlanDate(year: 2026, month: 9, day: 19)
        let plan = try JSONEncoder().encode(PlanEnvelope(schemaVersion: 2, plan: .empty(for: day)))
        let session = try JSONDecoder().decode(SessionSnapshot.self,
            from: #require(RetentionTestData.historySnapshot().runtime?.session))
        let legacyEncoder = JSONEncoder(); legacyEncoder.dateEncodingStrategy = .millisecondsSince1970
        let sessionBytes = try legacyEncoder.encode(session)
        let ordinary: [String: Data] = [
            "configuration-v1.json": try JSONEncoder().encode(config),
            "onboarding-v1.backup.json": try JSONEncoder().encode(OnboardingProgress.fresh(configuration: config, launchAtLoginEnabled: false)),
            "selected-day-plans-v1/selected-day-2026-09-19.backup.json": plan,
            "entitlement-v1.json": try JSONEncoder().encode(EntitlementLedger.empty),
            "diagnostics-v1.json": try JSONEncoder().encode([LocalDiagnosticEntry(dayBucket: "2026-09-19", category: .session, reason: .launchRecovery)]),
            "gentle-loop-v1-authority.json": Data(#"{"schemaVersion":1,"storeFilename":"gentle-loop-v1.sqlite"}"#.utf8)]
        for (path, bytes) in ordinary { try f.write(path, bytes) }
        try f.write("session-v1.json", sessionBytes)
        try f.write("gentle-loop-v1.sqlite", Data("synthetic-sqlite-pages-never-opened".utf8))
        try f.write(".gentle-loop-v1.lock", Data())
        let proposal = "selected-day-plans-v1/proposals-v1/proposal-\(uuid.lowercased()).json"
        try f.write(proposal, Data("opaque-synthetic-proposal".utf8))
        try f.write("selected-day-reminder-occurrences-v1/reminder-occurrences-2026-09-19.json", Data("unvalidated-runtime-envelope".utf8))
        for stamp in ["2026-09-18T10-11-12Z", "2026-09-19T20-21-22Z"] {
            let generation = "legacy-json-backups/\(stamp)-\(uuid)"
            try f.write(generation + "/session-v1.backup.json", sessionBytes)
            try f.write(generation + "/selected-day-plans-v1/selected-day-2026-09-19.json", plan)
        }
        let before = try f.tree()
        let sample = try M3RetentionCopyInventory.sample(using: f.reader)
        try M3RetentionCopyInventory.revalidate(sample, using: f.reader)
        #expect(try f.tree() == before)
        #expect(sample.issues.isEmpty)
        for name in ordinary.keys { #expect(try entry(name, in: sample).payload == .supportedPreservedData) }
        #expect(try entry("session-v1.json", in: sample).payload == .supportedHistoryAndRuntime)
        #expect(sample.entries.filter { $0.role == .legacySession }.count == 3)
        #expect(sample.entries.filter { $0.role == .plan }.count == 3)
        #expect(try entry(proposal, in: sample).role == .proposal)
        #expect(try entry(proposal, in: sample).payload == .unknown)
        #expect(try entry(proposal, in: sample).issues.contains(.unsupportedPayload))
        #expect(try entry("gentle-loop-v1.sqlite", in: sample).requiredProof.contains(.nestedHistoryClassification))
        #expect(sample.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
    }

    @Test("Unknown layout and invalid producer grammar never acquire a familiar leaf's role")
    func unknownLayouts() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        let opaque = Data("synthetic".utf8)
        for path in ["unowned/configuration-v1.json", "legacy-json-backups/example/session-v1.json",
                     "legacy-json-backups/2026-02-30T10-11-12Z-\(uuid)/session-v1.json",
                     "selected-day-plans-v1/selected-day-2026-2-03.json",
                     "selected-day-plans-v1/selected-day-2026-02-30.json",
                     "selected-day-plans-v1/proposal-\(uuid.lowercased()).json",
                     "selected-day-plans-v1/proposals-v1/proposal-\(uuid).json",
                     "gentle-loop-v1.failed-whatever.sqlite", "gentle-loop-v1.migration-\(uuid.lowercased()).sqlite",
                     "diagnostics-v1.backup.json", ".history-write-\(uuid)"] { try f.write(path, opaque) }
        let reader = RecordingInventoryReader(f.reader)
        let before = try f.tree(), sample = try M3RetentionCopyInventory.sample(using: reader)
        #expect(try f.tree() == before)
        #expect(!reader.listed.contains(["unowned"]))
        #expect(!reader.listed.contains(["legacy-json-backups", "example"]))
        #expect(!sample.entries.contains { $0.relativePath == "unowned/configuration-v1.json" })
        #expect(sample.entries.filter { $0.role == .unknown }.count == 11)
        #expect(sample.entries.filter { $0.role == .unknown }.allSatisfy { $0.issues.contains(.unknownPath) && $0.digest == nil })
    }

    @Test("Candidates, SQLite companions, reset and retention evidence block without opening or cleaning stores")
    func competingOperations() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        let candidates: [(String, M3RetentionCopyRole, M3RetentionCopyIssue)] = [
            ("gentle-loop-v1.migration-\(uuid).sqlite", .legacyImportCandidate, .competingAdoption),
            ("gentle-loop-v1.sqlite.pre-v2-\(uuid).sqlite", .schemaUpgradeCopy, .competingSchemaMigration),
            ("gentle-loop-v1.failed-adoption-\(uuid).sqlite", .failedAdoptionStore, .competingAdoption),
            ("gentle-loop-v1-failed-adoption.json", .failedAdoptionMarker, .competingAdoption),
            ("reset-in-progress-v1.json", .resetMarker, .competingReset),
            ("history-recovery-manifest-v1.json", .retentionManifest, .retentionEvidenceUnresolved),
            ("history-sanitized-backup-v1.json", .retentionBackup, .retentionEvidenceUnresolved)]
        for (path, _, _) in candidates { try f.write(path, Data("unvalidated-synthetic".utf8)) }
        for suffix in ["-wal", "-shm", "-journal"] { try f.write(candidates[0].0 + suffix, Data("pages".utf8)) }
        try f.write("gentle-loop-v1.sqlite-wal", Data("orphan-pages".utf8))
        try f.write(".selected-day-plans-v1.reset-stage/plans/selected-day-2026-09-19.json", Data("staged".utf8))
        let before = try f.tree(), reader = RecordingInventoryReader(f.reader)
        let sample = try M3RetentionCopyInventory.sample(using: reader)
        for (path, role, issue) in candidates {
            #expect(try entry(path, in: sample).role == role)
            #expect(try entry(path, in: sample).issues.contains(issue))
        }
        #expect(sample.entries.filter { $0.role == .sqliteCompanion }.count == 4)
        #expect(try entry("gentle-loop-v1.sqlite-wal", in: sample).issues.contains(.orphanCompanion))
        #expect(!reader.listed.contains([".selected-day-plans-v1.reset-stage"]))
        #expect(try entry(".selected-day-plans-v1.reset-stage", in: sample).issues == [.competingReset])
        #expect(try f.tree() == before)
    }

    @Test("Links, nonregular entries and wrong node kinds are rejected before content or traversal")
    func unsafeEntries() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        try f.write("target", Data("synthetic-target".utf8))
        try FileManager.default.createSymbolicLink(atPath: f.url("configuration-v1.json").path, withDestinationPath: "target")
        try FileManager.default.createSymbolicLink(atPath: f.url("session-v1.json").path, withDestinationPath: "absent")
        try FileManager.default.linkItem(at: f.url("target"), to: f.url("entitlement-v1.json"))
        try FileManager.default.createSymbolicLink(atPath: f.url("selected-day-plans-v1").path, withDestinationPath: ".")
        #expect(mkfifo(f.url("diagnostics-v1.json").path, S_IRUSR | S_IWUSR) == 0)
        try FileManager.default.createDirectory(at: f.url("onboarding-v1.json"), withIntermediateDirectories: false)
        try f.write("legacy-json-backups", Data())
        let reader = RecordingInventoryReader(f.reader), before = try f.tree()
        let sample = try M3RetentionCopyInventory.sample(using: reader)
        #expect(try entry("configuration-v1.json", in: sample).issues.contains(.symbolicLink))
        #expect(try entry("session-v1.json", in: sample).issues.contains(.symbolicLink))
        #expect(try entry("entitlement-v1.json", in: sample).issues.contains(.hardLink))
        #expect(try entry("diagnostics-v1.json", in: sample).issues.contains(.nonRegular))
        #expect(try entry("onboarding-v1.json", in: sample).issues.contains(.wrongNodeKind))
        #expect(try entry("legacy-json-backups", in: sample).issues.contains(.wrongNodeKind))
        // Only the owned fixture marker can be read.
        #expect(reader.read == [[".history-example-owner"], [".history-example-owner"]])
        #expect(reader.listed.allSatisfy { $0.isEmpty })
        #expect(try f.tree() == before)
    }

    @Test("Unsupported schemas and ignored nested fields remain unknown instead of preserved data")
    func unsupportedPayload() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        let config = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let bytes = try JSONEncoder().encode(config)
        var future = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        future["schemaVersion"] = 999
        try f.write("configuration-v1.json", JSONSerialization.data(withJSONObject: future))
        var nested = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var cadence = try #require(nested["routineCadence"] as? [String: Any])
        cadence["unclassifiedActualCopy"] = ["synthetic": "payload"]
        nested["routineCadence"] = cadence
        try f.write("configuration-v1.backup.json", JSONSerialization.data(withJSONObject: nested))
        try f.write("entitlement-v1.json", Data(#"{"schemaVersion":1,"partitions":[],"extraHistory":[1]}"#.utf8))
        try f.write("diagnostics-v1.json", Data(#"[{"dayBucket":"not-a-date","category":"session","reason":"launchRecovery"}]"#.utf8))
        try f.write("onboarding-v1.json", Data("corrupt".utf8))
        let before = try f.tree(), sample = try M3RetentionCopyInventory.sample(using: f.reader)
        for entry in sample.entries where entry.role != .fixtureArtifact {
            #expect(entry.payload == .unknown)
            #expect(entry.issues.contains(.unsupportedPayload))
            #expect(entry.digest != nil)
        }
        #expect(try f.tree() == before)
    }

    @Test("Content, identity, known tree membership and root replacement invalidate earlier samples")
    func staleSamples() throws {
        for change in ["bytes", "replace", "add", "remove", "root"] {
            let f = try InventoryFixture(); defer { f.remove() }
            try f.write("diagnostics-v1.json", Data("[]".utf8))
            let sample = try M3RetentionCopyInventory.sample(using: f.reader)
            switch change {
            case "bytes": try f.write("diagnostics-v1.json", Data("[ ]".utf8))
            case "replace":
                try FileManager.default.removeItem(at: f.url("diagnostics-v1.json"))
                try f.write("diagnostics-v1.json", Data("[]".utf8))
            case "add": try f.write("entitlement-v1.backup.json", JSONEncoder().encode(EntitlementLedger.empty))
            case "remove": try FileManager.default.removeItem(at: f.url("diagnostics-v1.json"))
            default: break
            }
            if change == "root" {
                let reader = RecordingInventoryReader(f.reader); reader.rootInodeOffset = 1
                #expect(throws: M3RetentionInventoryError.staleSample) { try M3RetentionCopyInventory.revalidate(sample, using: reader) }
            } else {
                #expect(throws: M3RetentionInventoryError.staleSample) { try M3RetentionCopyInventory.revalidate(sample, using: f.reader) }
            }
        }
    }

    @Test("Two observations detect intervening changes; reader failures and mount boundaries fail closed")
    func changingAndFaultingReader() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        try f.write("configuration-v1.json", JSONEncoder().encode(GentleLoopConfiguration.fresh(makeID: UUID.init)))
        let unstable = RecordingInventoryReader(f.reader); unstable.changeSecondRootRead = true
        let changed = try M3RetentionCopyInventory.sample(using: unstable)
        #expect(changed.issues == [.changedDuringSample])
        #expect(throws: M3RetentionInventoryError.staleSample) { try M3RetentionCopyInventory.revalidate(changed, using: f.reader) }
        let mounted = RecordingInventoryReader(f.reader); mounted.foreignDevice = true
        #expect(try entry("configuration-v1.json", in: M3RetentionCopyInventory.sample(using: mounted)).issues.contains(.differentDevice))
        #expect(!mounted.read.contains(["configuration-v1.json"]))
        let unreadable = RecordingInventoryReader(f.reader); unreadable.failContents = true
        #expect(try entry("configuration-v1.json", in: M3RetentionCopyInventory.sample(using: unreadable)).issues.contains(.unreadableContent))
        let malformed = RecordingInventoryReader(f.reader); malformed.invalidNames = true
        let invalid = try M3RetentionCopyInventory.sample(using: malformed)
        #expect(invalid.entries.count == 1 && invalid.entries[0].issues == [.invalidChildName])
        #expect(malformed.read.isEmpty)
    }

    @Test("Exact bytes are fingerprinted even when the supplied metadata and decoded value are unchanged")
    func digestBindsBytes() throws {
        let f = try InventoryFixture(); defer { f.remove() }
        try f.write("diagnostics-v1.json", Data("[ ]".utf8))
        let before = try M3RetentionCopyInventory.sample(using: f.reader)
        let reader = RecordingInventoryReader(f.reader)
        reader.frozenMetadata = try Dictionary(uniqueKeysWithValues:
            [[], ["diagnostics-v1.json"], [".history-example-owner"]].map {
                ($0.joined(separator: "/"), try f.reader.metadata($0))
            })
        try f.write("diagnostics-v1.json", Data("[\n]".utf8))
        let after = try M3RetentionCopyInventory.sample(using: reader)
        let old = try entry("diagnostics-v1.json", in: before), new = try entry("diagnostics-v1.json", in: after)
        #expect(old.metadata == new.metadata && old.payload == new.payload)
        #expect(old.digest != new.digest)
        #expect(throws: M3RetentionInventoryError.staleSample) { try M3RetentionCopyInventory.revalidate(before, using: reader) }
    }

    @Test("Duplicate object keys cannot hide unknown payload, including escaped-equivalent keys")
    func duplicateKeys() throws {
        let config = try JSONEncoder().encode(GentleLoopConfiguration.fresh(makeID: UUID.init))
        let text = try #require(String(data: config, encoding: .utf8))
        let object = try #require(JSONSerialization.jsonObject(with: config) as? [String: Any])
        var cadence = try #require(object["routineCadence"] as? [String: Any])
        cadence["unclassifiedActualCopy"] = ["synthetic": "payload"]
        let hidden = try #require(String(data: JSONSerialization.data(withJSONObject: cadence), encoding: .utf8))
        let duplicates = [
            "{\"routineCadence\":\(hidden)," + text.dropFirst(),
            text.dropLast() + ",\"routineCadence\":\(hidden)}",
            text.dropLast() + #", "\u0072outineCadence":"# + hidden + "}"
        ]
        for raw in duplicates {
            #expect(throws: M3RetentionPayloadInspection.Failure.self) {
                try M3RetentionPayloadInspection.inspect(Data(raw.utf8), role: .configuration, date: nil)
            }
        }
        #expect(try M3RetentionPayloadInspection.inspect(config, role: .configuration, date: nil) == .supportedPreservedData)
        let duplicateInArray = Data(#"[{"dayBucket":"2026-09-19","category":"session","\u0063ategory":"session","reason":"launchRecovery"}]"#.utf8)
        #expect(throws: M3RetentionPayloadInspection.Failure.self) {
            try M3RetentionPayloadInspection.inspect(duplicateInArray, role: .diagnostics, date: nil)
        }
        let diagnostic = LocalDiagnosticEntry(dayBucket: "2026-09-19", category: .session, reason: .launchRecovery)
        #expect(try M3RetentionPayloadInspection.inspect(JSONEncoder().encode([diagnostic, diagnostic]),
            role: .diagnostics, date: nil) == .supportedPreservedData)
        let plan = SelectedDayPlan(date: .init(year: 2026, month: 9, day: 19), revision: 1,
            blocks: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600,
                note: "literal {\"x\":1,\"x\":2}, [\"a\"] and \\ and \"quoted\"")])
        #expect(try M3RetentionPayloadInspection.inspect(JSONEncoder().encode(PlanEnvelope(schemaVersion: 2, plan: plan)),
            role: .plan, date: "2026-09-19") == .supportedPreservedData)
    }

    private func entry(_ path: String, in sample: M3RetentionCopySample) throws -> M3RetentionCopyEntry {
        try #require(sample.entries.first { $0.relativePath == path })
    }
    private struct PlanEnvelope: Codable { let schemaVersion: Int; let plan: SelectedDayPlan }
}

/// Test-only descriptor-relative reader. It cannot be constructed from an
/// arbitrary caller path: only a freshly created test directory is accepted.
private final class SyntheticInventoryReader: M3RetentionInventoryReading {
    let ownership: RetentionTestDirectory
    init(_ ownership: RetentionTestDirectory) throws { try ownership.validate(); self.ownership = ownership }

    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata {
        let fd = try directory(Array(path.dropLast())); defer { close(fd) }
        var info = stat()
        let result = path.last.map { fstatat(fd, $0, &info, AT_SYMLINK_NOFOLLOW) } ?? fstat(fd, &info)
        guard result == 0 else { throw CocoaError(.fileReadUnknown) }
        return Self.metadata(info)
    }
    func children(_ path: [String]) throws -> [String] {
        let fd = try directory(path)
        guard let stream = fdopendir(fd) else { close(fd); throw CocoaError(.fileReadUnknown) }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
    func contents(_ path: [String], maximumBytes: Int) throws -> Data {
        let parent = try directory(Array(path.dropLast())); defer { close(parent) }
        let fd = openat(parent, try #require(path.last), O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_size <= maximumBytes else { throw CocoaError(.fileReadUnknown) }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
            if count == 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
            guard bytes.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        }
        guard fstat(fd, &after) == 0, Self.metadata(before) == Self.metadata(after) else { throw CocoaError(.fileReadUnknown) }
        return bytes
    }
    private func directory(_ path: [String]) throws -> Int32 {
        var fd = open(ownership.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        for name in path {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
                close(fd); throw CocoaError(.fileReadUnknown)
            }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(fd); fd = next
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        }
        return fd
    }
    static func metadata(_ value: stat) -> M3RetentionFileMetadata {
        let kind: M3RetentionFileMetadata.Kind
        switch value.st_mode & S_IFMT {
        case S_IFREG: kind = .regular
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symbolicLink
        default: kind = .other
        }
        return .init(kind: kind, device: UInt64(bitPattern: Int64(value.st_dev)), inode: value.st_ino,
            links: UInt64(value.st_nlink), size: value.st_size,
            modifiedSeconds: Int64(value.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
            changedSeconds: Int64(value.st_ctimespec.tv_sec), changedNanoseconds: Int64(value.st_ctimespec.tv_nsec))
    }
}

private final class RecordingInventoryReader: M3RetentionInventoryReading {
    let base: SyntheticInventoryReader
    var listed: [[String]] = [], read: [[String]] = []
    var rootInodeOffset: UInt64 = 0
    var frozenMetadata: [String: M3RetentionFileMetadata] = [:]
    var changeSecondRootRead = false, foreignDevice = false, failContents = false, invalidNames = false
    private var rootReads = 0
    init(_ base: SyntheticInventoryReader) { self.base = base }
    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata {
        if let frozen = frozenMetadata[path.joined(separator: "/")] { return frozen }
        let m = try base.metadata(path)
        if path.isEmpty { rootReads += 1 }
        return .init(kind: m.kind, device: m.device + (foreignDevice && !path.isEmpty ? 1 : 0),
            inode: m.inode + (path.isEmpty ? rootInodeOffset + (changeSecondRootRead && rootReads > 1 ? 1 : 0) : 0),
            links: m.links, size: m.size, modifiedSeconds: m.modifiedSeconds, modifiedNanoseconds: m.modifiedNanoseconds,
            changedSeconds: m.changedSeconds, changedNanoseconds: m.changedNanoseconds)
    }
    func children(_ path: [String]) throws -> [String] {
        listed.append(path)
        return invalidNames ? ["../escape"] : try base.children(path)
    }
    func contents(_ path: [String], maximumBytes: Int) throws -> Data {
        read.append(path)
        if failContents { throw CocoaError(.fileReadUnknown) }
        return try base.contents(path, maximumBytes: maximumBytes)
    }
}

private struct InventoryFixture {
    let ownership: RetentionTestDirectory
    let reader: SyntheticInventoryReader
    init() throws { ownership = try .create(); reader = try SyntheticInventoryReader(ownership) }
    func url(_ path: String) -> URL { ownership.root.appending(path: path) }
    func write(_ path: String, _ bytes: Data) throws {
        let destination = url(path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: destination)
    }
    func remove() { try? FileManager.default.removeItem(at: ownership.root) }
    struct State: Equatable { let metadata: M3RetentionFileMetadata; let bytes: Data? }
    func tree() throws -> [String: State] {
        var result: [String: State] = [:]
        func walk(_ path: [String]) throws {
            let metadata = try reader.metadata(path)
            let bytes = metadata.kind == .regular ? try Data(contentsOf: url(path.joined(separator: "/"))) : nil
            result[path.joined(separator: "/")] = State(metadata: metadata, bytes: bytes)
            if metadata.kind == .directory {
                for child in try reader.children(path) { try walk(path + [child]) }
            }
        }
        try walk([]); return result
    }
}
