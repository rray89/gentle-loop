import CoreData
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 coherent typed retention observation", .serialized)
struct CoherentRetentionReadTests {
    @Test("Typed reads refresh a deliberately retained stale Core Data object after a peer commit")
    func peerCacheFreshness() throws {
        let f = try CoherentFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let first = try reader.sampleAuthority()
        let context = try storedContext(f.repository)
        let retained = try context.performAndWait {
            let object = try runtime(in: context)
            _ = object.value(forKey: "configuration") // Materialize the fault before the peer saves.
            return object
        }
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { try? peer.shutdown() }
        let updated = try f.configurationBytes(revision: 2)
        try peer.withHistoryAccess { _ in
            try peer.updateConfiguration(updated) { _, _ in }
            try updated.write(to: f.root.appending(path: "configuration-v1.json"))
        }
        // This is a real cached object, not an injected return value. Keeping
        // it alive ensures a refetch without refresh would retain old fields.
        let cached = context.performAndWait {
            context.registeredObjects.first { $0.entity.name == "M3RuntimeState" }?.value(forKey: "configuration") as? Data
        }
        #expect(cached == first.snapshot.runtime?.configuration)
        let before = try f.tree()
        try withExtendedLifetime(retained) {
            let current = try reader.sampleAuthority()
            #expect(current.snapshot.runtime?.configuration == updated)
            #expect(current.copies.inventory.entries.first { $0.role == .configuration }?.digest == M3HistoryFiles.digest(updated))
            #expect(current.snapshot == (try peer.loadSnapshot()))
            #expect(current.snapshot.actualIntervals == f.snapshot.actualIntervals)
            #expect(current.copies.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
            #expect(current.copies.inventory.entries.first { $0.role == .authorityStore }?.payload == .unknown)
            #expect(current.copies.inventory.entries.contains { $0.relativePath == "unknown" && $0.issues.contains(.unknownPath) })
            for _ in 0..<3 { #expect(try reader.sampleAuthority() == current); try reader.revalidate(current) }
            #expect(try reader.sample() == current.copies)
        }
        #expect(throws: M3RetentionInventoryError.staleSample) { try reader.revalidate(first) }
        #expect(try f.tree() == before)
    }

    @Test("A writer's intermediate typed/file state is refused until both changes commit under its lease")
    func controlledWriterBoundary() throws {
        let f = try CoherentFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let initial = try reader.sampleAuthority()
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let updated = try f.configurationBytes(revision: 3)
        let other = try CoherentFixture(); defer { if safeToClean { other.remove() } }
        let otherReader = try M3RetentionInventoryReader(repository: other.repository)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let worker = RetentionTestWorker {
            try peer.withHistoryAccess { _ in
                try peer.updateConfiguration(updated) { _, _ in }
                entered.signal()
                guard resume.wait(timeout: .now() + 10) == .success else { throw CoherentTestError.timeout }
                try updated.write(to: f.root.appending(path: "configuration-v1.json"))
            }
        }
        defer {
            safeToClean = worker.join(releasing: { resume.signal() }, timeout: .now() + 10)
            #expect(safeToClean, "Unfinished worker: retaining synthetic roots \(f.root.path), \(other.root.path)")
        }
        try worker.start()
        try #require(entered.wait(timeout: .now() + 10) == .success)
        #expect(try Data(contentsOf: f.root.appending(path: "configuration-v1.json")) == initial.snapshot.runtime?.configuration)
        #expect(throws: M3RetentionReaderError.leaseBusy(".gentle-loop-v1.lock")) { try reader.sampleAuthority() }
        // Legacy must have been released when the second lease was busy.
        try f.expectAvailableLease(".selected-day-plans-v1.lock")
        #expect(try otherReader.sampleAuthority().snapshot == other.snapshot)
        resume.signal()
        try #require(worker.wait(timeout: .now() + 10) == .success)
        #expect(worker.error == nil)
        let after = try reader.sampleAuthority()
        #expect(after.snapshot.runtime?.configuration == updated)
        #expect(after.copies.inventory.entries.first { $0.role == .configuration }?.digest == M3HistoryFiles.digest(updated))
        #expect(throws: M3RetentionInventoryError.staleSample) { try reader.revalidate(initial) }
    }

    @Test("Typed observation refuses unsaved changes without discarding them; metadata-only reads remain compatible")
    func pendingChangesPreserved() throws {
        let f = try CoherentFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let context = try storedContext(f.repository)
        let updated = try f.configurationBytes(revision: 4)
        try context.performAndWait { try runtime(in: context).setValue(updated, forKey: "configuration") }
        defer { context.performAndWait { context.rollback() } }
        let before = try f.tree(), files = try reader.sample()
        try reader.revalidate(files)
        #expect(throws: M3RetentionReaderError.unsavedContextChanges) { try reader.sampleAuthority() }
        try context.performAndWait {
            #expect(context.hasChanges)
            let pending = try runtime(in: context).value(forKey: "configuration") as? Data
            #expect(pending == updated)
        }
        try f.expectAvailableLease(".selected-day-plans-v1.lock")
        try f.expectAvailableLease(".gentle-loop-v1.lock")
        #expect(try f.tree() == before)
        context.performAndWait { context.rollback() }
        #expect(try reader.sampleAuthority().snapshot == f.snapshot)
    }

    @Test("A typed decoding failure releases both leases and preserves invalid source bytes for retry")
    func failedTypedFetch() throws {
        let f = try CoherentFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let context = try storedContext(f.repository)
        // Deliberately corrupt only a new synthetic typed field through public
        // Core Data APIs. No platform-private API or production hook is used.
        try f.repository.withHistoryAccess { _ in
            let request = NSFetchRequest<NSManagedObject>(entityName: "M3ActualInterval")
            let object = try #require(context.fetch(request).first)
            object.setValue("unsupported-fixture-kind", forKey: "kind")
            try context.save()
        }
        let before = try f.tree(), files = try reader.sample()
        for _ in 0..<2 {
            #expect(throws: M3DataRepositoryError.self) { try reader.sampleAuthority() }
            try f.expectAvailableLease(".selected-day-plans-v1.lock")
            try f.expectAvailableLease(".gentle-loop-v1.lock")
            #expect(try reader.sample() == files)
            #expect(try f.tree() == before)
        }
    }

    @Test("Foreign/closed instances and reverse lock entry cannot admit typed reads")
    func admissionAndLifecycle() throws {
        let f = try CoherentFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let other = try CoherentFixture(); defer { other.remove() }
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try other.repository.sampleRetentionAuthority(reader) }
        _ = try f.repository.withHistoryAccess { _ in
            #expect(throws: M3RetentionReaderError.nestedAuthorityLease) { try reader.sampleAuthority() }
        }
        _ = try FileSelectedDayPlanStore.withAuthorityLock(at: f.root.appending(path: "selected-day-plans-v1")) {
            #expect(throws: M3RetentionReaderError.leaseBusy(".selected-day-plans-v1.lock")) { try reader.sampleAuthority() }
        }
        let sample = try reader.sampleAuthority()
        try f.repository.shutdown()
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try reader.sampleAuthority() }
        #expect(throws: M3RetentionReaderError.repositoryUnavailable) { try reader.revalidate(sample) }
    }

    @Test("Typed reads reject replaced roots/stores/locks before any context refresh",
          arguments: ["root", "gentle-loop-v1.sqlite", ".gentle-loop-v1.lock"])
    func replacement(replacedName: String) throws {
        let f = try CoherentFixture(); defer { f.remove() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let context = try storedContext(f.repository)
        let pending = try f.configurationBytes(revision: 5)
        try context.performAndWait { try runtime(in: context).setValue(pending, forKey: "configuration") }
        defer { context.performAndWait { context.rollback() } }
        let target = replacedName == "root" ? f.root : f.root.appending(path: replacedName)
        let saved = f.parent.appending(path: "saved-original")
        try FileManager.default.moveItem(at: target, to: saved)
        defer {
            do { try FileManager.default.removeItem(at: target); try FileManager.default.moveItem(at: saved, to: target) }
            catch { Issue.record(error, "Restore original synthetic namespace before shutdown") }
        }
        try FileManager.default.copyItem(at: saved, to: target)
        let before = try f.tree()
        #expect(throws: M3RetentionReaderError.identityChanged) { try reader.sampleAuthority() }
        let retained = try context.performAndWait {
            #expect(context.hasChanges)
            return try runtime(in: context).value(forKey: "configuration") as? Data
        }
        #expect(retained == pending)
        #expect(try f.tree() == before)
    }
}

private enum CoherentTestError: Error { case timeout }
// White-box access is limited to our own Swift object's stored context in this
// test file. It avoids adding a mutable production/debug callback or exposing a
// Core Data context through the read-only API. All callers use fresh fixtures.
private func storedContext(_ repository: CoreDataM3DataRepository) throws -> NSManagedObjectContext {
    try #require(Mirror(reflecting: repository).children.first { $0.label == "context" }?.value as? NSManagedObjectContext)
}

private func runtime(in context: NSManagedObjectContext) throws -> NSManagedObject {
    try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "M3RuntimeState")).first)
}

private struct CoherentFixture: Sendable {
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
