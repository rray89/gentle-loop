import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 reset write serialization", .serialized)
struct ResetSerializationTests {
    @Test("Reset writes wait for the inventory lease before changing any payload", arguments: ResetWrite.allCases)
    private func inventoryContention(operation: ResetWrite) throws {
        let f = try ResetSerializationFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        if operation == .complete { try f.begin() }
        let reader = try M3RetentionInventoryReader(repository: f.repository)
        let before = try f.bytes()
        let lease = try f.hold(operation.lockName)
        defer { flock(lease, LOCK_UN); close(lease) }
        let worker = RetentionTestWorker { try f.perform(operation) }
        defer {
            safeToClean = worker.join(releasing: { flock(lease, LOCK_UN) }, timeout: .now() + 10)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        try worker.start()
        try #require(worker.started.wait(timeout: .now() + 10) == .success)
        let whileHeld = worker.wait(timeout: .now() + 0.5)
        #expect(whileHeld == .timedOut)
        #expect(try f.bytes() == before)
        #expect(throws: M3RetentionReaderError.leaseBusy(operation.lockName)) { try reader.sample() }
        flock(lease, LOCK_UN)
        if whileHeld == .timedOut { try #require(worker.wait(timeout: .now() + 10) == .success) }
        #expect(worker.error == nil)
        try f.expectCompleted(operation)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
        let sampled = try reader.sample()
        #expect(sampled.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
    }

    @Test("Caller-held M3 rejects reset writes before legacy admission, even across roots")
    func reversedOrForeignNesting() throws {
        let f = try ResetSerializationFixture(); defer { f.remove() }
        let other = try ResetSerializationFixture(); defer { other.remove() }
        try f.begin(); try other.begin()
        let before = try f.bytes(), otherBefore = try other.bytes()
        // If replaceForReset attempts legacy before rejecting M3, this exact
        // same-thread contention cannot finish. No context hop is involved.
        let legacy = try f.hold(".selected-day-plans-v1.lock")
        defer { flock(legacy, LOCK_UN); close(legacy) }
        try M3AuthorityLock.withLock(at: f.root) {
            for operation in ResetWrite.allCases {
                #expect(throws: M3DataRepositoryError.storeUnavailable) { try f.perform(operation) }
                #expect(throws: M3DataRepositoryError.storeUnavailable) { try other.perform(operation) }
            }
        }
        #expect(try f.bytes() == before)
        #expect(try other.bytes() == otherBefore)
        let wrongRootStore = FileGentleLoopConfigurationStore(url: f.configurationURL, planAuthorityRootURL: other.planRoot)
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try wrongRootStore.replaceForReset(f.replacement) }
        #expect(try f.bytes() == before)
        #expect(try other.bytes() == otherBefore)
        // A different root's independent reset stays within its own files.
        try other.store.replaceForReset(other.replacement)
        try other.expectCompleted(.configuration)
        #expect(try f.bytes() == before)
    }

    @Test("Unavailable lease preserves marker/configuration bytes and allows retry", arguments: ResetWrite.allCases)
    private func lockFailureRetry(operation: ResetWrite) throws {
        let f = try ResetSerializationFixture(); defer { f.remove() }
        try f.begin()
        let lease = f.root.appending(path: operation.lockName)
        try FileManager.default.removeItem(at: lease)
        try FileManager.default.createDirectory(at: lease, withIntermediateDirectories: false)
        let before = try f.bytes()
        #expect(throws: (any Error).self) { try f.perform(operation) }
        #expect(try f.bytes() == before)
        try FileManager.default.removeItem(at: lease)
        try f.perform(operation)
        try f.expectCompleted(operation)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("Legacy then M3 marker completion preserves the staged-reset order")
    func existingCommitOrder() throws {
        let f = try ResetSerializationFixture(); defer { f.remove() }
        try f.begin()
        _ = try ResetRecoveryCoordinator.stageSelectedDayPlans(in: f.root)
        let stage = f.root.appending(path: ".selected-day-plans-v1.reset-stage")
        #expect(FileManager.default.fileExists(atPath: stage.path))
        let snapshot = try f.repository.loadSnapshot()
        try ResetRecoveryCoordinator.commitSelectedDayPlanReset(in: f.root)
        #expect(!ResetRecoveryCoordinator.isPending(in: f.root))
        #expect(!FileManager.default.fileExists(atPath: stage.path))
        try ResetRecoveryCoordinator.commitSelectedDayPlanReset(in: f.root)
        #expect(try f.repository.loadSnapshot() == snapshot)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("A retired legacy writer cannot reset JSON configuration")
    func retiredLegacyWriter() throws {
        let f = try ResetSerializationFixture(); defer { f.remove() }
        try Data("authority evidence".utf8).write(to: f.root.appending(path: M3DataBootstrap.authorityMarkerFilename))
        let before = try f.bytes()
        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) { try f.store.replaceForReset(f.replacement) }
        #expect(try f.bytes() == before)
    }

    @Test("Nil and no-store reset paths do not open or create SQLite")
    func noStoreCompatibility() throws {
        let ownership = try RetentionTestDirectory.create()
        defer { try? FileManager.default.removeItem(at: ownership.root) }
        let root = ownership.root.appending(path: "not-created-yet")
        let configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let progress = OnboardingProgress.fresh(configuration: configuration, launchAtLoginEnabled: false)
        #expect(try !ResetRecoveryCoordinator.begin(in: nil, configuration: configuration, onboardingProgress: progress))
        try ResetRecoveryCoordinator.complete(in: nil)
        try ResetRecoveryCoordinator.complete(in: root)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try FileGentleLoopConfigurationStore(url: root.appending(path: "configuration-v1.json"),
            planAuthorityRootURL: root.appending(path: "selected-day-plans-v1")).replaceForReset(configuration)
        #expect(try ResetRecoveryCoordinator.begin(in: root, configuration: configuration, onboardingProgress: progress))
        try ResetRecoveryCoordinator.complete(in: root)
        try ResetRecoveryCoordinator.complete(in: root)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: M3DataBootstrap.storeFilename).path))
        #expect(try FileGentleLoopConfigurationStore(url: root.appending(path: "configuration-v1.json")).load() == configuration)
    }

    @Test("Marker write and deletion failures retain recovery evidence and release the lease")
    func markerIOFailureRetry() throws {
        let f = try ResetSerializationFixture(); defer { f.remove() }
        try f.begin()
        let before = try f.bytes()
        // This macOS test runs as the ordinary developer account. Directory
        // write denial leaves the existing lock readable/writable but prevents
        // both atomic marker replacement and unlinking the marker.
        try #require(geteuid() != 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.root.path)
        do {
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.root.path) }
            #expect(throws: (any Error).self) { try f.begin() }
            #expect(throws: (any Error).self) { try ResetRecoveryCoordinator.complete(in: f.root) }
            #expect(try f.bytes() == before)
        }
        try f.begin()
        try ResetRecoveryCoordinator.complete(in: f.root)
        #expect(!ResetRecoveryCoordinator.isPending(in: f.root))
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("Configuration backup and primary failures retain the existing partial-write retry semantics", arguments: [false, true])
    func configurationPartialFailure(primaryFails: Bool) throws {
        let f = try ResetSerializationFixture(); defer { f.remove() }
        try f.begin()
        let marker = try Data(contentsOf: f.markerURL)
        let target = primaryFails ? f.configurationURL : f.backupURL
        let held = f.root.appending(path: "held-original")
        let originalBytes = try Data(contentsOf: target)
        try FileManager.default.moveItem(at: target, to: held)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try f.store.replaceForReset(f.replacement) }
        #expect(try Data(contentsOf: held) == originalBytes)
        #expect(try Data(contentsOf: f.markerURL) == marker)
        if primaryFails {
            #expect(try FileGentleLoopConfigurationStore(url: f.backupURL).load() == f.replacement)
        } else {
            #expect(try Data(contentsOf: f.configurationURL) == originalBytes)
        }
        try FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: held, to: target)
        try f.store.replaceForReset(f.replacement)
        try f.expectCompleted(.configuration)
        #expect(try Data(contentsOf: f.markerURL) == marker)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }
}

private enum ResetWrite: String, CaseIterable, Sendable {
    case configuration, begin, complete
    var lockName: String { self == .configuration ? ".selected-day-plans-v1.lock" : ".gentle-loop-v1.lock" }
}

private enum ResetSerializationTestError: Error { case unavailable }
private struct ResetSerializationFixture: Sendable {
    let ownership: RetentionTestDirectory
    let root: URL
    let repository: CoreDataM3DataRepository
    let original: GentleLoopConfiguration
    let replacement: GentleLoopConfiguration
    var store: FileGentleLoopConfigurationStore { .init(url: configurationURL) }
    var configurationURL: URL { root.appending(path: "configuration-v1.json") }
    var backupURL: URL { root.appending(path: "configuration-v1.backup.json") }
    var markerURL: URL { root.appending(path: ResetRecoveryCoordinator.markerFilename) }
    var planRoot: URL { root.appending(path: "selected-day-plans-v1") }
    var unknownURL: URL { root.appending(path: "unowned-evidence") }
    let unknownBytes = Data("preserve unknown synthetic evidence".utf8)
    init() throws {
        ownership = try .create()
        guard let resolved = realpath(ownership.root.path, nil) else { throw ResetSerializationTestError.unavailable }
        root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        original = .fresh(makeID: UUID.init)
        replacement = .fresh(makeID: UUID.init)
        let configuration = root.appending(path: "configuration-v1.json")
        try FileGentleLoopConfigurationStore(url: configuration).save(original)
        try FileGentleLoopConfigurationStore(url: configuration).save(original)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
        try unknownBytes.write(to: root.appending(path: "unowned-evidence"))
    }
    func begin() throws {
        #expect(try ResetRecoveryCoordinator.begin(in: root, configuration: replacement,
            onboardingProgress: .fresh(configuration: replacement, launchAtLoginEnabled: false)))
    }
    func perform(_ operation: ResetWrite) throws {
        switch operation {
        case .configuration: try store.replaceForReset(replacement)
        case .begin: try begin()
        case .complete: try ResetRecoveryCoordinator.complete(in: root)
        }
    }
    func expectCompleted(_ operation: ResetWrite) throws {
        switch operation {
        case .configuration:
            #expect(try store.load() == replacement)
            #expect(try Data(contentsOf: configurationURL) == Data(contentsOf: backupURL))
        case .begin:
            let plan = try JSONDecoder().decode(ResetRecoveryPlan.self, from: Data(contentsOf: markerURL))
            #expect(plan.configuration == replacement)
        case .complete: #expect(!ResetRecoveryCoordinator.isPending(in: root))
        }
    }
    func hold(_ name: String) throws -> Int32 {
        let descriptor = open(root.appending(path: name).path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ResetSerializationTestError.unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor); throw ResetSerializationTestError.unavailable
        }
        return descriptor
    }
    func bytes() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                result[url.lastPathComponent] = try Data(contentsOf: url)
            }
        }
        return result
    }
    func remove() { try? repository.shutdown(); try? FileManager.default.removeItem(at: ownership.root) }
}
