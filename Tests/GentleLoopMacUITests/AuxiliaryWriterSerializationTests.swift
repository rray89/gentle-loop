import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 auxiliary writer serialization", .serialized)
struct AuxiliaryWriterSerializationTests {
    @Test("Every auxiliary file mutation waits for the existing authority inode",
          arguments: AuxiliaryMutation.allCases)
    fileprivate func realFileLeaseContention(_ mutation: AuxiliaryMutation) throws {
        let f = try AuxiliaryFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        let lease = try f.holdLease(); defer { flock(lease, LOCK_UN); close(lease) }
        let before = try f.tree()
        let worker = RetentionTestWorker { try mutation.apply(to: f) }
        defer {
            safeToClean = worker.join(releasing: { flock(lease, LOCK_UN) }, timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        try worker.start()
        try #require(worker.started.wait(timeout: .now() + 5) == .success)
        let whileHeld = worker.wait(timeout: .now() + 0.15)
        #expect(whileHeld == .timedOut)
        #expect(try f.tree() == before)
        #expect(flock(lease, LOCK_UN) == 0)
        if whileHeld == .timedOut { try #require(worker.wait(timeout: .now() + 5) == .success) }
        #expect(worker.error == nil)
        try mutation.verify(in: f)
        #expect(try Data(contentsOf: f.url("unknown-synthetic-evidence")) == f.unknownBytes)
    }

    @Test("Caller-held authority is rejected for the same and foreign roots before any mutation")
    func callerHeldAuthority() throws {
        let first = try AuxiliaryFixture(), second = try AuxiliaryFixture()
        defer { first.remove(); second.remove() }
        let beforeFirst = try first.tree(), beforeSecond = try second.tree()
        try M3AuthorityLock.withLock(at: first.root) {
            for target in [first, second] {
                for mutation in AuxiliaryMutation.allCases {
                    #expect(throws: M3AuxiliaryFileMutationError.callerHeldAuthority) { try mutation.apply(to: target) }
                }
            }
            let absent = second.url("absent-root/entitlement-v1.json")
            #expect(throws: M3AuxiliaryFileMutationError.callerHeldAuthority) {
                try FileEntitlementLedgerStore(url: absent).save(.empty)
            }
            #expect(!FileManager.default.fileExists(atPath: absent.deletingLastPathComponent().path))
        }
        #expect(try first.tree() == beforeFirst)
        #expect(try second.tree() == beforeSecond)
        try first.entitlement.save(first.ledger)
        try second.diagnostics.save(second.entries)
    }

    @Test("Auxiliary mutations keep legacy to M3 lock order without reacquiring the caller's legacy lease")
    func legacyCallerOrder() throws {
        let f = try AuxiliaryFixture(); defer { f.remove() }
        try FileSelectedDayPlanStore.withAuthorityLock(at: f.root.appending(path: "selected-day-plans-v1")) {
            try f.entitlement.save(f.ledger)
            try f.diagnostics.save(f.entries)
        }
        #expect(try f.entitlement.load() == f.ledger)
        #expect(try f.diagnostics.load() == f.entries)
        try f.requireReleasedLease()
        #expect(try Data(contentsOf: f.url("unknown-synthetic-evidence")) == f.unknownBytes)
    }

    @Test("The shared auxiliary mutation lease refuses reader admission and releases after a thrown body")
    func readerRefusalAndRelease() throws {
        let f = try AuxiliaryFixture(), other = try AuxiliaryFixture()
        var safeToClean = true
        defer { if safeToClean { f.remove(); other.remove() } }
        let repository = try f.openRepository(), otherRepository = try other.openRepository()
        defer { if safeToClean { try? repository.shutdown(); try? otherRepository.shutdown() } }
        let reader = try M3RetentionInventoryReader(repository: repository)
        let otherReader = try M3RetentionInventoryReader(repository: otherRepository)
        let before = try f.tree(), otherBefore = try other.tree()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = RetentionTestWorker {
            try M3AuxiliaryFileMutation.withLock(for: f.url("diagnostics-v1.json")) {
                entered.signal()
                guard release.wait(timeout: .now() + 5) == .success else { throw AuxiliaryTestError.timeout }
                throw AuxiliaryTestError.injectedFailure
            }
        }
        defer {
            safeToClean = worker.join(releasing: { release.signal() }, timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining synthetic roots \(f.root.path), \(other.root.path)")
        }
        try worker.start()
        try #require(entered.wait(timeout: .now() + 5) == .success)
        #expect(throws: M3RetentionReaderError.leaseBusy(".gentle-loop-v1.lock")) { try reader.sample() }
        let independent = try otherReader.sample()
        #expect(independent.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(try other.tree() == otherBefore)
        #expect(try f.tree() == before)
        release.signal()
        try #require(worker.wait(timeout: .now() + 5) == .success)
        #expect(worker.error as? AuxiliaryTestError == .injectedFailure)
        let sample = try reader.sample()
        try reader.revalidate(sample)
        #expect(sample.inventory.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
        #expect(sample.inventory.entries.contains { $0.issues.contains(.unknownPath) })
        #expect(try f.tree() == before)
        try f.diagnostics.save(f.entries)
        #expect(throws: M3RetentionInventoryError.staleSample) { try reader.revalidate(sample) }
    }

    @Test("Entitlement future schema and malformed primary preserve the prior codec and recovery behavior")
    func entitlementCompatibility() throws {
        let f = try AuxiliaryFixture(); defer { f.remove() }
        let primary = f.url("entitlement-v1.json"), backup = f.url("entitlement-v1.backup.json")
        let future = Data(#"{"schemaVersion":999,"partitions":[],"unknownEvidence":{"keep":true}}"#.utf8)
        try future.write(to: primary)
        let before = try f.tree()
        #expect(throws: EntitlementLedgerStoreError.unsupportedSchemaVersion(999)) { try f.entitlement.load() }
        #expect(throws: EntitlementLedgerStoreError.unsupportedSchemaVersion(999)) { try f.entitlement.save(f.ledger) }
        #expect(try f.tree() == before)
        try f.requireReleasedLease()
        // Explicit reset already replaces both files, even with a future primary.
        try f.entitlement.replaceForReset(.empty)
        #expect(try f.entitlement.load() == .empty)
        #expect(try Data(contentsOf: primary) == Data(contentsOf: backup))
        let supportedWithUnknown = Data(#"{"schemaVersion":1,"partitions":[],"unknownEvidence":{"keep":true}}"#.utf8)
        try supportedWithUnknown.write(to: primary)
        try f.entitlement.save(f.ledger)
        #expect(try Data(contentsOf: backup) == supportedWithUnknown)
        #expect(try f.entitlement.load() == f.ledger)
        try Data("malformed primary".utf8).write(to: primary)
        #expect(try f.entitlement.load() == .empty)
        try f.entitlement.save(f.ledger)
        #expect(try Data(contentsOf: backup) == supportedWithUnknown)
        #expect(try f.entitlement.load() == f.ledger)
        #expect(try Data(contentsOf: f.url("unknown-synthetic-evidence")) == f.unknownBytes)
    }

    @Test("Entitlement backup failure and partial reset preserve ordering and release for retry")
    func entitlementPartialFailure() throws {
        let f = try AuxiliaryFixture(); defer { f.remove() }
        let primary = f.url("entitlement-v1.json"), backup = f.url("entitlement-v1.backup.json")
        try FileManager.default.removeItem(at: backup)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let backupSentinel = backup.appending(path: "unknown-synthetic")
        try f.unknownBytes.write(to: backupSentinel)
        // Existing save treats a failed backup write as best effort and still
        // commits the new primary. That policy is deliberately unchanged.
        try f.entitlement.save(f.ledger)
        #expect(try f.entitlement.load() == f.ledger)
        #expect(try Data(contentsOf: backupSentinel) == f.unknownBytes)
        try f.requireReleasedLease()
        try FileManager.default.removeItem(at: backup)
        try f.entitlement.save(.empty)
        #expect(try JSONDecoder().decode(EntitlementLedger.self, from: Data(contentsOf: backup)) == f.ledger)

        try FileManager.default.removeItem(at: primary)
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: false)
        let primarySentinel = primary.appending(path: "unknown-synthetic")
        try f.unknownBytes.write(to: primarySentinel)
        let backupBefore = try Data(contentsOf: backup)
        #expect(throws: (any Error).self) { try f.entitlement.save(.empty) }
        #expect(try Data(contentsOf: backup) == backupBefore)
        try f.requireReleasedLease()
        #expect(throws: (any Error).self) { try f.entitlement.replaceForReset(.empty) }
        #expect(try JSONDecoder().decode(EntitlementLedger.self, from: Data(contentsOf: backup)) == .empty)
        #expect(try Data(contentsOf: primarySentinel) == f.unknownBytes)
        try f.requireReleasedLease()
        try FileManager.default.removeItem(at: primary)
        try f.entitlement.replaceForReset(f.ledger)
        #expect(try f.entitlement.load() == f.ledger)
        #expect(try Data(contentsOf: primary) == Data(contentsOf: backup))
        #expect(try Data(contentsOf: f.url("unknown-synthetic-evidence")) == f.unknownBytes)
    }

    @Test("Diagnostics write and delete errors preserve bytes and release the lease for retry",
          arguments: [AuxiliaryMutation.diagnosticsSave, .diagnosticsDelete])
    fileprivate func diagnosticsFailureRetry(_ mutation: AuxiliaryMutation) throws {
        let f = try AuxiliaryFixture(); defer { f.remove() }
        let before = try Data(contentsOf: f.url("diagnostics-v1.json"))
        #expect(chmod(f.root.path, S_IRUSR | S_IXUSR) == 0)
        defer { chmod(f.root.path, S_IRWXU) }
        #expect(throws: (any Error).self) { try mutation.apply(to: f) }
        #expect(try Data(contentsOf: f.url("diagnostics-v1.json")) == before)
        try f.requireReleasedLease()
        #expect(chmod(f.root.path, S_IRWXU) == 0)
        try mutation.apply(to: f)
        try mutation.verify(in: f)
        #expect(try Data(contentsOf: f.url("unknown-synthetic-evidence")) == f.unknownBytes)
    }

    @Test("Fresh and absent stores retain their no-op behavior without requiring an M3 database")
    func freshRootCompatibility() throws {
        let ownership = try RetentionTestDirectory.create()
        defer { try? FileManager.default.removeItem(at: ownership.root) }
        let root = ownership.root.appending(path: "fresh")
        let ledger = FileEntitlementLedgerStore(url: root.appending(path: "entitlement-v1.json"))
        let diagnostics = FileLocalDiagnosticsStorage(url: root.appending(path: "diagnostics-v1.json"))
        #expect(try ledger.load() == nil)
        #expect(try diagnostics.load() == [])
        try diagnostics.removeAll()
        #expect(!FileManager.default.fileExists(atPath: root.path))
        let unsupported = try JSONDecoder().decode(EntitlementLedger.self,
            from: Data(#"{"schemaVersion":999,"partitions":[]}"#.utf8))
        #expect(throws: EntitlementLedgerStoreError.unsupportedSchemaVersion(999)) { try ledger.save(unsupported) }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try ledger.save(.empty)
        try diagnostics.save([])
        #expect(try ledger.load() == .empty)
        #expect(try diagnostics.load() == [])
        #expect(FileManager.default.fileExists(atPath: root.appending(path: ".gentle-loop-v1.lock").path))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "gentle-loop-v1.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "gentle-loop-v1-authority.json").path))
        let resetRoot = ownership.root.appending(path: "fresh-reset")
        try FileEntitlementLedgerStore(url: resetRoot.appending(path: "entitlement-v1.json")).replaceForReset(.empty)
        #expect(try Data(contentsOf: resetRoot.appending(path: "entitlement-v1.json"))
            == Data(contentsOf: resetRoot.appending(path: "entitlement-v1.backup.json")))
    }

    @Test("Nil-root reset and volatile diagnostics remain filesystem-free")
    @MainActor
    func nilRootCompatibility() async throws {
        let configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let onboarding = OnboardingProgress.fresh(configuration: configuration, launchAtLoginEnabled: false)
        #expect(try ResetRecoveryCoordinator.begin(in: nil, configuration: configuration, onboardingProgress: onboarding) == false)
        try ResetRecoveryCoordinator.complete(in: nil)
        let diagnostics = LocalDiagnostics.volatile(now: { Date(timeIntervalSince1970: 1_000) })
        await diagnostics.record(.init(category: .lifecycle, reason: .launchRecovery))
        #expect(await diagnostics.supportExportPreview().contains("launchRecovery"))
        try await diagnostics.removeAll()
        #expect(await diagnostics.supportExportPreview().contains("launchRecovery") == false)
    }
}

private enum AuxiliaryTestError: Error, Equatable { case timeout, injectedFailure }

private enum AuxiliaryMutation: String, CaseIterable, Sendable {
    case entitlementSave, entitlementReset, diagnosticsSave, diagnosticsDelete
    func apply(to fixture: AuxiliaryFixture) throws {
        switch self {
        case .entitlementSave: try fixture.entitlement.save(fixture.ledger)
        case .entitlementReset: try fixture.entitlement.replaceForReset(fixture.ledger)
        case .diagnosticsSave: try fixture.diagnostics.save(fixture.entries)
        case .diagnosticsDelete: try fixture.diagnostics.removeAll()
        }
    }
    func verify(in fixture: AuxiliaryFixture) throws {
        switch self {
        case .entitlementSave, .entitlementReset: #expect(try fixture.entitlement.load() == fixture.ledger)
        case .diagnosticsSave: #expect(try fixture.diagnostics.load() == fixture.entries)
        case .diagnosticsDelete: #expect(!FileManager.default.fileExists(atPath: fixture.url("diagnostics-v1.json").path))
        }
    }
}

private struct AuxiliaryFixture: Sendable {
    let ownership: RetentionTestDirectory
    let root: URL
    let unknownBytes = Data("synthetic unknown bytes: preserve exactly".utf8)
    var entitlement: FileEntitlementLedgerStore { .init(url: url("entitlement-v1.json")) }
    var diagnostics: FileLocalDiagnosticsStorage { .init(url: url("diagnostics-v1.json")) }
    var ledger: EntitlementLedger {
        .init(partitions: [], greatestTrustedWallTime: Date(timeIntervalSince1970: 1_000))
    }
    var entries: [LocalDiagnosticEntry] {
        [.init(dayBucket: "2026-09-19", category: .lifecycle, reason: .persistenceUnavailable)]
    }
    init() throws {
        ownership = try .create()
        guard let physical = realpath(ownership.root.path, nil) else { throw CocoaError(.fileReadUnknown) }
        root = URL(fileURLWithPath: String(cString: physical), isDirectory: true).appending(path: "data")
        free(physical)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: url(".gentle-loop-v1.lock"))
        try entitlement.save(.empty)
        try entitlement.save(.empty)
        try diagnostics.save([.init(dayBucket: "2026-09-19", category: .lifecycle, reason: .launchRecovery)])
        try unknownBytes.write(to: url("unknown-synthetic-evidence"))
    }
    func url(_ name: String) -> URL { root.appending(path: name) }
    func remove() { try? FileManager.default.removeItem(at: ownership.root) }
    func holdLease() throws -> Int32 {
        let fd = open(url(".gentle-loop-v1.lock").path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw CocoaError(.fileReadUnknown) }
        return fd
    }
    func requireReleasedLease() throws {
        let fd = try holdLease(); flock(fd, LOCK_UN); close(fd)
    }
    func openRepository() throws -> CoreDataM3DataRepository {
        try FileGentleLoopConfigurationStore(url: url("configuration-v1.json")).save(.fresh(makeID: UUID.init))
        return try CoreDataM3DataRepository.open(storeURL: url("gentle-loop-v1.sqlite"))
    }
    struct State: Equatable {
        let device: Int32; let inode: UInt64; let mode: UInt16; let links: UInt16; let size: Int64
        let modified: [Int]; let changed: [Int]; let bytes: Data?
    }
    func tree() throws -> [String: State] {
        var result: [String: State] = [:]
        func walk(_ file: URL, _ path: String) throws {
            var info = stat()
            guard lstat(file.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            result[path] = .init(device: info.st_dev, inode: info.st_ino, mode: info.st_mode,
                links: UInt16(info.st_nlink), size: info.st_size,
                modified: [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec],
                changed: [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec],
                bytes: info.st_mode & S_IFMT == S_IFREG ? try Data(contentsOf: file) : nil)
            if info.st_mode & S_IFMT == S_IFDIR {
                for name in try FileManager.default.contentsOfDirectory(atPath: file.path) {
                    try walk(file.appending(path: name), path + "/" + name)
                }
            }
        }
        try walk(root, ""); return result
    }
}
