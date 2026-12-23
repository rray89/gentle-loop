import CryptoKit
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A01 persisted History tracking context", .serialized)
struct PersistedHistoryTrackingContextTests {
    private let now = instant("2026-09-20T20:00:00Z")
    private let cutoff = instant("2026-09-14T07:00:00Z")

    @Test("An empty plan derives revision, named zone and exact-byte digest from one saved blob")
    func emptyPlan() throws {
        let configuration = savedConfiguration(revision: 7)
        let f = try TrackingFixture(configuration: configuration); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        #expect(before.planDocuments.isEmpty)
        #expect(before.plannedOccurrences.isEmpty)
        let sample = try f.reader.sample(at: now)
        let bytes = try #require(before.runtime?.configuration)
        #expect(sample.context.configurationRevision == 7)
        #expect(sample.context.anchorTimeZoneIdentifier == "America/Vancouver")
        #expect(sample.context.configurationDigest == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(sample.cutoff == cutoff)
        #expect(sample.resolutionCode == "iso-monday-first")
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("Absent, corrupt, unsupported and malformed saved configuration is unavailable",
          arguments: ["absent", "empty", "corrupt", "future-schema", "negative-revision", "absent-calendar", "null-calendar", "malformed-calendar", "malformed-baseline", "invalid-zone", "fixed-offset-zone"])
    func invalidConfiguration(_ kind: String) throws {
        let bytes = try damagedConfiguration(kind)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) {
            try M3HistoryTrackingContext(persistedConfiguration: bytes)
        }
        let f = try TrackingFixture(configuration: savedConfiguration()); defer { f.remove() }
        if let bytes {
            // Deliberately damage only this new synthetic authority after setup.
            try f.repository.updateConfiguration(bytes) { _, _ in }
        } else {
            try f.repository.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: []))
        }
        let before = try f.repository.loadSnapshot(), files = try treeState(f.root)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) { try f.reader.sample(at: now) }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try treeState(f.root) == files)
    }

    @Test("Legacy configuration never borrows persisted plan or session zones, including after reopen")
    func noFallbackOrStartupBackfill() throws {
        let original = try RetentionTestData.historySnapshot()
        let f = try TrackingFixture(snapshot: original); defer { f.remove() }
        #expect(!original.plannedOccurrences.isEmpty)
        #expect(original.runtime?.session != nil)
        #expect(try JSONDecoder().decode(GentleLoopConfiguration.self,
            from: #require(original.runtime?.configuration)).workdayCalendar == nil)
        let before = try f.repository.loadSnapshot(), files = try treeState(f.root)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) { try f.reader.sample(at: now) }
        #expect(try treeState(f.root) == files)
        try f.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        let reader = M3PersistedHistoryTrackingContext(repository: reopened)
        let reopenedFiles = try treeState(f.root)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) { try reader.sample(at: now) }
        #expect(try reopened.loadSnapshot() == before)
        #expect(try treeState(f.root) == reopenedFiles)
    }

    @Test("Resolution and revalidation preserve configuration, Actual and every file without consulting sidecars")
    func zeroWrites() throws {
        let f = try TrackingFixture(configuration: savedConfiguration()); defer { f.remove() }
        // Untrusted sentinels are not authority for the read-only context seam.
        for name in [M3HistoryRetention.contextFilename, M3HistoryRetention.manifestFilename] {
            try Data("synthetic-unreadable-sentinel".utf8).write(to: f.root.appending(path: name))
        }
        let before = try f.repository.loadSnapshot(), files = try treeState(f.root)
        #expect(!before.actualIntervals.isEmpty)
        for _ in 0..<3 {
            let sample = try f.reader.sample(at: now)
            try f.reader.revalidate(sample)
            #expect(sample.cutoff == cutoff)
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try treeState(f.root) == files)
    }

    @Test("Unrelated revision, same-revision bytes, and invalidated calendar all stale an existing sample",
          arguments: ["revision", "bytes", "calendar-removed", "corrupt"])
    func staleSample(_ change: String) throws {
        let f = try TrackingFixture(configuration: savedConfiguration()); defer { f.remove() }
        let sample = try f.reader.sample(at: now)
        if change == "revision" {
            var draft = GentleLoopConfigurationDraft(try f.configuration())
            draft.appearance = .dark
            try f.store.save(draft.configuration())
        } else {
            let bytes: Data
            if change == "bytes" {
                bytes = try #require(try f.repository.loadSnapshot().runtime?.configuration) + Data("\n ".utf8)
            } else if change == "calendar-removed" {
                bytes = try #require(try damagedConfiguration("absent-calendar"))
            } else {
                bytes = Data("corrupt-synthetic-config".utf8)
            }
            try f.repository.updateConfiguration(bytes) { _, _ in }
        }
        let before = try f.repository.loadSnapshot(), files = try treeState(f.root)
        #expect(throws: M3HistoryRetentionError.stalePreview) { try f.reader.revalidate(sample) }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try treeState(f.root) == files)
        if change == "bytes" {
            let current = try f.reader.sample(at: now)
            #expect(current.context.configurationRevision == sample.context.configurationRevision)
            #expect(current.context.configurationDigest != sample.context.configurationDigest)
            #expect(current.cutoff == sample.cutoff)
        }
    }

    @Test("Concurrent configuration writers invalidate the reader's prior sample without accepting a stale save")
    func concurrentSave() async throws {
        let f = try TrackingFixture(configuration: savedConfiguration()); defer { f.remove() }
        let peer = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? peer.shutdown() }
        let sample = try f.reader.sample(at: now)
        var first = GentleLoopConfigurationDraft(try f.configuration()); first.appearance = .dark
        var second = first; second.appearance = .light
        let proposals = try [first.configuration(), second.configuration()]
        let writers = [f.store, M3GentleLoopConfigurationStore(repository: peer)]
        let results = await withTaskGroup(of: SaveOutcome.self) { group in
            for index in 0..<2 {
                group.addTask {
                    do { try writers[index].save(proposals[index]); return .saved }
                    catch GentleLoopConfigurationStoreError.staleRevision { return .stale }
                    catch { return .unexpected }
                }
            }
            var values: [SaveOutcome] = []
            for await value in group { values.append(value) }
            return values
        }
        #expect(results.filter { $0 == .saved }.count == 1)
        #expect(results.filter { $0 == .stale }.count == 1)
        let before = try f.repository.loadSnapshot(), files = try treeState(f.root)
        #expect(throws: M3HistoryRetentionError.stalePreview) { try f.reader.revalidate(sample) }
        let refreshed = try f.reader.sample(at: now)
        #expect(refreshed.context.configurationRevision == sample.context.configurationRevision + 1)
        try f.reader.revalidate(refreshed)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try treeState(f.root) == files)
    }

    @Test("Reopening preserves the same cutoff at the date line and is independent of process time zone")
    func reopenAndDeviceZoneIndependence() throws {
        let f = try TrackingFixture(configuration: savedConfiguration()); defer { f.remove() }
        let sample = try f.reader.sample(at: now)
        // At this instant Vancouver is Sunday but Kiritimati is already Monday.
        #expect(try M3HistoryRetention.mondayCutoff(at: now, zoneIdentifier: "Pacific/Kiritimati").cutoff != cutoff)
        #expect(sample.cutoff == cutoff)
        if let processZone = ProcessInfo.processInfo.environment["TZ"] {
            #expect(TimeZone.current.identifier == processZone)
        }
        try f.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        let reader = M3PersistedHistoryTrackingContext(repository: reopened)
        let before = try reopened.loadSnapshot(), files = try treeState(f.root)
        #expect(try reader.sample(at: now) == sample)
        try reader.revalidate(sample)
        #expect(try reopened.loadSnapshot() == before)
        #expect(try treeState(f.root) == files)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: M3HistoryRetention.contextFilename).path))
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: M3HistoryRetention.manifestFilename).path))
    }

    private enum SaveOutcome: Sendable { case saved, stale, unexpected }

    private func damagedConfiguration(_ kind: String) throws -> Data? {
        if kind == "absent" { return nil }
        if kind == "empty" { return Data() }
        if kind == "corrupt" { return Data("{truncated".utf8) }
        let bytes = try M3HistoryFiles.encode(savedConfiguration())
        var json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        switch kind {
        case "future-schema": json["schemaVersion"] = 99
        case "negative-revision": json["revision"] = -1
        case "absent-calendar": json.removeValue(forKey: "workdayCalendar")
        case "null-calendar": json["workdayCalendar"] = NSNull()
        case "malformed-calendar": json["workdayCalendar"] = ["anchorTimeZoneIdentifier": "America/Vancouver"]
        default:
            var calendar = try #require(json["workdayCalendar"] as? [String: Any])
            if kind == "malformed-baseline" { calendar["baselineRules"] = [] }
            else { calendar["anchorTimeZoneIdentifier"] = kind == "invalid-zone" ? "Invalid/Nowhere" : "GMT+0800" }
            json["workdayCalendar"] = calendar
        }
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }
}

private func savedConfiguration(revision: Int = 0) -> GentleLoopConfiguration {
    let rules = GentleLoopConfiguration.fresh { UUID() }.workdayRules
    return .init(revision: revision, workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
        workdayCalendar: .init(anchorTimeZoneIdentifier: "America/Vancouver", baselineRules: rules))
}

/// New synthetic data only: no path/import initializer and no clear capability.
private struct TrackingFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a01-context-test-\(UUID())")
    let repository: CoreDataM3DataRepository
    var storeURL: URL { root.appending(path: M3DataBootstrap.storeFilename) }
    var reader: M3PersistedHistoryTrackingContext { .init(repository: repository) }
    var store: M3GentleLoopConfigurationStore { .init(repository: repository) }

    init(configuration: GentleLoopConfiguration) throws {
        let actual = M3ActualInterval(executionID: UUID(), kind: .focus,
            startedAt: instant("2026-09-01T17:00:00Z"), endedAt: instant("2026-09-01T17:30:00Z"),
            plannedOccurrenceID: nil, reasonCode: "synthetic-context-test")
        try self.init(snapshot: .init(plannedOccurrences: [], actualIntervals: [actual],
            runtime: .init(deviceID: UUID(), configuration: M3HistoryFiles.encode(configuration),
                session: nil, onboarding: nil, activeExecutionID: nil), quarantine: []))
    }

    init(snapshot: M3DataSnapshot) throws {
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: M3DataBootstrap.storeFilename))
        try repository.install(snapshot)
    }

    func configuration() throws -> GentleLoopConfiguration { try #require(try store.load()) }
    func remove() { try? repository.shutdown(); try? FileManager.default.removeItem(at: root) }
}

private struct FileState: Equatable {
    let data: Data
    let modifiedAt: Date?
    let createdAt: Date?
}

private func treeState(_ root: URL) throws -> [String: FileState] {
    var result: [String: FileState] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
        let url = root.appending(path: name)
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey])
        if values.isDirectory == true {
            for (path, state) in try treeState(url) { result[name + "/" + path] = state }
        } else {
            result[name] = try FileState(data: Data(contentsOf: url),
                modifiedAt: values.contentModificationDate, createdAt: values.creationDate)
        }
    }
    return result
}

private func instant(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
