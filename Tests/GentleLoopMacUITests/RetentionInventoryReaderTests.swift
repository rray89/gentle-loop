import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 descriptor-bound inventory reader", .serialized)
struct RetentionInventoryReaderTests {
    @Test("Real existing leases and descriptor reads preserve synthetic bytes and durable metadata")
    func readOnlySample() throws {
        let f = try ReaderFixture(); defer { f.remove() }
        try f.write("diagnostics-v1.json", Data("[]".utf8))
        try f.write("unknown/subdir/configuration-v1.json", Data("opaque unknown subtree".utf8))
        let plans = f.root.appending(path: "selected-day-plans-v1")
        try FileSelectedDayPlanStore(rootURL: plans).replace(
            .init(date: .init(year: 2026, month: 9, day: 19), revision: 1, blocks: []), expectedRevision: 0)
        let planBytes = try Data(contentsOf: plans.appending(path: "selected-day-2026-09-19.json"))
        try f.write("legacy-json-backups/2026-09-19T03-00-00Z-51A79FF2-5550-4ECD-B2C2-C5241A405900/selected-day-plans-v1/selected-day-2026-09-19.json", planBytes)
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let before = try f.tree()
        let value = try reader.sample()
        try reader.revalidate(value)
        for _ in 0..<3 { #expect(try reader.sample() == value) }
        #expect(value.inventory.issues.isEmpty)
        #expect(value.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(value.lockedFiles.count == 2)
        #expect(value.inventory.entries.filter { $0.role == .plan }.count == 2)
        #expect(value.inventory.entries.contains { $0.relativePath == "unknown" && $0.issues.contains(.unknownPath) })
        #expect(!value.inventory.entries.contains { $0.relativePath.hasPrefix("unknown/") })
        #expect(value.inventory.entries.first { $0.role == .authorityStore }?.payload == .unknown)
        #expect(try f.tree() == before)
        // Device comparison used by every descriptor open is a pure guard;
        // this is injected identity evidence, not a privileged mount test.
        try value.boundRoot.requireDevice(value.boundRoot.device)
        #expect(throws: M3RetentionReaderError.differentDevice) {
            try value.boundRoot.requireDevice(value.boundRoot.device + 1)
        }
    }

    @Test("Replacing the bound root or an ancestor is refused even while original descriptors remain open")
    func namespaceReplacement() throws {
        for ancestor in [false, true] {
            let f = try ReaderFixture(); defer { f.remove() }
            let reader = try M3RetentionInventoryReader(repository: f.repository)
            let source = ancestor ? f.parent : f.root
            let saved = f.ownership.root.appending(path: "saved-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: source, to: saved)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("replacement-synthetic-sentinel".utf8).write(to: source.appending(path: "unowned"))
            defer {
                try? FileManager.default.removeItem(at: source)
                try? FileManager.default.moveItem(at: saved, to: source)
            }
            let replacementBefore = try Data(contentsOf: source.appending(path: "unowned"))
            #expect(throws: M3RetentionReaderError.identityChanged) { try reader.sample() }
            #expect(try Data(contentsOf: source.appending(path: "unowned")) == replacementBefore)
        }
    }

    @Test("Store and lock inode replacement invalidates binding without adopting same-byte copies")
    func boundFileReplacement() throws {
        for name in ["gentle-loop-v1.sqlite", ".selected-day-plans-v1.lock", ".gentle-loop-v1.lock"] {
            let f = try ReaderFixture(); defer { f.remove() }
            let reader = try M3RetentionInventoryReader(repository: f.repository)
            let target = f.root.appending(path: name), saved = f.ownership.root.appending(path: "original")
            let bytes = try Data(contentsOf: target)
            try FileManager.default.moveItem(at: target, to: saved)
            try bytes.write(to: target)
            defer {
                try? FileManager.default.removeItem(at: target)
                try? FileManager.default.moveItem(at: saved, to: target)
            }
            #expect(throws: M3RetentionReaderError.identityChanged) { try reader.sample() }
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test("A symbolic replacement root cannot be followed by an existing or newly bound reader")
    func symbolicRoot() throws {
        let f = try ReaderFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let saved = f.ownership.root.appending(path: "saved-root")
        try FileManager.default.moveItem(at: f.root, to: saved)
        try FileManager.default.createSymbolicLink(at: f.root, withDestinationURL: saved)
        defer {
            try? FileManager.default.removeItem(at: f.root)
            try? FileManager.default.moveItem(at: saved, to: f.root)
        }
        let configuration = saved.appending(path: "configuration-v1.json"), before = try Data(contentsOf: configuration)
        #expect(throws: M3RetentionReaderError.identityChanged) { try reader.sample() }
        #expect(throws: M3RetentionReaderError.unsafePath) { try M3RetentionInventoryReader(repository: f.repository) }
        #expect(try Data(contentsOf: configuration) == before)
    }

    @Test("Missing and linked lease files are rejected without creating or replacing them")
    func unsafeLease() throws {
        for kind in ["missing", "symbolic", "hard"] {
            let f = try ReaderFixture(); defer { f.remove() }
            let target = f.root.appending(path: ".selected-day-plans-v1.lock")
            try FileManager.default.removeItem(at: target)
            let other = f.root.appending(path: "synthetic-target")
            try Data("retain".utf8).write(to: other)
            if kind == "symbolic" { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: other) }
            if kind == "hard" { try FileManager.default.linkItem(at: other, to: target) }
            let before = try f.tree()
            #expect(throws: M3RetentionReaderError.leaseUnavailable(".selected-day-plans-v1.lock")) {
                try M3RetentionInventoryReader(repository: f.repository)
            }
            #expect(try f.tree() == before)
        }
    }

    @Test("Linked ordinary files remain concrete blockers; unknown directories and candidates stay preserved")
    func linkedCopies() throws {
        let f = try ReaderFixture(); defer { f.remove() }
        try f.write("target", Data("synthetic".utf8))
        try FileManager.default.createSymbolicLink(at: f.root.appending(path: "session-v1.json"), withDestinationURL: f.root.appending(path: "missing"))
        try FileManager.default.linkItem(at: f.root.appending(path: "target"), to: f.root.appending(path: "entitlement-v1.json"))
        try f.write("gentle-loop-v1.migration-51A79FF2-5550-4ECD-B2C2-C5241A405900.sqlite", Data("opaque".utf8))
        try f.write("reset-in-progress-v1.json", Data("opaque".utf8))
        try f.write("gentle-loop-v1.sqlite-wal", Data("opaque".utf8))
        let reader = try M3RetentionInventoryReader(repository: f.repository), before = try f.tree()
        let sample = try reader.sample().inventory
        #expect(sample.entries.contains { $0.relativePath == "session-v1.json" && $0.issues.contains(.symbolicLink) })
        #expect(sample.entries.contains { $0.relativePath == "entitlement-v1.json" && $0.issues.contains(.hardLink) })
        #expect(sample.entries.contains { $0.issues.contains(.competingAdoption) })
        #expect(sample.entries.contains { $0.issues.contains(.competingReset) })
        #expect(sample.entries.contains { $0.issues.contains(.sqliteCompanion) })
        #expect(try f.tree() == before)
        // Remove only this synthetic fake WAL before normal fixture shutdown.
        try FileManager.default.removeItem(at: f.root.appending(path: "gentle-loop-v1.sqlite-wal"))
    }

    @Test("Actual legacy and authority contention fail promptly, release acquired locks, and reject reversed nesting")
    func leaseContention() throws {
        let f = try ReaderFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let before = try f.tree()
        // The real legacy API uses this very inode; same-thread entry must not
        // wait on its own flock. There is deliberately no authority marker in
        // this fixture, so legacy admission reaches its operation normally.
        try FileSelectedDayPlanStore.withAuthorityLock(at: f.root.appending(path: "selected-day-plans-v1")) {
            #expect(throws: M3RetentionReaderError.leaseBusy(".selected-day-plans-v1.lock")) { try reader.sample() }
        }
        #expect(throws: M3RetentionReaderError.nestedAuthorityLease) {
            try f.repository.withHistoryAccess { _ in try reader.sample() }
        }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = RetentionTestWorker {
            try M3AuthorityLock.withLock(at: f.root) {
                entered.signal()
                if release.wait(timeout: .now() + 10) != .success { throw ReaderTestError.timeout }
            }
        }
        defer {
            safeToClean = worker.join(releasing: { release.signal() }, timeout: .now() + 10)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        try worker.start()
        try #require(entered.wait(timeout: .now() + 10) == .success)
        #expect(throws: M3RetentionReaderError.leaseBusy(".gentle-loop-v1.lock")) { try reader.sample() }
        // The reader first acquired legacy, then failed authority. Legacy must
        // have been released while the competing authority holder still runs.
        let legacy = open(f.root.appending(path: ".selected-day-plans-v1.lock").path, O_RDONLY | O_NOFOLLOW)
        #expect(legacy >= 0)
        if legacy >= 0 { #expect(flock(legacy, LOCK_EX | LOCK_NB) == 0); flock(legacy, LOCK_UN); close(legacy) }
        release.signal()
        try #require(worker.wait(timeout: .now() + 10) == .success)
        #expect(worker.error == nil)
        _ = try reader.sample()
        #expect(try f.tree() == before)
    }

    @Test("Unleased ordinary byte changes stale samples; a shut-down repository cannot admit a reader")
    func revalidationAndLifecycle() throws {
        let f = try ReaderFixture(); defer { f.remove() }
        try f.write("diagnostics-v1.json", Data("[ ]".utf8))
        let reader = try M3RetentionInventoryReader(repository: f.repository), sample = try reader.sample()
        let peer = try ReaderFixture(); defer { peer.remove() }
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try peer.repository.sampleRetentionInventory(reader) }
        try f.write("diagnostics-v1.json", Data("[\n]".utf8))
        let before = try f.tree()
        #expect(throws: M3RetentionInventoryError.staleSample) { try reader.revalidate(sample) }
        #expect(try f.tree() == before)
        try f.repository.shutdown()
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try reader.sample() }
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try M3RetentionInventoryReader(repository: f.repository) }
    }

    @Test("Peer shutdown waits for authority while readers refuse contention and preserve both roots")
    func peerShutdownLease() throws {
        let f = try ReaderFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        try f.write("unknown/retain.bin", Data("unowned synthetic evidence".utf8))
        let snapshot = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: UUID(), kind: .focus,
                  startedAt: Date(timeIntervalSince1970: 10), endedAt: Date(timeIntervalSince1970: 20), plannedOccurrenceID: nil),
        ], runtime: nil, quarantine: [])
        try f.repository.install(snapshot)
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let other = try ReaderFixture(); defer { if safeToClean { other.remove() } }
        let otherReader = try M3RetentionInventoryReader(repository: other.repository)
        let otherSample = try otherReader.sample(), otherBefore = try other.tree()
        let before = try f.tree()

        // This is the same lease inode held by inventory. A separate open-file
        // description models another holder without taking the process mutex.
        let lease = open(f.root.appending(path: ".gentle-loop-v1.lock").path, O_RDONLY | O_NOFOLLOW)
        guard lease >= 0 else { throw ReaderTestError.timeout }
        defer { flock(lease, LOCK_UN); close(lease) }
        #expect(flock(lease, LOCK_EX | LOCK_NB) == 0)
        let worker = RetentionTestWorker { try peer.shutdown() }
        defer {
            safeToClean = worker.join(releasing: { flock(lease, LOCK_UN) }, timeout: .now() + 10)
            #expect(safeToClean, "Unfinished worker: retaining synthetic roots \(f.root.path), \(other.root.path)")
        }
        try worker.start()
        try #require(worker.started.wait(timeout: .now() + 10) == .success)
        let whileHeld = worker.wait(timeout: .now() + 0.5)
        #expect(whileHeld == .timedOut)
        #expect(throws: M3RetentionReaderError.leaseBusy(".gentle-loop-v1.lock")) { try reader.sample() }
        #expect(try otherReader.sample() == otherSample)
        #expect(try f.tree() == before)
        flock(lease, LOCK_UN)
        if whileHeld == .timedOut { try #require(worker.wait(timeout: .now() + 10) == .success) }
        #expect(worker.error == nil)
        try peer.shutdown()
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try peer.loadSnapshot() }
        #expect(try f.repository.loadSnapshot() == snapshot)
        #expect(try f.tree() == before)
        #expect(try other.tree() == otherBefore)
        let sample = try reader.sample()
        #expect(sample.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(sample.inventory.entries.contains { $0.relativePath == "unknown" && $0.issues.contains(.unknownPath) })
    }

    @Test("Public shutdown rejects caller-held authority before hopping to either repository context")
    func nestedShutdown() throws {
        let f = try ReaderFixture(); defer { f.remove() }
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { try? peer.shutdown() }
        let before = try f.tree()
        try M3AuthorityLock.withLock(at: f.root) {
            #expect(throws: M3DataRepositoryError.storeUnavailable) { try f.repository.shutdown() }
            #expect(throws: M3DataRepositoryError.storeUnavailable) { try peer.shutdown() }
        }
        try f.repository.withHistoryAccess { _ in
            #expect(throws: M3DataRepositoryError.storeUnavailable) { try f.repository.shutdown() }
            #expect(throws: M3DataRepositoryError.storeUnavailable) { try peer.shutdown() }
        }
        #expect(try f.tree() == before)
        #expect(try peer.loadSnapshot() == f.repository.loadSnapshot())
        try f.repository.shutdown()
        // An already closed instance has no physical work and must not need a
        // fresh lease, even while a different open-file description holds it.
        let lease = open(f.root.appending(path: ".gentle-loop-v1.lock").path, O_RDONLY | O_NOFOLLOW)
        guard lease >= 0 else { throw ReaderTestError.timeout }
        defer { flock(lease, LOCK_UN); close(lease) }
        #expect(flock(lease, LOCK_EX | LOCK_NB) == 0)
        try f.repository.shutdown()
    }
}

private enum ReaderTestError: Error { case timeout }
private struct ReaderFixture: Sendable {
    let ownership: RetentionTestDirectory
    let parent: URL
    let root: URL
    let repository: CoreDataM3DataRepository
    init() throws {
        ownership = try .create()
        // Foundation keeps the system /var alias even after its own symlink
        // resolution. Resolve only this freshly owned test root with POSIX;
        // the production reader itself must never follow arbitrary aliases.
        guard let physical = realpath(ownership.root.path, nil) else { throw CocoaError(.fileReadUnknown) }
        let ownedRoot = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        free(physical)
        parent = ownedRoot.appending(path: "parent")
        root = parent.appending(path: "data")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileGentleLoopConfigurationStore(url: root.appending(path: "configuration-v1.json"))
            .save(.fresh(makeID: UUID.init))
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
    }
    func write(_ path: String, _ bytes: Data) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }
    func remove() { try? repository.shutdown(); try? FileManager.default.removeItem(at: ownership.root) }
    struct State: Equatable {
        let device: Int32; let inode: UInt64; let mode: UInt16; let links: UInt16; let size: Int64
        let modified: [Int]; let changed: [Int]; let bytes: Data?
    }
    func tree() throws -> [String: State] {
        var result: [String: State] = [:]
        func walk(_ url: URL, _ path: String) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            let bytes = info.st_mode & S_IFMT == S_IFREG ? try Data(contentsOf: url) : nil
            result[path] = .init(device: info.st_dev, inode: info.st_ino, mode: info.st_mode, links: info.st_nlink, size: info.st_size,
                modified: [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec], changed: [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec], bytes: bytes)
            if info.st_mode & S_IFMT == S_IFDIR {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try walk(url.appending(path: name), path + "/" + name)
                }
            }
        }
        try walk(root, ""); return result
    }
}
