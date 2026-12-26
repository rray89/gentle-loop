import CoreData
import Darwin
import Foundation
import SQLite3

import GentleLoopCore

enum M3ActualDeletionRule: Equatable, Sendable {
    case historyClear(cutoff: Date)
    case retention(policy: HistoryRetentionPolicy, through: Date)
    /// Also removes the open interval of an execution that recovery dropped
    /// because it was never seen running after its start.
    indirect case unobserved(executionID: UUID, otherwise: M3ActualDeletionRule)

    func authorizesRemoval(of interval: M3ActualInterval) -> Bool {
        switch self {
        case let .historyClear(cutoff):
            guard cutoff.timeIntervalSinceReferenceDate.isFinite else {
                return false
            }
            if let endedAt = interval.endedAt {
                return endedAt <= cutoff
            }
            return interval.startedAt <= cutoff
        case let .retention(policy, through):
            guard let endedAt = interval.endedAt else {
                return false
            }
            return HistoryRetentionPruner.isExpired(
                endedAt,
                through: through,
                policy: policy,
                timeZoneIdentifier:
                    interval.workdaySnapshot?.timeZoneIdentifier
            )
        case let .unobserved(executionID, otherwise):
            return (interval.endedAt == nil && interval.executionID == executionID)
                || otherwise.authorizesRemoval(of: interval)
        }
    }
}

enum M3AuthorityLock {
    private static let processLock = NSRecursiveLock()
    private static let depthKey = "com.gentleloop.m3-authority-lock-depth"

    static var isHeldByCurrentThread: Bool {
        (Thread.current.threadDictionary[depthKey] as? Int ?? 0) > 0
    }

    static func withLock<T>(at dataRootURL: URL, _ body: () throws -> T) throws -> T {
        try StorageRootAdmission.requireCall(at: dataRootURL)
        return try StorageRootAdmission.withLowerLock(at: dataRootURL) {
        processLock.lock()
        defer { processLock.unlock() }
        let dictionary = Thread.current.threadDictionary
        let depth = dictionary[depthKey] as? Int ?? 0
        if depth > 0 {
            dictionary[depthKey] = depth + 1
            defer { dictionary[depthKey] = depth }
            return try body()
        }
        try FileManager.default.createDirectory(
            at: dataRootURL,
            withIntermediateDirectories: true
        )
        let url = dataRootURL.appending(path: ".gentle-loop-v1.lock")
        let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw M3DataRepositoryError.storeUnavailable }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw M3DataRepositoryError.storeUnavailable
        }
        defer { flock(descriptor, LOCK_UN) }
        dictionary[depthKey] = 1
        defer { dictionary.removeObject(forKey: depthKey) }
        return try body()
        }
    }
}

/// Only this file can mint entry into a checked repository context. No caller
/// callback or descriptor is exported by the read-only inventory operation.
struct M3RetentionInventoryContext {
    fileprivate let repository: CoreDataM3DataRepository
    func belongs(to repository: CoreDataM3DataRepository) -> Bool { self.repository === repository }
}

/// Same-instance, same-context admission for an established ownership scope.
/// Thread-global M3 recursion alone must never admit another repository/root.
final class M3HistoryMaintenanceLease {
    private let repository: CoreDataM3DataRepository
    private let thread = Thread.current
    private var active = true
    fileprivate init(_ repository: CoreDataM3DataRepository) { self.repository = repository }
    fileprivate func invalidate() { active = false }
    func admits(_ repository: CoreDataM3DataRepository) -> Bool {
        active && self.repository === repository && Thread.current === thread && M3AuthorityLock.isHeldByCurrentThread
    }
}

/// A producing registration precedes every byte of this reserved SDK sibling.
/// Only the real producer below can mint these receipts.
struct M3ManagedCopyStart: Equatable, Sendable {
    let stamp: StorageRootStamp
    let copyID: UUID
    let relativePath: String
    fileprivate init(stamp: StorageRootStamp, copyID: UUID) {
        self.stamp = stamp; self.copyID = copyID
        relativePath = "gentle-loop-v1.sqlite.pre-v2-\(copyID.uuidString).sqlite"
    }
}

struct M3ManagedCopyCloseReceipt: Equatable, Sendable {
    struct Member: Equatable, Sendable {
        let relativePath: String
        let device: UInt64
        let inode: UInt64
        let byteCount: Int
        let digest: String
    }
    let producer: M3ManagedCopyStart
    let members: [Member]
    fileprivate init(producer: M3ManagedCopyStart, members: [Member]) {
        self.producer = producer; self.members = members
    }
}

/// A read sample can only be minted by the concrete repository attachment.
/// Unmanaged test stores carry no production root admission.
struct M3NativeRecoverySample: Sendable {
    enum Scope: Equatable, Sendable {
        case managed(StorageRootStamp)
        case unmanaged
    }

    let snapshot: M3DataSnapshot
    let storeURL: URL
    let attachment: ObjectIdentifier
    let scope: Scope

    fileprivate init(snapshot: M3DataSnapshot, repository: CoreDataM3DataRepository) {
        self.snapshot = snapshot
        storeURL = repository.storeURL
        attachment = ObjectIdentifier(repository)
        scope = repository.rootAdmission.map { .managed($0.stamp) } ?? .unmanaged
    }
}

public final class CoreDataM3DataRepository:
    M3DataRepository,
    @unchecked Sendable
{
    public static let schemaVersion = 2
    private static let executionKey = "com.gentleloop.repository-execution"

    public let storeURL: URL

    private let coordinator: NSPersistentStoreCoordinator
    private let context: NSManagedObjectContext
    private let dataRootURL: URL
    private let lifecycleLock = NSLock()
    private var shutdownState = false
#if DEBUG
    private let lifecycleFaultLock = NSLock()
    private var failNextLifecycleBoundary = false
    private var failNextDayBoundary = false
    private var loseNextDayBoundaryAcknowledgement = false
    private var failNextAskFirstTransition = false
    private var failNextProtectedRestTransition = false
    private var failNextRestExtension = false
    private var failNextA17Recovery = false
#endif
    private var isShutDown: Bool {
        get { lifecycleLock.withLock { shutdownState } }
        set { lifecycleLock.withLock { shutdownState = newValue } }
    }
    private let modelSchemaVersion: Int
    private var openingUnderAuthorityLock = true
    let rootAdmission: StorageRootAdmission?
    /// Existing V1/V2 roots keep their original live-history controls. A
    /// managed V3 root never falls back, even if its history catalog is absent
    /// or cannot be verified; that is not evidence of legacy ownership.
    var permitsLegacyHistoryManagement: Bool { rootAdmission == nil }
    private var attachmentPin: StorageAttachmentPin?
    private var openingPermit: StorageCallPermit?
    private var managedStoreIdentity: ManagedStoreIdentity?

    private init(
        storeURL: URL,
        coordinator: NSPersistentStoreCoordinator,
        context: NSManagedObjectContext,
        modelSchemaVersion: Int,
        rootAdmission: StorageRootAdmission? = nil,
        attachmentPin: StorageAttachmentPin? = nil,
        openingPermit: StorageCallPermit? = nil
    ) {
        self.storeURL = storeURL
        self.dataRootURL = storeURL.deletingLastPathComponent()
        self.coordinator = coordinator
        self.context = context
        self.modelSchemaVersion = modelSchemaVersion
        self.rootAdmission = rootAdmission
        self.attachmentPin = attachmentPin
        self.openingPermit = openingPermit
    }

    public static func open(storeURL: URL, admission: StorageRootAdmission? = nil) throws -> CoreDataM3DataRepository {
        let repository = try StorageRootAdmission.withCall(
            at: storeURL.deletingLastPathComponent(), admission: admission,
            borrowing: try admission?.borrowedPermit()
        ) { permit in
            guard let admission, let permit else {
                return try openImplementation(storeURL: storeURL, fault: .none)
            }
            return try openManaged(storeURL: storeURL, admission: admission, permit: permit)
        }
        return repository
    }

    /// Reads one calendar successor read-only, under its caller's frozen gate.
    static func recordedCalendarSnapshot(admission: StorageRootAdmission) throws -> M3DataSnapshot {
        let root = admission.rootURL
        let repository = try StorageRootAdmission.withCall(at: root, admission: admission,
                                                          borrowing: try admission.borrowedPermit()) { permit in
            guard let permit else { throw StorageRootAdmissionError.invalidPermit }
            return try openManaged(storeURL: root.appending(path: M3DataBootstrap.storeFilename),
                                   admission: admission, permit: permit, readOnly: true)
        }
        defer { try? repository.shutdown() }
        return try repository.loadSnapshot()
    }

    private static func openManaged(storeURL: URL, admission: StorageRootAdmission,
                                    permit: StorageCallPermit, readOnly: Bool = false) throws -> CoreDataM3DataRepository {
        guard storeURL.lastPathComponent == M3DataBootstrap.storeFilename else { throw StorageRootAdmissionError.invalidPair }
        if readOnly {
            var lock = stat()
            guard lstat(admission.rootURL.appending(path: ".gentle-loop-v1.lock").path, &lock) == 0,
                  lock.st_mode & S_IFMT == S_IFREG, lock.st_nlink == 1 else { throw StorageRootAdmissionError.invalidPair }
        }
        return try M3AuthorityLock.withLock(at: admission.rootURL) {
            var info = stat()
            let exists = lstat(storeURL.path, &info) == 0
            guard exists || (!readOnly && errno == ENOENT) else { throw StorageRootAdmissionError.invalidPair }
            let identity = try exists ? ManagedStoreIdentity(url: storeURL, root: admission.rootURL) : nil
            if !exists { try admission.requireInitialCreation(using: permit) }
            // Includes the SDK metadata probe, not only addPersistentStore.
            let inspectionPin = try admission.attach(using: permit)
            defer { inspectionPin.detached() }
            if exists {
                try recoverInterruptedWrite(at: storeURL)
                try requireSingleFileStore(at: storeURL)
                let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                    ofType: NSSQLiteStoreType, at: storeURL, options: [NSReadOnlyPersistentStoreOption: true])
                guard metadata[NSStoreModelVersionIdentifiersKey] as? [String] == ["M3DataV3"],
                      makeModelV3().isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else {
                    throw StorageRootAdmissionError.invalidPair
                }
            }
            let repository = try attach(storeURL: storeURL, model: makeModelV3(), version: 3,
                                        allowCreation: !exists, readOnly: readOnly, admission: admission, permit: permit, managedIdentity: identity)
            repository.openingUnderAuthorityLock = false
            repository.openingPermit = nil
            return repository
        }
    }

    /// No content operation or UI caller: validate the registered root boundary
    /// and retire every old-generation repository handle. Physical mode first
    /// requires explicit detach of this repository and every registered peer.
    func validateManagedRootProtocol(detaching: Bool) throws -> CoreDataM3DataRepository {
        guard !M3NativeWire.contains(try loadSnapshot()) else { throw M3NativeSessionError.unsupportedMutation }
        guard let admission = rootAdmission else { throw StorageRootAdmissionError.unsupportedLegacyMaintenance }
        let operation = try admission.beginProtocolValidation()
        if detaching { try shutdown() }
        return try Self.finishManagedRootProtocol(storeURL: storeURL, admission: admission,
                                                 operation: operation, attached: detaching ? nil : self)
    }

    static func resumeManagedRootProtocol(storeURL: URL, admission: StorageRootAdmission) throws -> CoreDataM3DataRepository {
        guard let operation = admission.pendingOperationID else { throw StorageRootAdmissionError.invalidPermit }
        return try finishManagedRootProtocol(storeURL: storeURL, admission: admission, operation: operation, attached: nil)
    }

    private static func finishManagedRootProtocol(storeURL: URL, admission: StorageRootAdmission,
                                                  operation: UUID, attached: CoreDataM3DataRepository?) throws -> CoreDataM3DataRepository {
        try admission.withProtocolValidation(operationID: operation, drainingAttachments: attached == nil) { permit in
            let repository = try attached ?? openManaged(storeURL: storeURL, admission: admission, permit: permit)
            do {
                try repository.validate()
                guard !M3NativeWire.contains(try repository.loadSnapshot()) else { throw M3NativeSessionError.unsupportedMutation }
                return try repository.withRootContext {
                    guard !repository.isShutDown, !repository.context.hasChanges,
                          let metadata = try repository.fetchOne(named: Entity.metadata, predicate: nil),
                          let rootID = metadata.value(forKey: "managedRootID") as? UUID,
                          let epoch = metadata.value(forKey: "managedRootEpoch") as? Int,
                          let pin = repository.attachmentPin else { throw StorageRootAdmissionError.invalidPair }
                    let successor = try admission.completeProtocolValidation(using: permit, rootID: rootID,
                                                                              epoch: epoch, canonicalPin: pin)
                    // Transfer, rather than mutate the old handle's generation.
                    // Existing adapters/cached Data keep the now-retired handle.
                    let next = CoreDataM3DataRepository(storeURL: storeURL, coordinator: repository.coordinator,
                        context: repository.context, modelSchemaVersion: 3, rootAdmission: successor, attachmentPin: pin)
                    next.managedStoreIdentity = repository.managedStoreIdentity
                    next.openingUnderAuthorityLock = false
                    repository.attachmentPin = nil
                    repository.isShutDown = true
                    return next
                }
            } catch {
                if attached == nil { try? repository.shutdown() }
                throw error
            }
        }
    }

    enum MigrationFault: Sendable {
        case none, invalidCandidate, beforePromotion, afterPromotion
    }

    func withOwnedHistoryMaintenance<T: Sendable>(ownership: any M3HistoryOwnership,
        _ body: @escaping @Sendable (M3DataSnapshot, M3HistoryMaintenanceLease) throws -> T) throws -> T {
        guard !M3NativeWire.contains(try loadSnapshot()) else { throw M3NativeSessionError.unsupportedMutation }
        guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
        try ownership.validate()
        guard storeURL.deletingLastPathComponent().path == ownership.root.path,
              storeURL.lastPathComponent == M3DataBootstrap.storeFilename else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        return try withRootContext {
            guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
            guard !self.isShutDown, !self.openingUnderAuthorityLock else { throw M3RetentionReaderError.repositoryUnavailable }
            guard !self.context.hasChanges else { throw M3RetentionReaderError.unsavedContextChanges }
            guard !M3NativeWire.contains(try self.snapshotOnContext()) else { throw M3NativeSessionError.unsupportedMutation }
            let fd = Darwin.open(ownership.root.appending(path: ".selected-day-plans-v1.lock").path,
                                 O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw M3RetentionReaderError.leaseUnavailable("legacy") }
            defer { Darwin.close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw M3RetentionReaderError.leaseBusy("legacy") }
            defer { flock(fd, LOCK_UN) }
            return try M3AuthorityLock.withLock(at: ownership.root) {
                try ownership.validate()
                self.context.reset()
                let lease = M3HistoryMaintenanceLease(self)
                defer { lease.invalidate() }
                return try body(self.snapshotOnContext(), lease)
            }
        }
    }

    /// Narrow owned producer, not arbitrary managed open. The registry callback
    /// must persist producing before SDK creation. A failed callback or detach
    /// never yields a retirement receipt; any partial file remains evidence.
    static func produceManagedRetiredCopy(ownership: any M3HistoryOwnership,
        admission: StorageRootAdmission, copyID: UUID, snapshot: M3DataSnapshot,
        registerProducing: (M3ManagedCopyStart) throws -> Void) throws -> M3ManagedCopyCloseReceipt {
        guard !M3NativeWire.contains(snapshot) else { throw M3NativeSessionError.unsupportedMutation }
        try ownership.validate()
        guard ownership.root.path == admission.rootURL.path, !StorageRootAdmission.hasCallerHeldLowerLock else {
            throw StorageRootAdmissionError.invalidPermit
        }
        return try StorageRootAdmission.withCall(at: ownership.root, admission: admission,
            borrowing: try admission.borrowedPermit()) { permit in
            guard let permit else { throw StorageRootAdmissionError.invalidPermit }
            try admission.requireReadyProducer(using: permit)
            let producer = M3ManagedCopyStart(stamp: admission.stamp, copyID: copyID)
            let url = ownership.root.appending(path: producer.relativePath)
            for suffix in ["", "-wal", "-shm", "-journal"] {
                var info = stat()
                guard lstat(url.path + suffix, &info) != 0, errno == ENOENT else { throw StorageRootAdmissionError.invalidPair }
            }
            try registerProducing(producer)
            let repository = try M3AuthorityLock.withLock(at: ownership.root) {
                try attach(storeURL: url, model: makeModelV3(), version: 3,
                           allowCreation: true, admission: admission, permit: permit)
            }
            repository.openingUnderAuthorityLock = false; repository.openingPermit = nil
            do {
                try repository.install(snapshot)
                try repository.validate()
                try repository.shutdown()
            } catch {
                // If SDK close itself fails, the pin intentionally remains; the
                // caller receives no closed/retired receipt in either case.
                try repository.shutdown()
                throw error
            }
            return try M3AuthorityLock.withLock(at: ownership.root) {
                try ownership.validate()
                let members = try closedManagedMembers(producer: producer, root: ownership.root)
                return M3ManagedCopyCloseReceipt(producer: producer, members: members)
            }
        }
    }

    private static func closedManagedMembers(producer: M3ManagedCopyStart, root: URL) throws -> [M3ManagedCopyCloseReceipt.Member] {
        var members: [M3ManagedCopyCloseReceipt.Member] = []
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else { throw StorageRootAdmissionError.invalidPair }
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = producer.relativePath + suffix, url = root.appending(path: path)
            var observed = stat()
            if lstat(url.path, &observed) != 0 {
                guard suffix != "", errno == ENOENT else { throw StorageRootAdmissionError.invalidPair }
                continue
            }
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw StorageRootAdmissionError.invalidPair }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_dev == rootInfo.st_dev, info.st_ino == observed.st_ino,
                  info.st_size >= 0, info.st_size <= 8 * 1024 * 1024 else { throw StorageRootAdmissionError.invalidPair }
            var bytes = Data(count: Int(info.st_size)), offset = 0
            while offset < bytes.count {
                let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, off_t(offset)) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw StorageRootAdmissionError.unavailable }
                offset += count
            }
            guard fsync(fd) == 0 else { throw StorageRootAdmissionError.unavailable }
            members.append(.init(relativePath: path, device: UInt64(bitPattern: Int64(info.st_dev)),
                                 inode: info.st_ino, byteCount: bytes.count, digest: M3HistoryFiles.digest(bytes)))
        }
        // DELETE mode is the only supported SDK producer. Any unexpected live
        // companion remains producing/blocked rather than inventing retirement.
        guard members.count == 1 else { throw StorageRootAdmissionError.invalidPair }
        return members
    }

    /// Called under the outer History gate, before entering context/L/M. The
    /// private SDK probe/open borrows attachment EX when the operation drained.
    static func reopenManagedHistory(ownership: any M3HistoryOwnership,
        admission: StorageRootAdmission, permit: StorageCallPermit) throws -> CoreDataM3DataRepository {
        try ownership.validate(); try admission.requireHistoryCall(using: permit)
        guard ownership.root.path == admission.rootURL.path, !StorageRootAdmission.hasCallerHeldLowerLock else {
            throw StorageRootAdmissionError.invalidPermit
        }
        return try openManaged(storeURL: ownership.root.appending(path: M3DataBootstrap.storeFilename),
                               admission: admission, permit: permit)
    }

    /// Completion remains a specific History value, not a Bool. The content
    /// owner has checked strict payload/membership; this boundary rereads this
    /// exact context's authority and actual metadata before advancing the root.
    func completeManagedHistory(ownership: any M3HistoryOwnership, permit: StorageCallPermit,
        completion: StorageHistoryCompletion) throws -> CoreDataM3DataRepository {
        try ownership.validate()
        guard let admission = rootAdmission, ownership.root.path == admission.rootURL.path else {
            throw StorageRootAdmissionError.invalidPermit
        }
        try admission.requireHistoryCall(using: permit)
        return try withRootContext {
            try M3AuthorityLock.withLock(at: self.dataRootURL) {
            guard !self.isShutDown, !self.context.hasChanges, let pin = self.attachmentPin else {
                throw StorageRootAdmissionError.invalidPair
            }
            self.context.reset()
            guard let metadata = try self.fetchOne(named: Entity.metadata, predicate: nil),
                  let rootID = metadata.value(forKey: "managedRootID") as? UUID,
                  let epoch = metadata.value(forKey: "managedRootEpoch") as? Int else { throw StorageRootAdmissionError.invalidPair }
            try self.validateMetadata()
            let snapshot = try self.snapshotOnContext()
            guard !M3NativeWire.contains(snapshot) else { throw M3NativeSessionError.unsupportedMutation }
            try Self.validateHistorySnapshot(snapshot)
            guard try M3HistoryFiles.digest(M3HistoryFiles.encode(snapshot)) == completion.authorityResultDigest else {
                throw StorageRootAdmissionError.invalidPair
            }
            let successor = try admission.completeHistoryClear(using: permit, completion: completion,
                rootID: rootID, epoch: epoch, canonicalPin: pin)
            let next = CoreDataM3DataRepository(storeURL: self.storeURL, coordinator: self.coordinator,
                context: self.context, modelSchemaVersion: 3, rootAdmission: successor, attachmentPin: pin)
            next.managedStoreIdentity = self.managedStoreIdentity; next.openingUnderAuthorityLock = false
            self.attachmentPin = nil; self.isShutDown = true
            return next
            }
        }
    }

    /// Explicit unchanged-source abort. It preserves all authority bytes and
    /// previous completed History evidence, but retires stale request handles.
    func abortManagedHistoryBeforeActions(ownership: any M3HistoryOwnership, permit: StorageCallPermit,
        request: StorageHistoryPreActionAbort) throws -> CoreDataM3DataRepository {
        try ownership.validate()
        guard let admission = rootAdmission, ownership.root.path == admission.rootURL.path else {
            throw StorageRootAdmissionError.invalidPermit
        }
        try admission.requireHistoryCall(using: permit)
        return try withRootContext {
            try M3AuthorityLock.withLock(at: self.dataRootURL) {
                guard !self.isShutDown, !self.context.hasChanges, let pin = self.attachmentPin else {
                    throw StorageRootAdmissionError.invalidPair
                }
                self.context.reset()
                guard let metadata = try self.fetchOne(named: Entity.metadata, predicate: nil),
                      let rootID = metadata.value(forKey: "managedRootID") as? UUID,
                      let epoch = metadata.value(forKey: "managedRootEpoch") as? Int else { throw StorageRootAdmissionError.invalidPair }
                try self.validateMetadata()
                let snapshot = try self.snapshotOnContext()
                guard !M3NativeWire.contains(snapshot) else { throw M3NativeSessionError.unsupportedMutation }
                try Self.validateHistorySnapshot(snapshot)
                guard try M3HistoryFiles.digest(M3HistoryFiles.encode(snapshot)) == request.binding.authoritySourceDigest else {
                    throw StorageRootAdmissionError.invalidPair
                }
                let successor = try admission.abortHistoryBeforeActions(using: permit, request: request,
                    rootID: rootID, epoch: epoch, canonicalPin: pin)
                let next = CoreDataM3DataRepository(storeURL: self.storeURL, coordinator: self.coordinator,
                    context: self.context, modelSchemaVersion: 3, rootAdmission: successor, attachmentPin: pin)
                next.managedStoreIdentity = self.managedStoreIdentity; next.openingUnderAuthorityLock = false
                self.attachmentPin = nil; self.isShutDown = true
                return next
            }
        }
    }

    #if DEBUG
    static func open(
        storeURL: URL, migrationFault: MigrationFault
    ) throws -> CoreDataM3DataRepository {
        try openImplementation(storeURL: storeURL, fault: migrationFault)
    }

    /// Generates real old-format SQLite fixtures without changing the V1 model.
    static func createV1Fixture(storeURL: URL) throws -> CoreDataM3DataRepository {
        guard !FileManager.default.fileExists(atPath: storeURL.path) else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return try withOpeningLock(storeURL: storeURL) {
            try attach(
                storeURL: storeURL, model: makeModelV1(), version: 1,
                allowCreation: true
            )
        }
    }

    static func modelV1ForTesting() -> NSManagedObjectModel { makeModelV1() }
    #endif

    private static func withOpeningLock(
        storeURL: URL,
        _ body: () throws -> CoreDataM3DataRepository
    ) throws -> CoreDataM3DataRepository {
        try M3AuthorityLock.withLock(at: storeURL.deletingLastPathComponent()) {
            let repository = try body()
            // No opening repository escapes before the outer authority lease
            // ends. During construction its context can hop queues without
            // reacquiring the thread-local lock held by this caller.
            do {
                try removeMigrationArtifacts(for: storeURL)
                repository.openingUnderAuthorityLock = false
                return repository
            } catch {
                try? repository.shutdownDuringOpening()
                throw error
            }
        }
    }

    private static func openImplementation(
        storeURL: URL, fault: MigrationFault
    ) throws -> CoreDataM3DataRepository {
        try withOpeningLock(storeURL: storeURL) {
            let exists = FileManager.default.fileExists(atPath: storeURL.path)
            if exists {
                guard try Data(contentsOf: storeURL, options: .mappedIfSafe).prefix(16)
                        == Data("SQLite format 3\0".utf8) else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                try requireSingleFileStore(at: storeURL)
                let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                    ofType: NSSQLiteStoreType, at: storeURL,
                    options: [NSReadOnlyPersistentStoreOption: true]
                )
                let identifiers = metadata[NSStoreModelVersionIdentifiersKey] as? [String]
                if identifiers == ["M3DataV1"],
                   makeModelV1().isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) {
                    return try migrateV1(storeURL: storeURL, fault: fault)
                }
                guard identifiers == ["M3DataV2"],
                      makeModelV2().isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else {
                    throw M3DataRepositoryError.storeUnavailable
                }
            }
            return try attach(
                storeURL: storeURL, model: makeModelV2(), version: schemaVersion,
                allowCreation: !exists
            )
        }
    }

    private static func attach(
        storeURL: URL, model: NSManagedObjectModel, version: Int,
        allowCreation: Bool = false,
        readOnly: Bool = false,
        admission: StorageRootAdmission? = nil,
        permit: StorageCallPermit? = nil,
        managedIdentity: ManagedStoreIdentity? = nil
    ) throws -> CoreDataM3DataRepository {
        let pin: StorageAttachmentPin?
        if let admission, let permit { pin = try admission.attach(using: permit) }
        else { pin = nil }

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        do {
            _ = try coordinator.addPersistentStore(
                ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL,
                options: readOnly
                    ? [NSReadOnlyPersistentStoreOption: true]
                    : [NSSQLitePragmasOption: ["journal_mode": "DELETE"]]
            )
        } catch {
            pin?.detached()
            throw M3DataRepositoryError.storeUnavailable
        }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergePolicy(merge: .mergeByPropertyObjectTrumpMergePolicyType)
        context.undoManager = nil
        let repository = CoreDataM3DataRepository(
            storeURL: storeURL, coordinator: coordinator, context: context,
            modelSchemaVersion: version, rootAdmission: admission,
            attachmentPin: pin, openingPermit: permit
        )
        do {
            if let admission {
                repository.managedStoreIdentity = try managedIdentity ?? ManagedStoreIdentity(url: storeURL, root: admission.rootURL)
                try repository.managedStoreIdentity?.validate()
            }
            try repository.ensureMetadata(allowCreation: allowCreation)
            try repository.validate()
            return repository
        } catch {
            try? repository.shutdownDuringOpening()
            throw error
        }
    }

    /// For a caller that inspects the root's files before it opens the store:
    /// its checks know only a store without a journal.
    static func recoverInterruptedWrite(admission: StorageRootAdmission, permit: StorageCallPermit) throws {
        let store = admission.rootURL.appending(path: M3DataBootstrap.storeFilename)
        var info = stat()
        guard lstat(store.path + "-journal", &info) == 0 else { return }
        try M3AuthorityLock.withLock(at: admission.rootURL) {
            let pin = try admission.attach(using: permit)
            defer { pin.detached() }
            // Refuses a store that is not this root's own single file.
            _ = try ManagedStoreIdentity(url: store, root: admission.rootURL)
            try recoverInterruptedWrite(at: store)
        }
    }

    /// A process killed or a Mac switched off during a write leaves the store's
    /// rollback journal behind. SQLite puts back the last committed state when
    /// it next locks the database; a journal it never finished writing has no
    /// header, was never applied, and is only removed. Called under the
    /// authority lock, before anything reads the store.
    private static func recoverInterruptedWrite(at url: URL) throws {
        let journal = url.path + "-journal"
        var info = stat()
        guard lstat(journal, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              ["-wal", "-shm"].allSatisfy({ !FileManager.default.fileExists(atPath: url.path + $0) }) else {
            throw M3DataRepositoryError.storeUnavailable
        }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(database, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
            throw M3DataRepositoryError.storeUnavailable
        }
        // SQLite removed any journal it applied. This lock excludes every
        // writer, so one that remains belongs to no transaction.
        if lstat(journal, &info) == 0, unlink(journal) != 0 { throw M3DataRepositoryError.storeUnavailable }
        guard sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            throw M3DataRepositoryError.storeUnavailable
        }
    }

    private static func requireSingleFileStore(at url: URL) throws {
        // All shipped V1 stores use DELETE journaling. Never promote one file
        // over a WAL or a recovery journal: that could discard committed data.
        for suffix in ["-wal", "-shm", "-journal"] {
            guard !FileManager.default.fileExists(atPath: url.path + suffix) else {
                throw M3DataRepositoryError.storeUnavailable
            }
        }
    }

    private static let migrationSuffixes = [".sqlite", ".sqlite-wal", ".sqlite-shm", ".sqlite-journal"]

    private static func removeMigrationArtifacts(
        for storeURL: URL, except: URL? = nil
    ) throws {
        let prefix = storeURL.lastPathComponent + ".pre-v2-"
        let files = try FileManager.default.contentsOfDirectory(
            at: storeURL.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isRegularFileKey]
        )
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix),
                  let suffix = migrationSuffixes.first(where: { name.hasSuffix($0) }),
                  UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) != nil else {
                continue
            }
            if let except, name == except.lastPathComponent
                || name.hasPrefix(except.lastPathComponent + "-") {
                continue
            }
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw M3DataRepositoryError.storeUnavailable
            }
            try FileManager.default.removeItem(at: file)
        }
    }

    private static func removeCandidate(at url: URL) throws {
        for suffix in ["-wal", "-shm", "-journal", ""] {
            let file = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func migrateV1(
        storeURL: URL, fault: MigrationFault
    ) throws -> CoreDataM3DataRepository {
        try requireSingleFileStore(at: storeURL)
        let source = try attach(
            storeURL: storeURL, model: makeModelV1(), version: 1,
            readOnly: true
        )
        let snapshot: M3DataSnapshot
        let metadata: M3StoreMetadata
        do {
            snapshot = try source.loadSnapshot()
            metadata = try source.loadStoreMetadata()
            try source.shutdownDuringOpening()
        } catch {
            try? source.shutdownDuringOpening()
            throw error
        }
        let candidateURL = storeURL.deletingLastPathComponent().appending(
            path: "\(storeURL.lastPathComponent).pre-v2-\(UUID().uuidString).sqlite"
        )
        var swapped = false
        defer {
            // Failed rehearsals contain history too; do not retain those
            // copies. A failed rollback deliberately preserves the V1 copy.
            if !swapped { try? removeCandidate(at: candidateURL) }
        }
        // A failed/crashed rehearsal is never an authority: only storeURL is
        // opened on retry. After the swap this sibling temporarily holds V1.
        // Drain Core Data's migration contexts before opening/swapping files.
        try autoreleasepool {
            let manager = NSMigrationManager(
                sourceModel: makeModelV1(), destinationModel: makeModelV2()
            )
            let mapping = try NSMappingModel.inferredMappingModel(
                forSourceModel: manager.sourceModel, destinationModel: manager.destinationModel
            )
            try manager.migrateStore(
                from: storeURL, sourceType: NSSQLiteStoreType,
                options: [NSReadOnlyPersistentStoreOption: true],
                with: mapping, toDestinationURL: candidateURL,
                destinationType: NSSQLiteStoreType,
                destinationOptions: [NSSQLitePragmasOption: ["journal_mode": "DELETE"]]
            )
        }
        #if DEBUG
        if fault == .invalidCandidate {
            try Data("invalid migration candidate".utf8).write(to: candidateURL, options: .atomic)
        }
        #endif
        let candidate = try attach(
            storeURL: candidateURL, model: makeModelV2(), version: 1
        )
        do {
            guard try candidate.loadSnapshot() == snapshot,
                  try candidate.loadStoreMetadata() == metadata else {
                throw M3DataRepositoryError.storeUnavailable
            }
            try candidate.performMutation {
                let object = try candidate.fetchOne(named: Entity.metadata, predicate: nil)
                object?.setValue(schemaVersion, forKey: "schemaVersion")
            }
            try candidate.shutdownDuringOpening()
        } catch {
            try? candidate.shutdownDuringOpening()
            throw error
        }
        // Reopen and validate the complete destination before touching source.
        let verified = try attach(
            storeURL: candidateURL, model: makeModelV2(), version: schemaVersion,
            readOnly: true
        )
        try verified.shutdownDuringOpening()
        try requireSingleFileStore(at: candidateURL)
        try requireSingleFileStore(at: storeURL)
        let permissions = try FileManager.default.attributesOfItem(atPath: storeURL.path)[.posixPermissions]
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: candidateURL.path)
        }
        #if DEBUG
        if fault == .beforePromotion { throw M3DataRepositoryError.storeUnavailable }
        #endif
        // macOS atomically exchanges the two closed, same-filesystem stores.
        // A crash leaves either validated V2 at the authority or untouched V1.
        guard renamex_np(candidateURL.path, storeURL.path, UInt32(RENAME_SWAP)) == 0 else {
            throw M3DataRepositoryError.storeUnavailable
        }
        swapped = true
        do {
            #if DEBUG
            if fault == .afterPromotion { throw M3DataRepositoryError.storeUnavailable }
            #endif
            let opened = try attach(
                storeURL: storeURL, model: makeModelV2(), version: schemaVersion
            )
            do {
                // Remove older interrupted rehearsals first; retain rollback
                // until the last fallible step. No recovery history escapes
                // startup to bypass Clear History or retention later.
                try removeMigrationArtifacts(for: storeURL, except: candidateURL)
                try FileManager.default.removeItem(at: candidateURL)
                return opened
            } catch {
                try? opened.shutdownDuringOpening()
                throw error
            }
        } catch {
            // The old database is still complete at candidateURL. Swap it back
            // on a post-promotion open failure; never rebuild/reset authority.
            guard renamex_np(candidateURL.path, storeURL.path, UInt32(RENAME_SWAP)) == 0 else {
                throw M3DataRepositoryError.storeUnavailable
            }
            swapped = false
            throw error
        }
    }

    public func loadSnapshot() throws -> M3DataSnapshot {
        try perform { try self.snapshotOnContext() }
    }

    /// Runtime only needs this singleton, not the history payloads. Legacy roots
    /// cannot activate production clear and keep their existing no-read path.
    func historyClearCutoff() throws -> Date? {
        guard rootAdmission != nil else { return nil }
        return try perform {
            let retention = try self.fetchRetentionState()
            try Self.validateRetention(retention)
            return retention?.historyClearedBefore
        }
    }

    /// Same-call snapshot and attachment identity under the existing context /
    /// admitted-root / authority ordering. No caller callback or write is added.
    func sampleNativeRecoveryAuthority() throws -> M3NativeRecoverySample {
        try perform {
            M3NativeRecoverySample(snapshot: try self.snapshotOnContext(), repository: self)
        }
    }

    /// Caller owns this context and its appropriate authority admission.
    /// Kept separate from `perform` so the read-only inventory path does not
    /// reacquire a flock that it already holds on another descriptor.
    private func snapshotOnContext() throws -> M3DataSnapshot {
        M3DataSnapshot(
            plannedOccurrences: try self.fetchPlanned(),
            actualIntervals: try self.fetchActual(),
            runtime: try self.fetchRuntime(),
            quarantine: try self.fetchQuarantine(),
            planDocuments: try self.fetchPlanDocuments(),
            reminderDocuments: try self.fetchReminderDocuments(),
            actionReceipts: try self.fetchActionReceipts(),
            lifecycleIntervals: try self.fetchLifecycleIntervals(),
            actionEvents: try self.fetchActionEvents(),
            deviceIdentities: try self.fetchDeviceIdentities(),
            retentionState: try self.fetchRetentionState(),
            planProposals: try self.fetchPlanProposals()
        )
    }

    func withHistoryAccess<T: Sendable>(
        _ body: @escaping @Sendable (M3DataSnapshot) throws -> T
    ) throws -> T {
        try perform { try body(self.loadSnapshot()) }
    }

    /// Inventory acquires legacy then authority itself using existing read-only
    /// descriptors. Enter the context queue without `perform`, which would take
    /// authority first. This also excludes this instance's shutdown during the
    /// sample. No context reset, snapshot fetch or save occurs here.
    func validateRetentionInventorySource() throws {
        guard !M3AuthorityLock.isHeldByCurrentThread else {
            throw M3RetentionReaderError.nestedAuthorityLease
        }
        try withRootContext {
            guard !self.isShutDown, !self.openingUnderAuthorityLock else {
                throw M3RetentionReaderError.repositoryUnavailable
            }
            guard !M3AuthorityLock.isHeldByCurrentThread else {
                throw M3RetentionReaderError.nestedAuthorityLease
            }
        }
    }

    func sampleRetentionInventory(_ reader: M3RetentionInventoryReader) throws -> M3RetentionLeasedInventory {
        guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
        return try withRootContext {
            guard !self.isShutDown, !self.openingUnderAuthorityLock else {
                throw M3RetentionReaderError.repositoryUnavailable
            }
            guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
            return try reader.capture(in: M3RetentionInventoryContext(repository: self))
        }
    }

    func sampleRetentionAuthority(_ reader: M3RetentionInventoryReader) throws -> M3RetentionAuthoritySample {
        guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
        return try withRootContext {
            guard !self.isShutDown, !self.openingUnderAuthorityLock else {
                throw M3RetentionReaderError.repositoryUnavailable
            }
            guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
            return try reader.captureAuthority(in: M3RetentionInventoryContext(repository: self))
        }
    }

    func captureRetentionSessionSources(_ reader: M3RetentionInventoryReader,
                                        limits: M3RetentionPreviewLimits) throws -> M3RetentionSessionSourceCapture {
        guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
        return try withRootContext {
            guard !self.isShutDown, !self.openingUnderAuthorityLock else {
                throw M3RetentionReaderError.repositoryUnavailable
            }
            guard !M3AuthorityLock.isHeldByCurrentThread else { throw M3RetentionReaderError.nestedAuthorityLease }
            return try reader.captureSessionSources(in: M3RetentionInventoryContext(repository: self), limits: limits)
        }
    }

    /// Only the reader can mint this temporary admission, after obtaining both
    /// existing leases inside this instance's checked context. Never hop queues
    /// or enter `perform` here. The capability expires before either lock exits.
    func retentionSnapshot(under lease: M3RetentionInventoryLease) throws -> M3DataSnapshot {
        guard lease.admits(self), !isShutDown, !openingUnderAuthorityLock else {
            throw M3RetentionReaderError.repositoryUnavailable
        }
        // A peer may have committed since this context last fetched. Match the
        // ordinary read freshness boundary, but refuse rather than discard any
        // unsaved work when servicing this explicitly read-only observation.
        guard !context.hasChanges else { throw M3RetentionReaderError.unsavedContextChanges }
        context.reset()
        return try snapshotOnContext()
    }

    static func validateHistorySnapshot(_ snapshot: M3DataSnapshot) throws {
        try validateSnapshot(snapshot)
    }

    /// Independently enforce the established ownership capability at
    /// the repository boundary, before either preparation or a database write.
    func clearHistoryAtomically<T: Sendable>(
        ownership: any M3HistoryOwnership,
        interruptBeforeSave: Bool = false,
        prepare: @escaping @Sendable (M3DataSnapshot) throws -> M3RetentionState,
        willSave: @escaping @Sendable (M3DataSnapshot) throws -> Void = { _ in },
        complete: @escaping @Sendable (M3DataSnapshot, Int) throws -> T
    ) throws -> T {
        guard !M3NativeWire.contains(try loadSnapshot()) else { throw M3NativeSessionError.unsupportedMutation }
        try ownership.validate()
        guard storeURL.deletingLastPathComponent().standardizedFileURL.path == ownership.root.standardizedFileURL.path,
              storeURL.lastPathComponent == M3DataBootstrap.storeFilename else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        try M3HistoryFiles(root: ownership.root, ownership: ownership,
            coordination: M3HistoryRetention.coordinationFiles(self)).validateTree()
        return try perform {
            try ownership.validate()
            try M3HistoryFiles(root: ownership.root, ownership: ownership,
                coordination: M3HistoryRetention.coordinationFiles(self)).validateTree()
            let prior = try self.loadSnapshot()
            guard !M3NativeWire.contains(prior) else { throw M3NativeSessionError.unsupportedMutation }
            let retention = try prepare(prior)
            try Self.validateRetention(retention)
            if let admission = self.rootAdmission {
                guard let permit = try admission.borrowedPermit() else { throw StorageRootAdmissionError.invalidPermit }
                try admission.requireExecutingHistory(using: permit)
            }
            guard prior.retentionState.map({ $0.historyClearedBefore <= retention.historyClearedBefore }) ?? true else {
                throw M3DataRepositoryError.invalidRetentionState
            }
            let cutoff = retention.historyClearedBefore
            let removedCount = prior.actualIntervals.filter { M3HistoryRetention.eligible($0, cutoff: cutoff) }.count
            try self.performMutation {
                try self.latchPlanLocks(at: cutoff)
                for object in try self.fetchObjects(named: Entity.actual,
                    predicate: NSPredicate(format: "endedAt != nil AND endedAt <= %@", cutoff as NSDate)) {
                    self.context.delete(object)
                }
                for object in try self.fetchObjects(named: Entity.lifecycle,
                    predicate: NSPredicate(format: "endedAt != nil AND endedAt <= %@", cutoff as NSDate)) {
                    self.context.delete(object)
                }
                try self.deleteAll(named: Entity.quarantine)
                if let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                   let data = runtime.value(forKey: "session") as? Data {
                    let sanitized = try M3HistoryRetention.sanitizedSession(data, cutoff: cutoff)
                    if sanitized != data {
                        runtime.setValue(sanitized, forKey: "session")
                        let revision = runtime.value(forKey: "sessionRevision") as? Int64 ?? 0
                        guard revision < Int64.max else { throw M3DataRepositoryError.staleRuntimeRevision }
                        runtime.setValue(revision + 1, forKey: "sessionRevision")
                    }
                }
                try self.deleteAll(named: Entity.retention)
                self.insert(retention)
                try Self.validateSnapshot(self.loadSnapshot())
                // Durable metadata may describe both the before and prepared
                // result before SQLite save, making either crash outcome replayable.
                try willSave(self.loadSnapshot())
                if interruptBeforeSave { throw M3HistoryRetentionError.interrupted }
            }
            // Compact only this admitted, capability-owned store. Deleted
            // history payload must not survive in SQLite free pages.
            var database: OpaquePointer?
            guard sqlite3_open_v2(self.storeURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                if let database { sqlite3_close(database) }
                throw M3HistoryRetentionError.interrupted
            }
            defer { sqlite3_close(database) }
            guard sqlite3_exec(database, "PRAGMA secure_delete=ON; VACUUM;", nil, nil, nil) == SQLITE_OK else {
                throw M3HistoryRetentionError.interrupted
            }
            return try complete(self.loadSnapshot(), removedCount)
        }
    }

    public func install(_ snapshot: M3DataSnapshot) throws {
        guard !M3NativeWire.contains(snapshot) else { throw M3NativeSessionError.unsupportedMutation }
        try Self.validateSnapshot(snapshot)
        try performMutation {
            // A reset rollback may hold a snapshot captured before retention
            // advanced. Compare durable state under this mutation's lease,
            // before deleting anything; do not relabel stale data with max().
            let currentRetention = try self.fetchRetentionState()
            try Self.validateRetention(currentRetention)
            if let currentRetention {
                guard let incoming = snapshot.retentionState,
                      incoming.historyClearedBefore >= currentRetention.historyClearedBefore else {
                    throw M3DataRepositoryError.invalidRetentionState
                }
            }
            try Self.validateActualRetention(snapshot.actualIntervals, retention: snapshot.retentionState)
            try Self.validateSessionRetention(snapshot.runtime?.session, retention: snapshot.retentionState)
            if let cutoff = snapshot.retentionState?.historyClearedBefore,
               snapshot.lifecycleIntervals.contains(where: { interval in
                   interval.endedAt.map { $0 <= cutoff } ?? false
               }) {
                throw M3DataRepositoryError.invalidRetentionState
            }
            try self.deleteAll(named: Entity.plan)
            try self.deleteAll(named: Entity.actual)
            try self.deleteAll(named: Entity.runtime)
            try self.deleteAll(named: Entity.quarantine)
            try self.deleteAll(named: Entity.receipt)
            try self.deleteAll(named: Entity.planDocument)
            try self.deleteAll(named: Entity.reminderDocument)
            try self.deleteAll(named: Entity.lifecycle)
            try self.deleteAll(named: Entity.actionEvent)
            try self.deleteAll(named: Entity.deviceIdentity)
            try self.deleteAll(named: Entity.retention)
            try self.deleteAll(named: Entity.planProposal)
            for occurrence in snapshot.plannedOccurrences {
                self.insert(occurrence)
            }
            for interval in snapshot.actualIntervals {
                self.insert(interval)
            }
            if let runtime = snapshot.runtime {
                self.insert(runtime)
            }
            for record in snapshot.quarantine {
                self.insert(record)
            }
            for document in snapshot.planDocuments {
                self.insert(document)
            }
            for document in snapshot.reminderDocuments {
                self.insert(document)
            }
            for receipt in snapshot.actionReceipts {
                self.insert(receipt)
            }
            for interval in snapshot.lifecycleIntervals {
                self.insert(interval)
            }
            for event in snapshot.actionEvents {
                self.insert(event)
            }
            for identity in snapshot.deviceIdentities {
                self.insert(identity)
            }
            if let retention = snapshot.retentionState {
                self.insert(retention)
            }
            for proposal in snapshot.planProposals {
                self.insert(proposal)
            }
        }
    }

    // Accessed only on context's serialized queue, while holding its authority lock.
    private var composingDayBoundary = false
    private enum NativeWriteIntent: Equatable, Sendable {
        case other, metadata, root, actual(UUID), boundary(UUID), lifecycle(UUID)
        case ask(UUID), cleanup(UUID), diagnostic(UUID), scheduledEnd(UUID), protectedPending(UUID), protectedBase(UUID), protectedSettings(UUID), executionPolicy(UUID), globalPendingClose(UUID)
    }
    private struct NativeComposition: Sendable {
        let command: M3NativeSessionCommand
        let origin: M3NativeSessionOrigin
        let derivation: M3NativeReceiptAuthority.Derivation
        let before: M3DataSnapshot
        let priorAudit: M3NativeReceiptAuthority?
    }
    private var nativeComposition: NativeComposition?
    private var nativeChildAdmission: NativeWriteIntent?
    private var nativeRootInProgress = false
    #if DEBUG
    enum NativeSessionFault: Equatable, Sendable { case beforeMutation, afterChild, beforeSave, afterCommit, afterOwnedChild(UUID) }
    private var nativeSessionFault: NativeSessionFault?
    func failNativeSessionForTesting(_ phase: NativeSessionFault) {
        lifecycleFaultLock.withLock { nativeSessionFault = phase }
    }
    private func consumeNativeSessionFault(_ phase: NativeSessionFault) throws {
        let fail = lifecycleFaultLock.withLock {
            guard nativeSessionFault == phase else { return false }; nativeSessionFault = nil; return true
        }
        if fail { throw M3NativeSessionError.injectedFailure }
    }
    #endif

    /// The only canonical native root commit. Children retain their domain
    /// validators, while this outer transaction owns the one save/rollback.
    func applyNativeSession(_ command: M3NativeSessionCommand, binding: M3NativeExecutorBinding,
                            currentReading: ClockReading, lifecycleAdmission: M3NativeLifecycleAdmission? = nil,
                            protectedAdmission: M3NativeProtectedAdmission? = nil, frontmostAdmission: M3NativeFrontmostAdmission? = nil,
                            settingsAdmission: M3NativeProtectedSettingsAdmission? = nil,
                            handoverAdmission: M3NativeProtectedHandoverAdmission? = nil,
                            policyAdmission: M3NativeExecutionPolicyAdmission? = nil) throws -> M3NativeSessionReceipt {
        let result = try binding.withCurrentCalendar {
            try applyNativeSessionWithCalendar(command, binding: binding, currentReading: currentReading,
                lifecycleAdmission: lifecycleAdmission, protectedAdmission: protectedAdmission,
                frontmostAdmission: frontmostAdmission, settingsAdmission: settingsAdmission,
                handoverAdmission: handoverAdmission, policyAdmission: policyAdmission)
        }
        #if DEBUG
        try consumeNativeSessionFault(.afterCommit)
        #endif
        return result
    }

    private func applyNativeSessionWithCalendar(_ command: M3NativeSessionCommand, binding: M3NativeExecutorBinding,
                            currentReading: ClockReading, lifecycleAdmission: M3NativeLifecycleAdmission?,
                            protectedAdmission: M3NativeProtectedAdmission?, frontmostAdmission: M3NativeFrontmostAdmission?,
                            settingsAdmission: M3NativeProtectedSettingsAdmission?,
                            handoverAdmission: M3NativeProtectedHandoverAdmission?,
                            policyAdmission: M3NativeExecutionPolicyAdmission?) throws -> M3NativeSessionReceipt {
        try performMutation(intent: .root) {
            try binding.require(self)
            let before = try self.snapshotOnContext()
            try Self.validateSnapshot(before)
            let audit = try M3NativeReceiptAuthority.audit(before)
            if let audit {
                guard audit.origin.root == binding.root, audit.origin.domain == binding.domain,
                      audit.origin.executorScope == binding.executorScope else { throw M3NativeSessionError.invalidAuthority }
            }
            let request = try M3NativeWire.encode(command)
            if let saved = before.actionReceipts.first(where: { $0.operationID == command.operationID }) {
                guard saved.requestData == request, let receipt = audit?.receipts[command.operationID] else {
                    throw M3NativeSessionError.duplicateOperation
                }
                return receipt
            }
            // A stale uncommitted command retains its IDs and remains blocked.
            // Only a durable exact receipt may be replayed at a newer reading.
            guard currentReading == command.reading else { throw M3NativeSessionError.expiredCommand }
            guard command.root == binding.root, command.domain == binding.domain,
                  command.executorScope == binding.executorScope, command.process == binding.process else {
                throw M3NativeSessionError.invalidAuthority
            }
            if audit == nil, command.protectedEnrollment != nil {
                guard let protectedAdmission else { throw M3NativeSessionError.invalidAuthority }
                try protectedAdmission.require(command: command, repository: self, binding: binding)
            }
            #if DEBUG
            if audit == nil { try binding.calendar?.requireOrigin(before, reading: command.reading) }
            #endif
            let origin = try audit?.origin ?? M3NativeReceiptAuthority.makeOrigin(before, command: command)
            let replay = audit?.context ?? .empty
            let d = try M3NativeReceiptAuthority.derive(command, origin: origin, before: before, prior: audit?.latest, context: replay)
            // A B02 child is re-prepared with the intent its builder used under
            // the pre-change replay context: a global lineage's entry is
            // predecessor-only, while a first adoption settles an owed entry
            // under the legacy builder's full intent.
            let boundaryIntent: M3DayBoundaryIntent = command.reading.wallTime == origin.coverage.endsAt
                || replay.globalPolicy != nil ? .closePredecessorOnly : .full
            #if DEBUG
            try self.consumeNativeSessionFault(.beforeMutation)
            #endif
            if let request = command.frontmostRequest, !command.isProtectedSettings {
                guard let frontmostAdmission, request.registration.sessionID == audit?.latest.marker.sessionID else { throw M3NativeSessionError.invalidAuthority }
                try frontmostAdmission.require(command: command, repository: self, binding: binding)
            }
            if command.lifecycleRequest != nil || audit?.latest.lifecycleState != nil {
                guard let lifecycleAdmission else { throw M3NativeSessionError.invalidAuthority }
                try lifecycleAdmission.require(command: command, repository: self, binding: binding)
            }
            if command.isProtectedSettings {
                guard let settingsAdmission, let handoverAdmission, let audit else { throw M3NativeSessionError.invalidAuthority }
                try settingsAdmission.require(command: command, repository: self, binding: binding, audit: audit)
                try handoverAdmission.require(command: command, repository: self, binding: binding)
            }
            if command.isExecutionPolicy {
                guard let policyAdmission, let audit else { throw M3NativeSessionError.invalidAuthority }
                try policyAdmission.require(command: command, repository: self, binding: binding, audit: audit)
            }
            guard self.nativeComposition == nil else { throw M3NativeSessionError.invalidAuthority }
            self.nativeComposition = .init(command: command, origin: origin, derivation: d, before: before, priorAudit: audit)
            defer { self.nativeComposition = nil; self.nativeChildAdmission = nil }
            if let result = d.batch, !result.steps.isEmpty {
                for step in result.steps {
                    switch step {
                    case let .actual(child):
                        self.nativeChildAdmission = .actual(child.operationID)
                        _ = try self.transitionActual(child)
                    case let .ask(child):
                        self.nativeChildAdmission = .ask(child.operationID)
                        _ = try self.applyAskFirstTransition(command: child)
                    case let .boundary(child):
                        self.nativeChildAdmission = .boundary(child.identities.boundary)
                        _ = try self.applyDayBoundary(command: child, intent: boundaryIntent)
                    case let .diagnostic(child):
                        self.nativeChildAdmission = .diagnostic(child.operationID)
                        try self.applyNativeDiagnostic(child)
                    case let .scheduledEnd(child):
                        self.nativeChildAdmission = .scheduledEnd(child.operationID)
                        try self.applyNativeScheduledEnd(child)
                    case let .protectedPending(child):
                        self.nativeChildAdmission = .protectedPending(child.operationID)
                        try self.applyNativeProtectedPending(child)
                    case let .lifecycle(child):
                        self.nativeChildAdmission = .lifecycle(child.operationID)
                        try self.applyNativeLifecycleChild(child)
                    case let .protectedSettings(child):
                        self.nativeChildAdmission = .protectedSettings(child.operationID)
                        try self.applyNativeProtectedSettings(child)
                    case let .executionPolicy(child):
                        self.nativeChildAdmission = .executionPolicy(child.operationID)
                        try self.applyNativeExecutionPolicy(child)
                    case let .globalPendingClose(child):
                        self.nativeChildAdmission = .globalPendingClose(child.operationID)
                        try self.applyNativeGlobalPendingClose(child)
                    case let .protectedBase(child):
                        self.nativeChildAdmission = .protectedBase(child.operationID)
                        try self.applyNativeProtectedBase(child)
                    case let .cleanup(child):
                        self.nativeChildAdmission = .cleanup(child.operationID)
                        try self.applyNativePendingCleanup(child)
                    }
                }
            } else if let child = d.lifecycleChild {
                self.nativeChildAdmission = .lifecycle(child.operationID)
                try self.applyNativeLifecycleChild(child)
            } else if let child = d.actualChild {
                self.nativeChildAdmission = .actual(child.operationID)
                _ = try self.transitionActual(child)
            } else if let child = d.boundaryChild {
                self.nativeChildAdmission = .boundary(child.identities.boundary)
                _ = try self.applyDayBoundary(command: child, intent: boundaryIntent)
            } else {
                for a in d.receipt.effects.closedActuals {
                    guard let object = try self.fetchOne(named: Entity.actual,
                        predicate: NSPredicate(format: "executionID == %@", a.executionID as CVarArg)),
                          object.value(forKey: "endedAt") == nil else { throw M3NativeSessionError.invalidJournal }
                    object.setValue(a.endedAt, forKey: "endedAt")
                }
                for point in d.receipt.effects.retiredPoints {
                    guard before.actualIntervals.contains(point.original),
                          let object = try self.fetchOne(named: Entity.actual,
                            predicate: NSPredicate(format: "executionID == %@", point.original.executionID as CVarArg)) else {
                        throw M3NativeSessionError.invalidJournal
                    }
                    self.context.delete(object)
                }
                for a in d.receipt.effects.newActuals { self.insert(a) }
                for l in d.receipt.effects.newLifecycle { self.insert(l) }
                guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil) else { throw M3NativeSessionError.invalidJournal }
                runtime.setValue(d.receipt.effects.pendingCleanup?.expectedSessionRevision ?? d.receipt.revision, forKey: "sessionRevision")
                runtime.setValue(d.receipt.activeExecutionID, forKey: "activeExecutionID")
            }
            if let cleanup = d.receipt.effects.pendingCleanup, d.batch?.steps.contains(.cleanup(cleanup)) != true {
                self.nativeChildAdmission = .cleanup(cleanup.operationID)
                try self.applyNativePendingCleanup(cleanup)
            }
            try self.latchPlanLocks(at: command.reading.wallTime)
            #if DEBUG
            try self.consumeNativeSessionFault(.afterChild)
            #endif
            if audit == nil {
                self.insert(M3ActionEvent(eventID: origin.eventID, idempotencyKey: origin.eventID,
                    occurredAt: origin.coverage.startsAt, kind: M3NativeWire.originKind, payload: try M3NativeWire.encode(origin)))
            }
            self.insert(M3ActionEvent(eventID: command.frameID, idempotencyKey: command.frameID,
                occurredAt: command.reading.wallTime, kind: M3NativeWire.commitKind, payload: try M3NativeWire.encode(d.commit)))
            self.insert(M3ActionReceipt(operationID: command.operationID, requestData: request,
                resultData: try M3NativeWire.encode(d.receipt)))
            try Self.validateSnapshot(self.snapshotOnContext())
            if command.isExecutionPolicy {
                guard let policyAdmission, let audit, let lifecycleAdmission else { throw M3NativeSessionError.invalidAuthority }
                try policyAdmission.require(command: command, repository: self, binding: binding, audit: audit)
                try lifecycleAdmission.require(command: command, repository: self, binding: binding)
                if command.frontmostRequest != nil {
                    guard let frontmostAdmission else { throw M3NativeSessionError.invalidAuthority }
                    try frontmostAdmission.require(command: command, repository: self, binding: binding)
                }
            }
            #if DEBUG
            try self.consumeNativeSessionFault(.beforeSave)
            #endif
            return d.receipt
        }
    }

    /// A native-only child: exact pure derivation, one-shot admission and the
    /// outer root's single save. Legacy lifecycle shape/validators are unchanged.
    private func applyNativeLifecycleChild(_ child: M3NativeLifecycleChild) throws {
        try performMutation(intent: .lifecycle(child.operationID)) {
            guard let composition = self.nativeComposition, composition.derivation.lifecycleChild == child,
                  let lifecycle = composition.derivation.receipt.effects.lifecycle else {
                throw M3NativeSessionError.invalidAuthority
            }
            let d = composition.derivation, before = try self.snapshotOnContext()
            let prefix = d.batch?.prefixes[child.operationID] ?? d.snapshot
            guard try M3NativeReceiptAuthority.stateDigest(before) == child.beforeDigest else {
                throw M3NativeSessionError.invalidJournal
            }
            for a in prefix.actualIntervals where before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0.endedAt == nil && a.endedAt != nil }) {
                guard let original = before.actualIntervals.first(where: { $0.executionID == a.executionID }),
                      original.endedAt == nil,
                      M3NativeReceiptAuthority.closing(original, at: a.endedAt!) == a,
                      let object = try self.fetchOne(named: Entity.actual,
                        predicate: NSPredicate(format: "executionID == %@", a.executionID as CVarArg)) else {
                    throw M3NativeSessionError.invalidJournal
                }
                object.setValue(a.endedAt, forKey: "endedAt")
            }
            for point in d.receipt.effects.retiredPoints {
                guard before.actualIntervals.contains(point.original),
                      let object = try self.fetchOne(named: Entity.actual,
                        predicate: NSPredicate(format: "executionID == %@", point.original.executionID as CVarArg)) else {
                    throw M3NativeSessionError.invalidJournal
                }
                self.context.delete(object)
            }
            for row in lifecycle.updatedLifecycle {
                guard let original = before.lifecycleIntervals.first(where: { $0.intervalID == row.intervalID }),
                      original.endedAt == nil, original.kind == row.kind, original.startedAt == row.startedAt,
                      original.reasonCode == row.reasonCode,
                      let object = try self.fetchOne(named: Entity.lifecycle,
                        predicate: NSPredicate(format: "intervalID == %@", row.intervalID as CVarArg)) else {
                    throw M3NativeSessionError.invalidJournal
                }
                object.setValue(row.endedAt, forKey: "endedAt"); object.setValue(row.evidencePayload, forKey: "evidencePayload")
            }
            for point in lifecycle.retiredLifecyclePoints {
                guard before.lifecycleIntervals.contains(point.original),
                      let object = try self.fetchOne(named: Entity.lifecycle,
                        predicate: NSPredicate(format: "intervalID == %@", point.original.intervalID as CVarArg)) else {
                    throw M3NativeSessionError.invalidJournal
                }
                self.context.delete(object)
            }
            for a in prefix.actualIntervals where !before.actualIntervals.contains(where: { $0.executionID == a.executionID }) { self.insert(a) }
            for l in prefix.lifecycleIntervals where !before.lifecycleIntervals.contains(where: { $0.intervalID == l.intervalID }) { self.insert(l) }
            guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  let receipt = d.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else {
                throw M3NativeSessionError.invalidJournal
            }
            let childResult = try M3NativeWire.decode(M3NativeLifecycleChildResult.self, receipt.resultData)
            runtime.setValue(childResult.revision, forKey: "sessionRevision")
            runtime.setValue(childResult.activeExecutionID, forKey: "activeExecutionID")
            self.insert(receipt)
            guard try M3NativeReceiptAuthority.stateDigest(self.snapshotOnContext()) == child.afterDigest else {
                throw M3NativeSessionError.invalidJournal
            }
            if d.batch?.steps.contains(.lifecycle(child)) == true {
                try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
            } else if d.receipt.effects.pendingCleanup == nil {
                try self.validateComposedSnapshot(self.snapshotOnContext())
            } else {
                // This child already matched the exact before/after digest.
                // Validate its domain rows now; the root's full replay also
                // verifies the owed cleanup before the sole outer save.
                try Self.validateActual(try self.fetchActual())
                try Self.validateLifecycle(try self.fetchLifecycleIntervals())
            }
        }
    }

    /// An intermediate native prefix has one exact pure derivation. This is
    /// not a caller-controlled partial-audit mode; unmatched rows, events or
    /// receipts refuse, and the completed root still passes every reader.
    private func validateNativeCompositionPrefix(_ snapshot: M3DataSnapshot, through id: UUID) throws {
        guard let composition = nativeComposition,
              let expected = composition.derivation.batch?.prefixes[id] else {
            throw M3NativeSessionError.invalidAuthority
        }
        let normalized = M3NativeReceiptAuthority.changing(snapshot, plans: expected.planDocuments)
        guard try M3NativeReceiptAuthority.planDigest(snapshot, keepingLocks: false)
                == M3NativeReceiptAuthority.planDigest(expected, keepingLocks: false),
              try M3NativeReceiptAuthority.stateDigest(normalized) == M3NativeReceiptAuthority.stateDigest(expected),
              snapshot.actionEvents.sorted(by: { $0.eventID.uuidString < $1.eventID.uuidString })
                == expected.actionEvents.sorted(by: { $0.eventID.uuidString < $1.eventID.uuidString }),
              snapshot.actionReceipts.sorted(by: { $0.operationID.uuidString < $1.operationID.uuidString })
                == expected.actionReceipts.sorted(by: { $0.operationID.uuidString < $1.operationID.uuidString }) else {
            throw M3NativeSessionError.invalidJournal
        }
        try M3NativeReceiptAuthority.validateExtensionPrefix(snapshot, derivation: composition.derivation, prior: composition.priorAudit?.context ?? .empty)
        try Self.validateActual(snapshot.actualIntervals)
        try Self.validateLifecycle(snapshot.lifecycleIntervals)
        try Self.validateActionEvents(snapshot.actionEvents)
        _ = try M3PendingPayload.current(in: snapshot.actionEvents)
        try Self.validateAskFirstAudit(snapshot.actionEvents, receipts: snapshot.actionReceipts,
            plannedOccurrences: snapshot.plannedOccurrences,
            actualIntervals: snapshot.actualIntervals + composition.derivation.receipt.effects.retiredPoints.map(\.original),
            nativeCleanups: Dictionary((composition.priorAudit?.pendingCleanups ?? [:]).map { ($0.key, $0.value) } + [composition.derivation.receipt.effects.pendingCleanup].compactMap { $0 }.map { ($0.eventID, $0) }, uniquingKeysWith: { a, _ in a }),
            nativeProtected: Dictionary((composition.priorAudit?.protectedPending ?? [:]).map { ($0.key, $0.value) } + (composition.derivation.receipt.effects.protectedRest?.pendingChanges ?? []).map { ($0.eventID, $0) }, uniquingKeysWith: { a, _ in a }),
            nativeOutcomes: try M3NativeProtectedRest.outcomeIndex(snapshot.actionEvents),
            nativeGlobal: Dictionary((composition.priorAudit?.globalPendingCloses ?? [:]).map { ($0.key, $0.value) } + (composition.derivation.receipt.effects.globalEpisode?.pendingCloses ?? []).map { ($0.eventID, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    private func closeNativeOrPositiveActual(_ object: NSManagedObject, at: Date) throws -> UUID {
        guard let id = object.value(forKey: "executionID") as? UUID,
              let start = object.value(forKey: "startedAt") as? Date else {
            throw M3DataRepositoryError.invalidActualInterval
        }
        if at > start { object.setValue(at, forKey: "endedAt"); return id }
        guard at == start, let composition = nativeComposition,
              let point = composition.derivation.receipt.effects.retiredPoints.first(where: { $0.original.executionID == id }),
              point.at == at, composition.before.actualIntervals.contains(point.original),
              composition.priorAudit?.latest.checkpoint.at == at,
              composition.priorAudit?.latest.checkpoint.openExecutionID == id,
              point.checkpointCommitID == composition.priorAudit?.latest.command.frameID,
              point.openingOperationID == M3NativeReceiptAuthority.openingOwner(id, in: composition.before) else {
            throw M3DataRepositoryError.invalidActualInterval
        }
        // Return the true predecessor ID before removing its point row.
        self.context.delete(object)
        return id
    }

    private func applyNativeDiagnostic(_ child: M3NativeDiagnosticChild) throws {
        try performMutation(intent: .diagnostic(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.batch?.steps.contains(.diagnostic(child)) == true,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedRevision,
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else {
                throw M3NativeSessionError.invalidAuthority
            }
            self.insert(child.event); self.insert(receipt)
            runtime.setValue(child.expectedRevision + 1, forKey: "sessionRevision")
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }

    private func applyNativeScheduledEnd(_ child: M3NativeScheduledEnd) throws {
        try performMutation(intent: .scheduledEnd(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.batch?.steps.contains(.scheduledEnd(child)) == true,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedRevision,
                  try self.fetchActual().first(where: { $0.endedAt == nil }) == child.expected,
                  let object = try self.fetchOne(named: Entity.actual,
                    predicate: NSPredicate(format: "executionID == %@", child.expected.executionID as CVarArg)),
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else {
                throw M3NativeSessionError.invalidAuthority
            }
            _ = try self.closeNativeOrPositiveActual(object, at: child.at)
            runtime.setValue(nil, forKey: "activeExecutionID")
            runtime.setValue(child.expectedRevision + 1, forKey: "sessionRevision")
            self.insert(receipt)
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }

    private func applyNativeProtectedSettings(_ child: M3NativeProtectedSettingsChild) throws {
        try performMutation(intent: .protectedSettings(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.receipt.effects.protectedSettings?.child == child,
                  composition.derivation.batch?.steps.contains(.protectedSettings(child)) == true,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  runtime.value(forKey: "configuration") as? Data == child.beforeConfiguration,
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedSessionRevision,
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else {
                throw M3NativeSessionError.invalidAuthority
            }
            runtime.setValue(child.afterConfiguration, forKey: "configuration")
            runtime.setValue(child.sessionRevision, forKey: "sessionRevision")
            self.insert(M3ActionEvent(eventID: child.eventID, idempotencyKey: child.eventID,
                occurredAt: child.reading.wallTime, kind: M3NativeProtectedSettingsChild.eventKind,
                payload: try M3NativeWire.encode(child)))
            self.insert(receipt)
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }

    private func applyNativeExecutionPolicy(_ child: M3NativeExecutionPolicyChild) throws {
        try performMutation(intent: .executionPolicy(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.receipt.effects.executionPolicy?.child == child,
                  composition.derivation.batch?.steps.contains(.executionPolicy(child)) == true,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  runtime.value(forKey: "configuration") as? Data == child.beforeConfiguration,
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedSessionRevision,
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else { throw M3NativeSessionError.invalidAuthority }
            runtime.setValue(child.afterConfiguration, forKey: "configuration")
            runtime.setValue(child.sessionRevision, forKey: "sessionRevision")
            self.insert(M3ActionEvent(eventID: child.eventID, idempotencyKey: child.eventID,
                occurredAt: child.reading.wallTime, kind: M3NativeExecutionPolicyChild.eventKind, payload: try M3NativeWire.encode(child)))
            self.insert(receipt)
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }
    private func applyNativeGlobalPendingClose(_ child: M3NativeGlobalPendingClose) throws {
        try performMutation(intent: .globalPendingClose(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.batch?.steps.contains(.globalPendingClose(child)) == true,
                  composition.derivation.receipt.effects.globalEpisode?.pendingCloses?.contains(child) == true,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedSessionRevision,
                  try M3PendingPayload.current(in: self.fetchActionEvents()) == child.expected,
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else { throw M3NativeSessionError.invalidAuthority }
            let events = composition.derivation.receipt.effects.runtimeEvents.filter { $0.eventID == child.eventID || $0.eventID == child.outcomeEventID }
            guard events.count == 2 else { throw M3NativeSessionError.invalidJournal }
            for event in events { self.insert(event) }
            self.insert(receipt); runtime.setValue(child.sessionRevision, forKey: "sessionRevision")
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }

    private func applyNativeProtectedBase(_ child: M3NativeProtectedBaseChild) throws {
        try performMutation(intent: .protectedBase(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.batch?.steps.contains(.protectedBase(child)) == true,
                  try M3NativeReceiptAuthority.stateDigest(self.snapshotOnContext()) == child.beforeDigest,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else { throw M3NativeSessionError.invalidAuthority }
            let effects = composition.derivation.receipt.effects
            for a in effects.closedActuals {
                guard let object = try self.fetchOne(named: Entity.actual, predicate: NSPredicate(format: "executionID == %@", a.executionID as CVarArg)) else { throw M3NativeSessionError.invalidJournal }
                _ = try self.closeNativeOrPositiveActual(object, at: a.endedAt!)
            }
            for point in effects.retiredPoints {
                guard let object = try self.fetchOne(named: Entity.actual, predicate: NSPredicate(format: "executionID == %@", point.original.executionID as CVarArg)) else { throw M3NativeSessionError.invalidJournal }
                _ = try self.closeNativeOrPositiveActual(object, at: point.at)
            }
            for a in effects.newActuals { self.insert(a) }
            for l in effects.newLifecycle { self.insert(l) }
            runtime.setValue(child.expectedRevision + 1, forKey: "sessionRevision")
            runtime.setValue(composition.derivation.receipt.activeExecutionID, forKey: "activeExecutionID")
            self.insert(receipt)
            guard try M3NativeReceiptAuthority.stateDigest(self.snapshotOnContext()) == child.afterDigest else { throw M3NativeSessionError.invalidJournal }
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }

    private func applyNativeProtectedPending(_ child: M3NativeProtectedPending) throws {
        try performMutation(intent: .protectedPending(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.batch?.steps.contains(.protectedPending(child)) == true,
                  composition.derivation.receipt.effects.protectedRest?.pendingChanges.contains(child) == true,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedSessionRevision,
                  try M3PendingPayload.current(in: self.fetchActionEvents()) == child.expected,
                  let event = composition.derivation.receipt.effects.protectedRest?.events.first(where: { $0.eventID == child.eventID }),
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else { throw M3NativeSessionError.invalidAuthority }
            self.insert(event); self.insert(receipt)
            runtime.setValue(child.sessionRevision, forKey: "sessionRevision")
            try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
        }
    }

    private func applyNativePendingCleanup(_ child: M3NativePendingCleanup) throws {
        try performMutation(intent: .cleanup(child.operationID)) {
            guard let composition = self.nativeComposition,
                  composition.derivation.receipt.effects.pendingCleanup == child,
                  let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1) == child.expectedSessionRevision,
                  try M3PendingPayload.current(in: self.fetchActionEvents()) == child.expected,
                  let event = composition.derivation.receipt.effects.runtimeEvents.first(where: { $0.eventID == child.eventID }),
                  let receipt = composition.derivation.receipt.effects.children.first(where: { $0.operationID == child.operationID }) else {
                throw M3NativeSessionError.invalidAuthority
            }
            self.insert(event); self.insert(receipt)
            runtime.setValue(child.sessionRevision, forKey: "sessionRevision")
            if composition.derivation.batch?.steps.contains(.cleanup(child)) == true {
                try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: child.operationID)
            } else { try self.validateComposedSnapshot(self.snapshotOnContext()) }
        }
    }

    /// B02's ordinary final audit sees a complete *value* root frame before it
    /// is inserted. This proves the exact authorized batch without disabling
    /// any domain reader or exposing a public partial-ledger exemption.
    private func validateComposedSnapshot(_ snapshot: M3DataSnapshot) throws {
        guard let composition = nativeComposition else { try Self.validateSnapshot(snapshot); return }
        let d = composition.derivation, c = composition.command
        var events = snapshot.actionEvents
        if !events.contains(where: { $0.eventID == composition.origin.eventID }) {
            events.append(.init(eventID: composition.origin.eventID, idempotencyKey: composition.origin.eventID,
                occurredAt: composition.origin.coverage.startsAt, kind: M3NativeWire.originKind,
                payload: try M3NativeWire.encode(composition.origin)))
        }
        events.append(.init(eventID: c.frameID, idempotencyKey: c.frameID, occurredAt: c.reading.wallTime,
            kind: M3NativeWire.commitKind, payload: try M3NativeWire.encode(d.commit)))
        let root = M3ActionReceipt(operationID: c.operationID, requestData: try M3NativeWire.encode(c),
            resultData: try M3NativeWire.encode(d.receipt))
        // Root latching is part of the exact completion, still checked again
        // against the actual post-child context before the outer save.
        let sealed = M3NativeReceiptAuthority.changing(snapshot, plans: d.snapshot.planDocuments,
            events: events, receipts: snapshot.actionReceipts + [root])
        try Self.validateSnapshot(sealed)
    }

    private func guardNativeWrite(_ intent: NativeWriteIntent) throws {
        // Save notifications may reenter the context after the child scope has
        // ended. An unsaved root receipt must never be returned as a durable ACK.
        guard !nativeRootInProgress || nativeComposition != nil else { throw M3NativeSessionError.unsupportedMutation }
        if let composition = nativeComposition {
            // Consume private one-shot admission before execution; reentrant
            // callbacks cannot borrow the scope or ACK an unsaved child by ID.
            guard nativeChildAdmission == intent else { throw M3NativeSessionError.unsupportedMutation }
            let authorized: Bool
            switch intent {
            case let .actual(id):
                authorized = composition.derivation.actualChild?.operationID == id
                    || composition.derivation.boundaryChild?.steps.contains(where: { step in
                        if case .actual = step { return step.operationID == id }; return false
                    }) == true
                    || composition.derivation.batch?.children.contains(where: { $0.operationID == id && (try? M3NativeWire.decode(M3ActualTransition.self, $0.requestData)) != nil }) == true
            case let .boundary(id): authorized = composition.derivation.boundaryChild?.identities.boundary == id
                || composition.derivation.batch?.steps.contains(where: { if case let .boundary(b) = $0 { return b.identities.boundary == id }; return false }) == true
            case let .lifecycle(id): authorized = composition.derivation.lifecycleChild?.operationID == id
            case let .ask(id): authorized = composition.derivation.batch?.children.contains(where: { $0.operationID == id && (try? M3NativeWire.decode(M3AskFirstTransitionCommand.self, $0.requestData)) != nil }) == true
            case let .cleanup(id): authorized = composition.derivation.receipt.effects.pendingCleanup?.operationID == id
            case let .diagnostic(id): authorized = composition.derivation.batch?.steps.contains(where: { if case let .diagnostic(c) = $0 { return c.operationID == id }; return false }) == true
            case let .executionPolicy(id): authorized = composition.derivation.receipt.effects.executionPolicy?.child.operationID == id
            case let .globalPendingClose(id): authorized = composition.derivation.receipt.effects.globalEpisode?.pendingCloses?.contains(where: { $0.operationID == id }) == true
            case let .protectedSettings(id): authorized = composition.derivation.batch?.steps.contains(where: { if case let .protectedSettings(c) = $0 { return c.operationID == id }; return false }) == true
            case let .protectedBase(id): authorized = composition.derivation.batch?.steps.contains(where: { if case let .protectedBase(c) = $0 { return c.operationID == id }; return false }) == true
            case let .protectedPending(id): authorized = composition.derivation.batch?.steps.contains(where: { if case let .protectedPending(c) = $0 { return c.operationID == id }; return false }) == true
            case let .scheduledEnd(id): authorized = composition.derivation.batch?.steps.contains(where: { if case let .scheduledEnd(c) = $0 { return c.operationID == id }; return false }) == true
            default: authorized = false
            }
            guard authorized else { throw M3NativeSessionError.unsupportedMutation }
            nativeChildAdmission = nil
            return
        }
        guard M3NativeWire.contains(try snapshotOnContext()) else { return }
        switch intent {
        case .root: return
        case .metadata:
            guard try fetchObjects(named: Entity.metadata, predicate: nil).count == 1 else { throw M3NativeSessionError.invalidJournal }
            return
        default: throw M3NativeSessionError.unsupportedMutation
        }
    }


    public func applyDayBoundary(command: M3DayBoundaryCommand) throws -> M3DayBoundaryReceipt {
        try applyDayBoundary(command: command, intent: .full)
    }

    /// The explicit in-memory intent selects the whole canonical builder under
    /// the existing authority lock; no receipt/schema field or prefix is trusted.
    func applyDayBoundary(command: M3DayBoundaryCommand,
                          intent: M3DayBoundaryIntent) throws -> M3DayBoundaryReceipt {
        let result = try performMutation(intent: .boundary(command.identities.boundary)) {
            guard !self.composingDayBoundary else { throw M3DataRepositoryError.invalidRuntimeContext }
            let before = try self.snapshotOnContext()
            let ids = command.steps.map(\.operationID)
            guard !ids.isEmpty, Set(ids).count == ids.count else { throw M3DataRepositoryError.invalidTypedPayload }
            let authority = M3DayBoundaryAuthority(command: command)
            let authorityRequest = try authority.encodedRequest()
            if let saved = before.actionReceipts.first(where: { $0.operationID == command.identities.boundary }) {
                guard saved.requestData == authorityRequest else { throw M3DataRepositoryError.duplicateOperationID }
                try Self.validateSnapshot(before)
                return try M3DayBoundaryAuthority.validatedResult(receipt: saved,
                    receipts: before.actionReceipts, runtimeRevision: before.runtime?.sessionRevision)
            }
            // Individually committed children have no atomic batch provenance.
            guard before.actionReceipts.allSatisfy({ !ids.contains($0.operationID) }) else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            // Re-derive the entire bounded batch under the same lock. This
            // binds predecessor, plan/config revisions and new-day policy.
            guard try M3DayBoundaryService.prepare(snapshot: before, reading: command.reading,
                globalPolicy: command.globalPolicy, topology: command.topology,
                retryDelay: command.retryDelay, identities: command.identities, intent: intent) == command else {
                throw M3DataRepositoryError.staleRuntimeRevision
            }
            self.composingDayBoundary = true
            defer { self.composingDayBoundary = false }
            for step in command.steps {
                switch step {
                case let .actual(child):
                    if self.nativeComposition != nil { self.nativeChildAdmission = .actual(child.operationID) }
                    _ = try self.transitionActual(child)
                case let .ask(child):
                    if self.nativeComposition != nil { self.nativeChildAdmission = .ask(child.operationID) }
                    _ = try self.applyAskFirstTransition(command: child)
                }
            }
            // Backlinks are attached only after every strict child writer has
            // finished; no incomplete ledger is exposed to their validators.
            for step in command.steps {
                guard let object = try self.fetchOne(named: Entity.receipt,
                    predicate: NSPredicate(format: "operationID == %@", step.operationID as CVarArg)),
                      let request = object.value(forKey: "requestData") as? Data,
                      let result = object.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let tagged = try M3DayBoundaryAuthority.tagging(.init(operationID: step.operationID,
                    requestData: request, resultData: result), owner: command.identities.boundary)
                object.setValue(tagged.resultData, forKey: "resultData")
            }
            let children = try self.snapshotOnContext()
            let result = try authority.result(from: children.actionReceipts)
            guard children.runtime?.activeExecutionID == result.activeExecutionID,
                  children.runtime?.sessionRevision == result.sessionRevision else {
                throw M3DataRepositoryError.invalidRuntimeLink
            }
            self.insert(M3ActionReceipt(operationID: command.identities.boundary,
                requestData: authorityRequest, resultData: try Self.encoder.encode(result)))
            if self.nativeComposition?.derivation.batch != nil {
                try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: command.identities.boundary)
            } else { try self.validateComposedSnapshot(self.snapshotOnContext()) }
#if DEBUG
            if self.lifecycleFaultLock.withLock({ () -> Bool in
                let fail = self.failNextDayBoundary; self.failNextDayBoundary = false; return fail
            }) { throw M3DataRepositoryError.storeUnavailable }
#endif
            return result
        }
#if DEBUG
        if lifecycleFaultLock.withLock({ () -> Bool in
            let lose = loseNextDayBoundaryAcknowledgement; loseNextDayBoundaryAcknowledgement = false; return lose
        }) { throw M3DataRepositoryError.storeUnavailable }
#endif
        return result
    }

#if DEBUG
    func failNextDayBoundaryForTesting(afterCommit: Bool = false) {
        lifecycleFaultLock.withLock {
            if afterCommit { loseNextDayBoundaryAcknowledgement = true }
            else { failNextDayBoundary = true }
        }
    }
#endif

    public func transitionActual(
        _ transition: M3ActualTransition
    ) throws -> M3ActualTransitionResult {
        let requestData = try Self.encoder.encode(transition)
        return try performMutation(intent: .actual(transition.operationID)) {
            if let receipt = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(
                    format: "operationID == %@",
                    transition.operationID as CVarArg
                )
            ) {
                guard receipt.value(forKey: "requestData") as? Data
                        == requestData,
                      let resultData = receipt.value(forKey: "resultData")
                        as? Data
                else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(
                    M3ActualTransitionResult.self,
                    from: resultData
                )
            }

            let open = try self.fetchActualObjects().filter {
                $0.value(forKey: "endedAt") == nil
            }
            guard open.count <= 1 else {
                throw M3DataRepositoryError.multipleOpenActualIntervals
            }
            let current = open.first
            guard let runtime = try self.fetchOne(
                named: Entity.runtime,
                predicate: nil
            ) else {
                throw M3DataRepositoryError.invalidRuntimeLink
            }
            // The compatibility session document is updated only through the
            // typed M3SessionSnapshotStore, which derives Actual in the same
            // transaction. This lower-level transition seam is for the native
            // M3 path after no compatibility snapshot is present.
            if runtime.value(forKey: "session") as? Data != nil {
                throw M3DataRepositoryError.invalidRuntimeLink
            }
            if let runtimeContext = transition.runtimeContext {
                try self.validateRuntimeContext(
                    runtimeContext,
                    transition: transition,
                    current: current,
                    runtime: runtime
                )
            }
            let endedID: UUID?
            if let current {
                endedID = try self.closeNativeOrPositiveActual(current, at: transition.at)
            } else {
                endedID = nil
            }

            if let start = transition.start {
                guard try self.fetchOne(
                    named: Entity.actual,
                    predicate: NSPredicate(
                        format: "executionID == %@",
                        start.executionID as CVarArg
                    )
                ) == nil else {
                    throw M3DataRepositoryError.duplicateExecutionID
                }
                // A plan occurrence may have several non-overlapping Actual
                // segments after interruption or manual re-entry. Execution
                // identity and the durable operation receipt deduplicate writes;
                // validateActual below still rejects overlapping intervals.
                self.insert(M3ActualInterval(
                    executionID: start.executionID,
                    kind: start.kind,
                    startedAt: transition.at,
                    endedAt: nil,
                    plannedOccurrenceID: start.plannedOccurrenceID,
                    provenanceKind: start.plannedOccurrenceID == nil
                        ? .manual : .selectedDayPlan,
                    reasonCode: "nativeTransition",
                    workdaySnapshot: transition.runtimeContext.map { context in
                        M3WorkdaySnapshot(
                            ruleID: context.coverageRuleID,
                            ruleRevision: context.coverageRuleRevision,
                            localDayKey: context.coverageLocalDayKey,
                            startsAt: context.coverageStartAt,
                            endsAt: context.coverageEndAt,
                            timeZoneIdentifier: context.coverageTimeZoneIdentifier
                        )
                    }
                ))
            }

            try self.latchPlanLocks(at: transition.at)
            runtime.setValue(
                transition.start?.executionID,
                forKey: "activeExecutionID"
            )
            let revision = runtime.value(forKey: "sessionRevision") as? Int64 ?? 0
            runtime.setValue(revision + 1, forKey: "sessionRevision")
            try Self.validateActual(try self.fetchActual())
            let result = M3ActualTransitionResult(
                endedExecutionID: endedID,
                activeExecutionID: transition.start?.executionID
            )
            let receipt = NSEntityDescription.insertNewObject(
                forEntityName: Entity.receipt,
                into: self.context
            )
            receipt.setValue(transition.operationID, forKey: "operationID")
            receipt.setValue(requestData, forKey: "requestData")
            receipt.setValue(
                try Self.encoder.encode(result),
                forKey: "resultData"
            )
            let snapshot = try self.snapshotOnContext()
            if self.nativeComposition?.derivation.batch?.steps.contains(.actual(transition)) == true {
                try self.validateNativeCompositionPrefix(snapshot, through: transition.operationID)
            } else {
            try Self.validateProtectedRestAudit(
                snapshot.actionEvents,
                receipts: snapshot.actionReceipts,
                plannedOccurrences: snapshot.plannedOccurrences,
                actualIntervals: snapshot.actualIntervals,
                runtime: snapshot.runtime,
                retentionState: snapshot.retentionState
            )
            }
            return result
        }
    }

    public func applyRestExtension(
        command: M3RestExtensionCommand
    ) throws -> M3RestExtensionReceipt {
        let requestData = try Self.encoder.encode(command)
        return try performMutation {
            if let receipt = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(
                    format: "operationID == %@",
                    command.operationID as CVarArg
                )
            ) {
                guard receipt.value(forKey: "requestData") as? Data == requestData,
                      let resultData = receipt.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                let result = try Self.decoder.decode(
                    M3RestExtensionReceipt.self,
                    from: resultData
                )
                guard result == command.receipt else {
                    throw M3DataRepositoryError.invalidRestExtension
                }
                return result
            }

            try command.validateShape()
            let snapshot = try self.snapshotOnContext()
            guard let runtime = snapshot.runtime,
                  runtime.session == nil,
                  runtime.onboarding == nil,
                  runtime.activeExecutionID == command.executionID,
                  runtime.configuration.base64EncodedString() == command.configurationToken,
                  let current = snapshot.actualIntervals.first(where: {
                      $0.endedAt == nil
                  }),
                  current.executionID == command.executionID,
                  current.kind == .rest,
                  current.startedAt == command.actualStartedAt,
                  current.plannedOccurrenceID == command.plannedOccurrenceID,
                  current.workdaySnapshot == command.workday,
                  snapshot.lifecycleIntervals.allSatisfy({ $0.endedAt != nil }) else {
                throw M3DataRepositoryError.staleRestExtension
            }

            try Self.validateRestExtensionWorkday(
                command.workday,
                configurationData: runtime.configuration
            )
            let baseEndAt = try Self.restExtensionBaseEnd(
                for: current,
                occurrences: snapshot.plannedOccurrences,
                receipts: snapshot.actionReceipts
            )
            guard baseEndAt == command.baseEndAt else {
                throw M3DataRepositoryError.staleRestExtension
            }
            let progress = try M3RestExtensionLedger.progress(
                for: command.executionID,
                in: snapshot.actionEvents
            )
            guard command.previousOperationID == progress?.lastOperationID,
                  command.previousTotalSeconds == (progress?.totalSeconds ?? 0),
                  command.previousEffectiveEndAt
                    == (progress?.effectiveEndAt ?? baseEndAt),
                  (progress == nil || progress?.baseEndAt == baseEndAt),
                  command.at < (progress?.effectiveEndAt ?? baseEndAt),
                  !snapshot.actionEvents.contains(where: {
                      $0.eventID == command.operationID
                          || $0.idempotencyKey == command.operationID
                  }) else {
                throw M3DataRepositoryError.staleRestExtension
            }

            let event = M3ActionEvent(
                eventID: command.operationID,
                idempotencyKey: command.operationID,
                occurredAt: command.at,
                kind: M3RestExtensionCommand.eventKind,
                payload: requestData
            )
            self.insert(event)
#if DEBUG
            let shouldFail = self.lifecycleFaultLock.withLock { () -> Bool in
                guard self.failNextRestExtension else { return false }
                self.failNextRestExtension = false
                return true
            }
            if shouldFail { throw M3DataRepositoryError.storeUnavailable }
#endif
            let result = command.receipt
            self.insert(M3ActionReceipt(
                operationID: command.operationID,
                requestData: requestData,
                resultData: try Self.encoder.encode(result)
            ))
            try Self.validateSnapshot(self.snapshotOnContext())
            return result
        }
    }

    public func applyLifecycleBoundary(
        command: M3LifecycleBoundaryCommand
    ) throws -> M3LifecycleBoundaryReceipt {
        let requestData = try Self.encoder.encode(command)
        return try performMutation {
            if let receipt = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(format: "operationID == %@", command.operationID as CVarArg)
            ) {
                guard receipt.value(forKey: "requestData") as? Data == requestData,
                      let resultData = receipt.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(M3LifecycleBoundaryReceipt.self, from: resultData)
            }

            try command.validateShape()
            guard command.operationID == command.eventID else {
                throw M3DataRepositoryError.invalidTypedPayload
            }

            let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil)
            guard let runtime,
                  runtime.value(forKey: "session") as? Data == nil,
                  runtime.value(forKey: "onboarding") as? Data == nil,
                  let configurationData = runtime.value(forKey: "configuration") as? Data,
                  configurationData.base64EncodedString() == command.configurationToken else {
                throw M3DataRepositoryError.invalidRuntimeLink
            }
            let revision = Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1)
            guard revision == command.expectedSessionRevision else {
                throw M3DataRepositoryError.staleRuntimeRevision
            }

            let openObjects = try self.fetchActualObjects().filter {
                $0.value(forKey: "endedAt") == nil
            }
            guard openObjects.count <= 1 else {
                throw M3DataRepositoryError.multipleOpenActualIntervals
            }
            let currentActual = try self.fetchActual().first(where: { $0.endedAt == nil })
            guard currentActual?.executionID == command.expectedExecutionID,
                  (runtime.value(forKey: "activeExecutionID") as? UUID) == command.expectedExecutionID else {
                throw M3DataRepositoryError.staleLifecycleBoundary
            }

            let openLifecycleObjects = try self.fetchObjects(named: Entity.lifecycle, predicate: nil).filter {
                $0.value(forKey: "endedAt") == nil
            }
            guard openLifecycleObjects.count <= 1 else {
                throw M3DataRepositoryError.invalidLifecycleInterval
            }
            let openLifecycle = try self.fetchLifecycleIntervals().first(where: { $0.endedAt == nil })
            guard openLifecycle?.intervalID == command.expectedLifecycleIntervalID else {
                throw M3DataRepositoryError.staleLifecycleBoundary
            }

            let events = try self.fetchActionEvents()
            let pending = try M3PendingPayload.current(in: events)
            guard pending == command.pendingTransition.expected else {
                throw M3DataRepositoryError.staleLifecycleBoundary
            }
            let protectedState = try M3ProtectedRestState.current(in: events)
            let protectedWinner: M3ScheduledRestResolution.Winner?
            if let protectedState, protectedState.isUnresolved {
                protectedWinner = try M3ScheduledRestResolution.winner(
                    for: protectedState.generationID,
                    in: events
                )
            } else {
                protectedWinner = nil
            }
            if !command.activeReasons.isEmpty,
               protectedState?.isUnresolved == true,
               protectedWinner == nil {
                guard let protectedTransition = command.protectedRestTransition,
                      protectedTransition.expected == protectedState else {
                    throw M3DataRepositoryError.staleProtectedRestTransition
                }
            }
            if let protectedTransition = command.protectedRestTransition {
                guard protectedTransition.expected == protectedState,
                      !command.activeReasons.isEmpty,
                      protectedWinner == nil else {
                    throw M3DataRepositoryError.staleProtectedRestTransition
                }
            }
            let previousCheckpoint = try M3LifecycleBoundaryCheckpoint.latest(in: events)
            let previousSourceOrders = try M3LifecycleBoundaryCheckpoint.sourceOrders(
                in: events, streamID: command.sourceEventStreamID
            )
            guard previousSourceOrders.allSatisfy({ command.sourceEventOrder > $0 }) else {
                throw M3DataRepositoryError.staleLifecycleBoundary
            }
            if let previousCheckpoint {
                guard command.reading.wallTime >= previousCheckpoint.1.reading.wallTime else {
                    throw M3DataRepositoryError.staleLifecycleBoundary
                }
                if previousCheckpoint.1.eventStreamID == command.eventStreamID {
                    guard command.eventOrder > previousCheckpoint.1.eventOrder else {
                        throw M3DataRepositoryError.staleLifecycleBoundary
                    }
                }
            }
            let protectedStateEventID = command.protectedRestTransition?.eventID
            let generatedIDs = [command.eventID, command.pendingTransition.eventID, protectedStateEventID]
                .compactMap { $0 }
            let existingReceiptIDs = Set(try self.fetchActionReceipts().map(\.operationID))
            guard !events.contains(where: {
                $0.eventID == command.eventID || $0.idempotencyKey == command.eventID
                    || ($0.eventID == protectedStateEventID || $0.idempotencyKey == protectedStateEventID)
            }), Set(generatedIDs).count == generatedIDs.count,
                  Set(generatedIDs).isDisjoint(with: existingReceiptIDs) else {
                throw M3DataRepositoryError.invalidActionEvent
            }

            let configuration: GentleLoopConfiguration
            do {
                configuration = try Self.decoder.decode(GentleLoopConfiguration.self, from: configurationData)
                try configuration.validate()
            } catch {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let at = command.reading.wallTime
            if case let .replace(opening?) = command.actualMutation {
                guard let workday = opening.workdaySnapshot else {
                    throw M3DataRepositoryError.invalidActualInterval
                }
                try Self.validateLifecycleWorkday(workday, at: at, configuration: configuration)
                if let occurrenceID = opening.plannedOccurrenceID {
                    guard let occurrence = try self.fetchPlanned().first(where: { $0.occurrenceID == occurrenceID }),
                          occurrence.dateKey == workday.localDayKey,
                          (opening.kind == .focus && occurrence.kind == .focus)
                            || (opening.kind == .rest && occurrence.kind == .rest),
                          occurrence.startsAt <= at, at < occurrence.endsAt else {
                        throw M3DataRepositoryError.staleLifecycleBoundary
                    }
                } else if opening.kind == .focus || opening.kind == .rest {
                    throw M3DataRepositoryError.invalidActualInterval
                }
                if !command.activeReasons.isEmpty {
                    guard opening.kind == .away,
                          opening.reasonCode.hasPrefix("away."),
                          let payload = opening.evidencePayload,
                          let evidence = try? Self.decoder.decode(M3AwayActualEvidence.self, from: payload),
                          evidence.activeReasons == command.activeReasons,
                          evidence.signalAt == at else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                } else {
                    guard opening.kind == .focus || opening.kind == .rest || opening.kind == .idle else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                }
                guard try self.fetchOne(
                    named: Entity.actual,
                    predicate: NSPredicate(format: "executionID == %@", opening.executionID as CVarArg)
                ) == nil else {
                    throw M3DataRepositoryError.duplicateExecutionID
                }
            }

            var endedExecutionID: UUID?
            var resultingExecutionID = currentActual?.executionID
            if case let .replace(opening) = command.actualMutation {
                if let currentObject = openObjects.first {
                    guard let startedAt = currentObject.value(forKey: "startedAt") as? Date,
                          at > startedAt else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                    currentObject.setValue(at, forKey: "endedAt")
                    endedExecutionID = currentObject.value(forKey: "executionID") as? UUID
                }
                if let opening {
                    self.insert(opening)
                    resultingExecutionID = opening.executionID
                } else {
                    resultingExecutionID = nil
                }
            }

            var resultingLifecycleID = openLifecycle?.intervalID
            if case let .upsert(interval) = command.lifecycleMutation {
                if !command.activeReasons.isEmpty {
                    guard interval.endedAt == nil,
                          (openLifecycle == nil && interval.startedAt == at)
                            || (openLifecycle?.intervalID == interval.intervalID
                                && openLifecycle?.startedAt == interval.startedAt) else {
                        throw M3DataRepositoryError.staleLifecycleBoundary
                    }
                } else {
                    guard let openLifecycle,
                          interval.intervalID == openLifecycle.intervalID,
                          interval.startedAt == openLifecycle.startedAt,
                          interval.endedAt == at else {
                        throw M3DataRepositoryError.staleLifecycleBoundary
                    }
                }
                if let object = openLifecycleObjects.first {
                    guard object.value(forKey: "intervalID") as? UUID == interval.intervalID else {
                        throw M3DataRepositoryError.staleLifecycleBoundary
                    }
                    object.setValue(interval.kind.rawValue, forKey: "kind")
                    object.setValue(interval.endedAt, forKey: "endedAt")
                    object.setValue(interval.reasonCode, forKey: "reasonCode")
                    object.setValue(interval.evidencePayload, forKey: "evidencePayload")
                } else {
                    self.insert(interval)
                }
                resultingLifecycleID = interval.endedAt == nil ? interval.intervalID : nil
            } else if command.activeReasons.isEmpty, openLifecycle != nil {
                throw M3DataRepositoryError.staleLifecycleBoundary
            }
            if !command.activeReasons.isEmpty {
                guard let resultingLifecycleID,
                      let life = try self.fetchLifecycleIntervals().first(where: {
                          $0.intervalID == resultingLifecycleID && $0.endedAt == nil
                      }),
                      let payload = life.evidencePayload,
                      let evidence = try? Self.decoder.decode(M3AwayLifecycleEvidence.self, from: payload),
                      evidence.version == M3AwayLifecycleEvidence.currentVersion,
                      evidence.activeReasons == command.activeReasons else {
                    throw M3DataRepositoryError.invalidLifecycleInterval
                }
                if case .preserve = command.actualMutation,
                   let currentActual, currentActual.kind != .away {
                    throw M3DataRepositoryError.invalidActualInterval
                }
                if case let .replace(opening?) = command.actualMutation,
                   opening.kind == .away {
                    guard let data = opening.evidencePayload,
                          let actualEvidence = try? Self.decoder.decode(M3AwayActualEvidence.self, from: data),
                          actualEvidence.lifecycleIntervalID == resultingLifecycleID else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                }
            }

            if command.pendingTransition.expected != command.pendingTransition.replacement {
                guard let replacement = command.pendingTransition.replacement,
                      let eventID = command.pendingTransition.eventID else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                guard !command.activeReasons.isEmpty,
                      replacement.status == .interruptedByAway,
                      command.pendingTransition.expected?.status == .awaitingDecision,
                      command.pendingTransition.expected?.generationID == replacement.generationID,
                      command.pendingTransition.expected?.occurrenceID == replacement.occurrenceID,
                      replacement.revision == (command.pendingTransition.expected?.revision ?? -2) + 1,
                      replacement.updatedAt == at,
                      !events.contains(where: { $0.eventID == eventID || $0.idempotencyKey == eventID }) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                self.insert(M3ActionEvent(
                    eventID: eventID, idempotencyKey: eventID, occurredAt: at,
                    kind: M3PendingPayload.eventKind,
                    payload: try Self.encoder.encode(replacement)
                ))
            } else if command.pendingTransition.replacement?.status == .awaitingDecision,
                      !command.activeReasons.isEmpty {
                throw M3DataRepositoryError.invalidTypedPayload
            }

            if let protectedTransition = command.protectedRestTransition {
                self.insert(M3ActionEvent(
                    eventID: protectedTransition.eventID,
                    idempotencyKey: protectedTransition.eventID,
                    occurredAt: at,
                    kind: M3ProtectedRestState.eventKind,
                    payload: try Self.encoder.encode(protectedTransition.replacement)
                ))
            }

            let checkpoint = M3LifecycleBoundaryCheckpoint(
                command: command, lifecycleIntervalID: resultingLifecycleID,
                pending: command.pendingTransition.replacement
            )
            self.insert(M3ActionEvent(
                eventID: command.eventID, idempotencyKey: command.eventID,
                occurredAt: at, kind: M3LifecycleBoundaryCheckpoint.eventKind,
                payload: try Self.encoder.encode(checkpoint)
            ))
            runtime.setValue(resultingExecutionID, forKey: "activeExecutionID")
            let nextRevision = revision + 1
            runtime.setValue(Int64(nextRevision), forKey: "sessionRevision")
            let result = M3LifecycleBoundaryReceipt(
                endedExecutionID: endedExecutionID,
                activeExecutionID: resultingExecutionID,
                lifecycleIntervalID: resultingLifecycleID,
                sessionRevision: nextRevision,
                protectedStateEventID: protectedStateEventID,
                protectedGenerationID: command.protectedRestTransition?.replacement.generationID,
                protectedRevision: command.protectedRestTransition?.replacement.revision
            )
            self.insert(M3ActionReceipt(
                operationID: command.operationID,
                requestData: requestData,
                resultData: try Self.encoder.encode(result)
            ))
            try Self.validateSnapshot(self.snapshotOnContext())
#if DEBUG
            let shouldFail = self.lifecycleFaultLock.withLock { () -> Bool in
                guard self.failNextLifecycleBoundary else { return false }
                self.failNextLifecycleBoundary = false
                return true
            }
            if shouldFail { throw M3DataRepositoryError.storeUnavailable }
#endif
            return result
        }
    }

    public func applyAskFirstTransition(
        command: M3AskFirstTransitionCommand
    ) throws -> M3AskFirstTransitionReceipt {
        let requestData = try Self.encoder.encode(command)
        return try performMutation(intent: .ask(command.operationID)) {
            if let receipt = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(format: "operationID == %@", command.operationID as CVarArg)
            ) {
                guard receipt.value(forKey: "requestData") as? Data == requestData,
                      let resultData = receipt.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(M3AskFirstTransitionReceipt.self, from: resultData)
            }

            try command.validateShape()
            guard command.operationID != command.pendingEventID,
                  command.outcomeEventID != command.operationID,
                  command.pendingEventID != command.outcomeEventID else {
                throw M3DataRepositoryError.invalidActionEvent
            }

            let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil)
            guard let runtime,
                  runtime.value(forKey: "session") as? Data == nil,
                  runtime.value(forKey: "onboarding") as? Data == nil,
                  let configurationData = runtime.value(forKey: "configuration") as? Data,
                  configurationData.base64EncodedString() == command.configurationToken else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
            let revision = Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1)
            guard revision == command.expectedSessionRevision else {
                throw M3DataRepositoryError.staleRuntimeRevision
            }

            let openObjects = try self.fetchActualObjects().filter {
                $0.value(forKey: "endedAt") == nil
            }
            guard openObjects.count <= 1 else {
                throw M3DataRepositoryError.multipleOpenActualIntervals
            }
            let actuals = try self.fetchActual()
            let currentActual = actuals.first(where: { $0.endedAt == nil })
            guard currentActual?.executionID == command.expectedExecutionID,
                  (runtime.value(forKey: "activeExecutionID") as? UUID) == command.expectedExecutionID else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
            guard currentActual?.kind != .away,
                  currentActual?.kind != .unavailable,
                  currentActual?.kind != .unknown else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
            let openLifecycle = try self.fetchLifecycleIntervals().first(where: { $0.endedAt == nil })
            guard openLifecycle == nil else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }

            let events = try self.fetchActionEvents()
            let plannedForCommand = try self.fetchPlanned()
            let currentPending = try M3PendingPayload.current(in: events)
            guard currentPending == command.expectedPending else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
            let protectedState = try M3ProtectedRestState.current(in: events)
            if let protectedState,
               protectedState.ownsDelay,
               [command.replacementPending.occurrenceID, command.expectedPending?.occurrenceID]
                    .compactMap({ $0 }).contains(protectedState.occurrenceID) {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            let finalizedOccurrence = try M3ScheduledRestResolution.hasFinalizedDecision(
                for: command.replacementPending.occurrenceID,
                in: events
            )
            let recoveredNativePending: Bool
            if let composition = self.nativeComposition,
               let episode = composition.derivation.receipt.effects.protectedRest?.state.episode,
               composition.priorAudit?.context.isRecoveryEpisode(episode.generationID) == true,
               episode.pendingGenerationID == command.replacementPending.generationID,
               episode.occurrence.occurrenceID == command.replacementPending.occurrenceID {
                recoveredNativePending = true
            } else {
                recoveredNativePending = self.nativeComposition?.priorAudit?.context.permitsRecoveryPending(
                    command.replacementPending.generationID, occurrenceID: command.replacementPending.occurrenceID) == true
            }
            if command.effect == .offer || command.effect == .replaceAdjacentRest || command.effect == .start,
               finalizedOccurrence && !recoveredNativePending {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            let outcomes = try M3AskFirstOutcomeEvent.all(in: events)
            let pendingHistory = try M3PendingPayload.all(in: events)
            let missedRestOutcomeBoundaries = try Self.validateAskFirstMissedRestBatch(
                command: command, occurrences: plannedForCommand, actuals: actuals,
                pendingHistory: pendingHistory, outcomes: outcomes,
                workday: currentActual?.workdaySnapshot
            )
            let replacement = command.replacementPending
            let allowsTrackingEnd = command.effect == .closeAtTrackingEnd
                || command.effect == .expireIdle
            let targetDetails = try self.validateAskFirstPlanBinding(
                replacement, occurrences: plannedForCommand,
                configurationData: configurationData,
                at: command.reading.wallTime,
                allowsTrackingEnd: allowsTrackingEnd
            )
            if let expected = command.expectedPending, let details = expected.askFirst {
                _ = try self.validateAskFirstPlanBinding(
                    expected, occurrences: plannedForCommand,
                    configurationData: configurationData,
                    at: command.effect == .offer && expected.status != .awaitingDecision
                        ? expected.updatedAt : command.reading.wallTime,
                    allowsTrackingEnd: allowsTrackingEnd
                        || (command.effect == .offer && expected.status != .awaitingDecision)
                )
                guard details.initialBoundary <= command.reading.wallTime,
                      command.reading.wallTime >= expected.updatedAt else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
            }
            let generatedEventIDList = [command.pendingEventID]
                + (command.outcomeEventID.map { [$0] } ?? [])
                + (command.additionalOutcomeEventIDs ?? [])
            let generatedEventIDs = Set(generatedEventIDList)
            let existingReceiptIDs = Set(try self.fetchActionReceipts().map(\.operationID))
            guard Set([command.operationID] + generatedEventIDList).count == generatedEventIDList.count + 1,
                  !events.contains(where: {
                      generatedEventIDs.contains($0.eventID)
                          || generatedEventIDs.contains($0.idempotencyKey)
                          || $0.eventID == command.operationID
                          || $0.idempotencyKey == command.operationID
                  }),
                  generatedEventIDs.isDisjoint(with: existingReceiptIDs) else {
                throw M3DataRepositoryError.invalidActionEvent
            }
            switch command.effect {
            case .offer:
                guard !pendingHistory.contains(where: { $0.1.generationID == replacement.generationID }),
                      !outcomes.contains(where: { $0.1.generationID == replacement.generationID }) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .start, .skip, .expireIdle, .replaceAdjacentRest,
                 .closeAtNextFocus, .closeAtTrackingEnd:
                guard let expected = command.expectedPending,
                      !outcomes.contains(where: { $0.1.generationID == expected.generationID }) else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
            case .hide, .finalRetry:
                break
            }

            let configuration: GentleLoopConfiguration
            do {
                configuration = try Self.decoder.decode(GentleLoopConfiguration.self, from: configurationData)
                try configuration.validate()
            } catch {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let at = command.reading.wallTime
            let openKind = currentActual?.kind
            switch command.effect {
            case .offer:
                guard let details = replacement.askFirst,
                      let target = plannedForCommand.first(where: { $0.occurrenceID == replacement.occurrenceID }),
                      target.startsAt <= at, at < target.endsAt else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
                guard recoveredNativePending || !actuals.contains(where: { $0.plannedOccurrenceID == target.occurrenceID }) else {
                    throw M3DataRepositoryError.duplicatePlannedOccurrenceExecution
                }
                let decision = M3AskFirstPolicy.decision(
                    from: openKind, to: target.kind, topology: details.topology
                )
                guard decision == .ask || decision == .confirmSameType else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let continuesFocus = openKind == .focus && target.kind == .rest
                if continuesFocus {
                    guard details.continuingFocusExecutionID == currentActual?.executionID,
                          currentActual?.workdaySnapshot == targetDetails,
                          command.openingActual == nil else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                } else {
                    guard details.continuingFocusExecutionID == nil else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                    if openKind == .idle {
                        guard command.openingActual == nil,
                              currentActual?.workdaySnapshot == targetDetails else {
                            throw M3DataRepositoryError.invalidActualInterval
                        }
                    } else {
                        try self.validateAskFirstIdleOpening(
                            command.openingActual, at: at,
                            expectedWorkday: targetDetails
                        )
                    }
                }
            case .start, .skip, .hide, .finalRetry:
                guard let expected = command.expectedPending,
                      let details = expected.askFirst,
                      details.occurrenceStartsAt <= at,
                      at < details.occurrenceEndsAt else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
                if command.effect == .start {
                    guard let opening = command.openingActual,
                          opening.kind == (details.targetKind == .focus ? .focus : .rest),
                          opening.plannedOccurrenceID == expected.occurrenceID,
                          opening.workdaySnapshot == targetDetails,
                          opening.startedAt == at, opening.endedAt == nil else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                    guard recoveredNativePending || !actuals.contains(where: {
                        $0.plannedOccurrenceID == expected.occurrenceID
                    }) else {
                        throw M3DataRepositoryError.duplicatePlannedOccurrenceExecution
                    }
                } else {
                    guard command.openingActual == nil else {
                        throw M3DataRepositoryError.invalidActualInterval
                    }
                }
                if command.effect == .hide,
                   expected.askFirst?.finalRetryAt != nil,
                   replacement.askFirst?.promptState != .hiddenAfterFinalRetry {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                if command.effect == .finalRetry {
                    let retry = M3AskFirstRetryPolicy.decision(
                        now: at, initialBoundary: details.initialBoundary,
                        occurrenceEnd: details.occurrenceEndsAt, delay: details.retryDelay,
                        pendingIsOpen: expected.status == .awaitingDecision,
                        awayIsActive: false, finalRetryWasDelivered: details.finalRetryAt != nil
                    )
                    guard retry == .deliverFinalRetry else {
                        throw M3DataRepositoryError.staleAskFirstTransition
                    }
                }
            case .expireIdle:
                guard let expected = command.expectedPending,
                      let details = expected.askFirst,
                      details.continuingFocusExecutionID == nil,
                      details.occurrenceEndsAt == at,
                      currentActual?.kind == .idle,
                      command.openingActual == nil else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
            case .replaceAdjacentRest:
                guard let expected = command.expectedPending,
                      let before = expected.askFirst,
                      let after = replacement.askFirst,
                      let priorOccurrence = plannedForCommand.first(where: { $0.occurrenceID == expected.occurrenceID }),
                      let nextOccurrence = plannedForCommand.first(where: { $0.occurrenceID == replacement.occurrenceID }),
                      before.continuingFocusExecutionID == currentActual?.executionID,
                      currentActual?.kind == .focus,
                      currentActual?.workdaySnapshot == targetDetails,
                      priorOccurrence.kind == .rest, nextOccurrence.kind == .rest,
                      priorOccurrence.endsAt == nextOccurrence.startsAt,
                      before.occurrenceEndsAt == priorOccurrence.endsAt,
                      after.occurrenceStartsAt == nextOccurrence.startsAt,
                      priorOccurrence.endsAt <= at,
                      nextOccurrence.startsAt <= at, at < nextOccurrence.endsAt,
                      after.initialBoundary == at,
                      nextOccurrence.dateKey == priorOccurrence.dateKey,
                      command.openingActual == nil else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
            case .closeAtNextFocus:
                guard let expected = command.expectedPending,
                      let details = expected.askFirst,
                      details.continuingFocusExecutionID == currentActual?.executionID,
                      currentActual?.kind == .focus,
                      let currentWorkday = currentActual?.workdaySnapshot,
                      currentWorkday == targetDetails,
                      at < currentWorkday.endsAt,
                      details.occurrenceEndsAt <= at,
                      let opening = command.openingActual,
                      let focus = plannedForCommand.first(where: { $0.occurrenceID == opening.plannedOccurrenceID }),
                      focus.kind == .focus, focus.startsAt <= at, at < focus.endsAt,
                      opening.kind == .focus, opening.startedAt == at,
                      opening.workdaySnapshot == targetDetails,
                      !actuals.contains(where: { $0.plannedOccurrenceID == focus.occurrenceID }) else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
            case .closeAtTrackingEnd:
                guard let expected = command.expectedPending,
                      let details = expected.askFirst,
                      details.continuingFocusExecutionID == currentActual?.executionID,
                      currentActual?.kind == .focus,
                      currentActual?.workdaySnapshot?.endsAt == at,
                      details.occurrenceEndsAt <= at,
                      command.openingActual == nil else {
                    throw M3DataRepositoryError.staleAskFirstTransition
                }
            }

            let shouldCloseCurrent: Bool
            switch command.effect {
            case .offer:
                shouldCloseCurrent = currentActual != nil && command.openingActual != nil
            case .start, .closeAtNextFocus, .closeAtTrackingEnd:
                shouldCloseCurrent = currentActual != nil
            case .skip, .hide, .finalRetry, .expireIdle, .replaceAdjacentRest:
                shouldCloseCurrent = false
            }
            var endedExecutionID: UUID?
            var resultingExecutionID = currentActual?.executionID
            if shouldCloseCurrent {
                guard let currentObject = openObjects.first else {
                    throw M3DataRepositoryError.invalidActualInterval
                }
                endedExecutionID = try self.closeNativeOrPositiveActual(currentObject, at: at)
                resultingExecutionID = nil
            }
            if let opening = command.openingActual {
                guard try self.fetchOne(
                    named: Entity.actual,
                    predicate: NSPredicate(format: "executionID == %@", opening.executionID as CVarArg)
                ) == nil else {
                    throw M3DataRepositoryError.duplicateExecutionID
                }
                self.insert(opening)
                resultingExecutionID = opening.executionID
            }

            let outcomeEventID = command.outcomeEventID
            if let outcomeKind = command.effect.outcomeKind {
                guard let expected = command.expectedPending,
                      let details = expected.askFirst,
                      let outcomeEventID else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let outcome = M3AskFirstOutcomeEvent(
                    generationID: expected.generationID,
                    occurrenceID: expected.occurrenceID,
                    kind: outcomeKind,
                    initialBoundary: details.initialBoundary,
                    resolvedAt: missedRestOutcomeBoundaries.first ?? at,
                    continuingFocusExecutionID: details.continuingFocusExecutionID
                )
                try outcome.validate()
                self.insert(M3ActionEvent(
                    eventID: outcomeEventID, idempotencyKey: outcomeEventID,
                    occurredAt: command.observedAt ?? at, kind: M3AskFirstOutcomeEvent.eventKind,
                    payload: try Self.encoder.encode(outcome)
                ))
                if let missedRestOccurrences = command.observedMissedRestOccurrences {
                    let additionalIDs = command.additionalOutcomeEventIDs ?? []
                    guard additionalIDs.count == missedRestOccurrences.count,
                          missedRestOutcomeBoundaries.count == missedRestOccurrences.count + 1 else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                    for (index, missedRest) in missedRestOccurrences.enumerated() {
                        let missedOutcome = M3AskFirstOutcomeEvent(
                            generationID: missedRest.generationID,
                            occurrenceID: missedRest.occurrenceID,
                            kind: .missedNoResponse,
                            initialBoundary: missedRest.startsAt,
                            resolvedAt: missedRestOutcomeBoundaries[index + 1],
                            continuingFocusExecutionID: details.continuingFocusExecutionID
                        )
                        try missedOutcome.validate()
                        self.insert(M3ActionEvent(
                            eventID: additionalIDs[index], idempotencyKey: additionalIDs[index],
                            occurredAt: command.observedAt ?? at,
                            kind: M3AskFirstOutcomeEvent.eventKind,
                            payload: try Self.encoder.encode(missedOutcome)
                        ))
                    }
                }
            }
            self.insert(M3ActionEvent(
                eventID: command.pendingEventID, idempotencyKey: command.pendingEventID,
                occurredAt: at, kind: M3PendingPayload.eventKind,
                payload: try Self.encoder.encode(replacement)
            ))

            runtime.setValue(resultingExecutionID, forKey: "activeExecutionID")
            let nextRevision = revision + 1
            runtime.setValue(Int64(nextRevision), forKey: "sessionRevision")

            let result = M3AskFirstTransitionReceipt(
                endedExecutionID: endedExecutionID,
                activeExecutionID: resultingExecutionID,
                pendingGenerationID: replacement.generationID,
                pendingRevision: replacement.revision,
                outcomeEventID: outcomeEventID,
                additionalOutcomeEventIDs: command.additionalOutcomeEventIDs,
                sessionRevision: nextRevision
            )
            self.insert(M3ActionReceipt(
                operationID: command.operationID,
                requestData: requestData,
                resultData: try Self.encoder.encode(result)
            ))
            if self.nativeComposition?.derivation.batch != nil {
                try self.validateNativeCompositionPrefix(self.snapshotOnContext(), through: command.operationID)
            } else { try Self.validateSnapshot(self.snapshotOnContext()) }
#if DEBUG
            let shouldFail = self.lifecycleFaultLock.withLock { () -> Bool in
                guard self.failNextAskFirstTransition else { return false }
                self.failNextAskFirstTransition = false
                return true
            }
            if shouldFail { throw M3DataRepositoryError.storeUnavailable }
#endif
            return result
        }
    }

    public func applyProtectedRestTransition(
        command: M3ProtectedRestTransitionCommand
    ) throws -> M3ProtectedRestTransitionReceipt {
        let requestData = try Self.encoder.encode(command)
        return try performMutation {
            if let saved = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(format: "operationID == %@", command.operationID as CVarArg)
            ) {
                guard saved.value(forKey: "requestData") as? Data == requestData,
                      let resultData = saved.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(M3ProtectedRestTransitionReceipt.self, from: resultData)
            }

            try command.validateShape()
            let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil)
            guard let runtime,
                  runtime.value(forKey: "session") as? Data == nil,
                  runtime.value(forKey: "onboarding") as? Data == nil,
                  let configurationData = runtime.value(forKey: "configuration") as? Data,
                  configurationData.base64EncodedString() == command.configurationToken else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            let runtimeRevision = Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? -1)
            guard runtimeRevision == command.expectedSessionRevision else {
                throw M3DataRepositoryError.staleRuntimeRevision
            }

            let openObjects = try self.fetchActualObjects().filter {
                $0.value(forKey: "endedAt") == nil
            }
            guard openObjects.count <= 1 else {
                throw M3DataRepositoryError.multipleOpenActualIntervals
            }
            let actuals = try self.fetchActual()
            let currentActual = actuals.first(where: { $0.endedAt == nil })
            guard currentActual?.executionID == command.expectedExecutionID,
                  (runtime.value(forKey: "activeExecutionID") as? UUID) == command.expectedExecutionID,
                  currentActual?.kind != .away,
                  currentActual?.kind != .unavailable,
                  currentActual?.kind != .unknown else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            guard try self.fetchLifecycleIntervals().allSatisfy({ $0.endedAt != nil }) else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }

            let events = try self.fetchActionEvents()
            let receipts = try self.fetchActionReceipts()
            let occurrences = try self.fetchPlanned()
            let currentPending = try M3PendingPayload.current(in: events)
            guard currentPending == command.expectedPending else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            let currentProtected = try M3ProtectedRestState.current(in: events)
            guard currentProtected == command.expectedProtectedState else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            guard let occurrence = occurrences.first(where: {
                      $0.occurrenceID == command.replacementProtectedState.occurrenceID
                  }), occurrence.kind == .rest,
                  occurrence.planRevision == command.replacementProtectedState.planRevision,
                  occurrence.startsAt == command.replacementProtectedState.occurrenceStartsAt,
                  occurrence.endsAt == command.replacementProtectedState.occurrenceEndsAt else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            let configuration: GentleLoopConfiguration
            do {
                configuration = try Self.decoder.decode(GentleLoopConfiguration.self, from: configurationData)
                try configuration.validate()
            } catch {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            let workday = try Self.validateProtectedRestBinding(
                command.replacementProtectedState,
                occurrence: occurrence,
                configuration: configuration,
                at: command.reading.wallTime
            )
            guard workday == command.replacementProtectedState.workday else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            let decisions = try M3ScheduledRestResolution.winners(in: events)
            let generationWinner = decisions[command.replacementProtectedState.generationID]
            let occurrenceWinner = decisions.values.contains { winner in
                switch winner {
                case let .askFirst(value): value.occurrenceID == occurrence.occurrenceID
                case let .protected(value): value.occurrenceID == occurrence.occurrenceID
                }
            }
            switch command.effect {
            case .beginDelay, .lockSuppression, .releaseToAsk:
                guard generationWinner == nil, !occurrenceWinner else {
                    throw M3DataRepositoryError.staleProtectedRestTransition
                }
            case .startRest, .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
                guard generationWinner == nil, !occurrenceWinner else {
                    throw M3DataRepositoryError.staleProtectedRestTransition
                }
            }

            try Self.validateProtectedRestEffect(
                command,
                expectedProtectedState: currentProtected,
                currentPending: currentPending,
                actualContext: .live(currentActual),
                actuals: actuals,
                occurrences: occurrences,
                occurrence: occurrence,
                workday: workday
            )

            let generatedEventIDs = [command.stateEventID]
                + (command.pendingEventID.map { [$0] } ?? [])
                + (command.outcomeEventID.map { [$0] } ?? [])
            let allGeneratedIDs = Set(generatedEventIDs + [command.operationID])
            let existingReceiptIDs = Set(receipts.map(\.operationID))
            guard allGeneratedIDs.count == generatedEventIDs.count + 1,
                  !events.contains(where: {
                      allGeneratedIDs.contains($0.eventID) || allGeneratedIDs.contains($0.idempotencyKey)
                  }),
                  allGeneratedIDs.isDisjoint(with: existingReceiptIDs) else {
                throw M3DataRepositoryError.invalidActionEvent
            }

            let at = command.reading.wallTime
            let replacesActual: Bool
            switch command.effect {
            case .startRest, .suppressAtNextFocus, .suppressAtTrackingEnd:
                replacesActual = true
            case .beginDelay, .lockSuppression, .releaseToAsk, .suppressAtIdleExpiry:
                replacesActual = false
            }
            var endedExecutionID: UUID?
            var resultingExecutionID = currentActual?.executionID
            if replacesActual, let currentObject = openObjects.first {
                guard let startedAt = currentObject.value(forKey: "startedAt") as? Date,
                      at > startedAt else {
                    throw M3DataRepositoryError.invalidActualInterval
                }
                currentObject.setValue(at, forKey: "endedAt")
                endedExecutionID = currentObject.value(forKey: "executionID") as? UUID
                resultingExecutionID = nil
            }
            if let opening = command.openingActual {
                guard try self.fetchOne(
                    named: Entity.actual,
                    predicate: NSPredicate(format: "executionID == %@", opening.executionID as CVarArg)
                ) == nil else {
                    throw M3DataRepositoryError.duplicateExecutionID
                }
                self.insert(opening)
                resultingExecutionID = opening.executionID
            }

            let state = command.replacementProtectedState
            self.insert(M3ActionEvent(
                eventID: command.stateEventID, idempotencyKey: command.stateEventID,
                occurredAt: at, kind: M3ProtectedRestState.eventKind,
                payload: try Self.encoder.encode(state)
            ))
            if let pendingTransition = command.pendingTransition,
               let pendingEventID = command.pendingEventID,
               let replacement = pendingTransition.replacement {
                self.insert(M3ActionEvent(
                    eventID: pendingEventID, idempotencyKey: pendingEventID,
                    occurredAt: at, kind: M3PendingPayload.eventKind,
                    payload: try Self.encoder.encode(replacement)
                ))
            }

            if let outcomeEventID = command.outcomeEventID {
                let kind: M3ProtectedRestOutcomeKind
                let source: M3ProtectedRestStartSource?
                let startedExecutionID: UUID?
                switch command.effect {
                case let .startRest(startSource):
                    kind = .started
                    source = startSource
                    startedExecutionID = command.openingActual?.executionID
                case .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
                    kind = .suppressedByProtectedApp
                    source = nil
                    startedExecutionID = nil
                case .beginDelay, .lockSuppression, .releaseToAsk:
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let event = M3ProtectedRestOutcomeEvent(
                    generationID: state.generationID,
                    occurrenceID: state.occurrenceID,
                    planRevision: state.planRevision,
                    occurrenceStartsAt: state.occurrenceStartsAt,
                    occurrenceEndsAt: state.occurrenceEndsAt,
                    originExecutionID: state.originExecutionID,
                    originKind: state.originKind,
                    workday: state.workday,
                    kind: kind,
                    resolvedAt: at,
                    startSource: source,
                    startedExecutionID: startedExecutionID
                )
                try event.validate()
                self.insert(M3ActionEvent(
                    eventID: outcomeEventID, idempotencyKey: outcomeEventID,
                    occurredAt: command.observedAt ?? at,
                    kind: M3ProtectedRestOutcomeEvent.eventKind,
                    payload: try Self.encoder.encode(event)
                ))
            }

            runtime.setValue(resultingExecutionID, forKey: "activeExecutionID")
            let nextRevision = runtimeRevision + 1
            runtime.setValue(Int64(nextRevision), forKey: "sessionRevision")
            let pendingEventID = command.pendingEventID
            let pendingRevision = command.pendingTransition?.replacement?.revision
            let result = M3ProtectedRestTransitionReceipt(
                endedExecutionID: endedExecutionID,
                activeExecutionID: resultingExecutionID,
                sessionRevision: nextRevision,
                generationID: state.generationID,
                protectedRevision: state.revision,
                protectedStateEventID: command.stateEventID,
                pendingEventID: pendingEventID,
                pendingRevision: pendingRevision,
                outcomeEventID: command.outcomeEventID
            )
            self.insert(M3ActionReceipt(
                operationID: command.operationID,
                requestData: requestData,
                resultData: try Self.encoder.encode(result)
            ))
            try Self.validateSnapshot(self.snapshotOnContext())
#if DEBUG
            let shouldFail = self.lifecycleFaultLock.withLock { () -> Bool in
                guard self.failNextProtectedRestTransition else { return false }
                self.failNextProtectedRestTransition = false
                return true
            }
            if shouldFail { throw M3DataRepositoryError.storeUnavailable }
#endif
            return result
        }
    }

#if DEBUG
    func failNextProtectedRestTransitionForTesting() {
        lifecycleFaultLock.withLock { failNextProtectedRestTransition = true }
    }
#endif

    private static func validateProtectedRestBinding(
        _ state: M3ProtectedRestState,
        occurrence: M3PlannedOccurrence,
        configuration: GentleLoopConfiguration,
        at date: Date
    ) throws -> M3WorkdaySnapshot {
        guard occurrence.kind == .rest,
              occurrence.occurrenceID == state.occurrenceID,
              occurrence.planRevision == state.planRevision,
              occurrence.startsAt == state.occurrenceStartsAt,
              occurrence.endsAt == state.occurrenceEndsAt,
              let day = SelectedDayPlanDate(iso8601Date: occurrence.dateKey),
              let zone = TimeZone(identifier: occurrence.anchorTimeZoneIdentifier),
              let window = try configuration.workWindow(on: day, fallbackTimeZone: zone),
              window.localDayKey == occurrence.dateKey,
              window.timeZoneIdentifier == occurrence.anchorTimeZoneIdentifier,
              occurrence.startsAt >= window.startAt,
              occurrence.endsAt <= window.endAt else {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }
        let workday = M3WorkdaySnapshot(
            ruleID: window.ruleID,
            ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey,
            startsAt: window.startAt,
            endsAt: window.endAt,
            timeZoneIdentifier: window.timeZoneIdentifier
        )
        let validationDate = date == window.endAt ? date.addingTimeInterval(-0.001) : date
        try Self.validateLifecycleWorkday(workday, at: validationDate, configuration: configuration)
        return workday
    }

    private static func validateProtectedRestStateChain(
        expected: M3ProtectedRestState?,
        replacement: M3ProtectedRestState,
        effect: M3ProtectedRestTransitionEffect,
        pending: M3PendingPayload?,
        occurrence: M3PlannedOccurrence
    ) throws {
        func sameDecision(_ lhs: M3ProtectedRestState, _ rhs: M3ProtectedRestState) -> Bool {
            lhs.generationID == rhs.generationID
                && lhs.occurrenceID == rhs.occurrenceID
                && lhs.planRevision == rhs.planRevision
                && lhs.occurrenceStartsAt == rhs.occurrenceStartsAt
                && lhs.occurrenceEndsAt == rhs.occurrenceEndsAt
                && lhs.workday == rhs.workday
                && lhs.originExecutionID == rhs.originExecutionID
                && lhs.originKind == rhs.originKind
                && lhs.strategy == rhs.strategy
                && lhs.firstDelayedAt == rhs.firstDelayedAt
        }
        guard occurrence.kind == .rest,
              replacement.occurrenceID == occurrence.occurrenceID else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        switch effect {
        case .beginDelay:
            if let expected {
                if expected.generationID == replacement.generationID {
                    guard expected.phase == .releasedToAsk,
                          sameDecision(expected, replacement) else {
                        throw M3DataRepositoryError.staleProtectedRestTransition
                    }
                } else {
                    guard expected.phase == .resolved || expected.phase == .interruptedByAway,
                          replacement.firstDelayedAt == replacement.updatedAt else {
                        throw M3DataRepositoryError.staleProtectedRestTransition
                    }
                }
            } else if replacement.revision != 0 || replacement.firstDelayedAt != replacement.updatedAt {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            if let pending, pending.status == .awaitingDecision {
                guard pending.generationID == replacement.generationID,
                      pending.occurrenceID == occurrence.occurrenceID,
                      pending.askFirst?.targetKind == .rest,
                      pending.askFirst?.planRevision == occurrence.planRevision,
                      pending.askFirst?.occurrenceStartsAt == occurrence.startsAt,
                      pending.askFirst?.occurrenceEndsAt == occurrence.endsAt,
                      pending.askFirst?.continuingFocusExecutionID == (replacement.originKind == .focus
                        ? replacement.originExecutionID : nil),
                      case let .askFirst(topology, retryDelay) = replacement.strategy,
                      pending.askFirst?.topology == topology,
                      pending.askFirst?.retryDelay == retryDelay else {
                    throw M3DataRepositoryError.staleProtectedRestTransition
                }
            }
        case .lockSuppression:
            guard let expected, expected.phase == .delayed,
                  sameDecision(expected, replacement), replacement.phase == .suppressionLocked else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        case .releaseToAsk:
            guard let expected, expected.phase == .delayed,
                  sameDecision(expected, replacement), replacement.phase == .releasedToAsk,
                  case .askFirst = replacement.strategy else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        case .startRest, .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
            guard let expected, expected.isUnresolved,
                  sameDecision(expected, replacement), replacement.phase == .resolved else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        }
    }

    private static func validateProtectedPendingTransition(
        _ command: M3ProtectedRestTransitionCommand,
        currentPending: M3PendingPayload?,
        occurrence: M3PlannedOccurrence
    ) throws {
        func validateUnchangedPending() throws {
            guard command.pendingEventID == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            switch command.effect {
            case .beginDelay:
                if let pending = currentPending, pending.status == .awaitingDecision {
                    guard pending.generationID == command.replacementProtectedState.generationID,
                          pending.occurrenceID == occurrence.occurrenceID,
                          let details = pending.askFirst,
                          details.targetKind == .rest,
                          details.planRevision == occurrence.planRevision,
                          details.occurrenceStartsAt == occurrence.startsAt,
                          details.occurrenceEndsAt == occurrence.endsAt,
                          details.continuingFocusExecutionID == (command.replacementProtectedState.originKind == .focus
                            ? command.replacementProtectedState.originExecutionID : nil),
                          case let .askFirst(topology, retryDelay) = command.replacementProtectedState.strategy,
                          details.topology == topology,
                          details.retryDelay == retryDelay else {
                        throw M3DataRepositoryError.staleProtectedRestTransition
                    }
                    guard details.promptState != .visible else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                }
            case .lockSuppression:
                break
            case .releaseToAsk:
                guard let currentPending, currentPending.status == .awaitingDecision,
                      currentPending.generationID == command.replacementProtectedState.generationID,
                      currentPending.occurrenceID == occurrence.occurrenceID,
                      case let .askFirst(topology, retryDelay) = command.replacementProtectedState.strategy,
                      let details = currentPending.askFirst,
                      details.topology == topology,
                      details.targetKind == .rest,
                      details.planRevision == occurrence.planRevision,
                      details.occurrenceStartsAt == occurrence.startsAt,
                      details.occurrenceEndsAt == occurrence.endsAt,
                      details.retryDelay == retryDelay,
                      details.continuingFocusExecutionID == (command.replacementProtectedState.originKind == .focus
                        ? command.replacementProtectedState.originExecutionID : nil) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .startRest, .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
                if let currentPending, currentPending.status == .awaitingDecision {
                    guard currentPending.generationID == command.replacementProtectedState.generationID,
                          currentPending.occurrenceID == occurrence.occurrenceID else {
                        throw M3DataRepositoryError.staleProtectedRestTransition
                    }
                    // Any actionable Pending must be closed in the same transaction.
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
        }

        guard command.expectedPending == currentPending else {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }
        if let transition = command.pendingTransition {
            guard transition.expected == currentPending else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            if transition.expected == transition.replacement {
                guard transition.eventID == nil, command.pendingEventID == nil else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try validateUnchangedPending()
                return
            }
            guard let replacement = transition.replacement,
                  let eventID = transition.eventID,
                  command.pendingEventID == eventID,
                  replacement.revision == (currentPending?.revision ?? -1) + 1,
                  replacement.occurrenceID == occurrence.occurrenceID,
                  replacement.updatedAt == command.reading.wallTime else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            switch command.effect {
            case .beginDelay:
                guard let currentPending, currentPending.status == .awaitingDecision,
                      let before = currentPending.askFirst, let after = replacement.askFirst,
                      replacement.status == .awaitingDecision,
                      replacement.generationID == currentPending.generationID,
                      replacement.createdAt == currentPending.createdAt,
                      before.topology == after.topology,
                      before.targetKind == after.targetKind,
                      before.planRevision == after.planRevision,
                      before.occurrenceStartsAt == after.occurrenceStartsAt,
                      before.occurrenceEndsAt == after.occurrenceEndsAt,
                      before.initialBoundary == after.initialBoundary,
                      before.retryDelay == after.retryDelay,
                      before.finalRetryAt == after.finalRetryAt,
                      before.continuingFocusExecutionID == after.continuingFocusExecutionID,
                      before.promptState != after.promptState,
                      after.promptState == (before.finalRetryAt == nil
                        ? .hiddenUntilFinalRetry : .hiddenAfterFinalRetry) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .releaseToAsk:
                guard case let .askFirst(topology, retryDelay) = command.replacementProtectedState.strategy,
                      currentPending?.status != .awaitingDecision,
                      replacement.status == .awaitingDecision,
                      replacement.generationID == command.replacementProtectedState.generationID,
                      replacement.occurrenceID == occurrence.occurrenceID,
                      replacement.createdAt == command.reading.wallTime,
                      replacement.askFirst?.topology == topology,
                      replacement.askFirst?.targetKind == .rest,
                      replacement.askFirst?.planRevision == occurrence.planRevision,
                      replacement.askFirst?.occurrenceStartsAt == occurrence.startsAt,
                      replacement.askFirst?.occurrenceEndsAt == occurrence.endsAt,
                      replacement.askFirst?.initialBoundary == command.reading.wallTime,
                      replacement.askFirst?.retryDelay == retryDelay,
                      replacement.askFirst?.finalRetryAt == nil,
                      replacement.askFirst?.promptState == .visible,
                      replacement.askFirst?.continuingFocusExecutionID == (command.replacementProtectedState.originKind == .focus
                        ? command.replacementProtectedState.originExecutionID : nil) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .lockSuppression:
                throw M3DataRepositoryError.invalidProtectedRestTransition
            case .startRest, .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
                guard let currentPending, currentPending.status == .awaitingDecision,
                      let details = currentPending.askFirst,
                      replacement.status == .closed,
                      replacement.generationID == currentPending.generationID,
                      replacement.askFirst == details,
                      replacement.createdAt == currentPending.createdAt else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
            return
        }
        try validateUnchangedPending()
    }

    private static func validateProtectedActualEffect(
        _ command: M3ProtectedRestTransitionCommand,
        currentActual: M3ActualInterval?,
        actuals: [M3ActualInterval],
        occurrences: [M3PlannedOccurrence],
        workday: M3WorkdaySnapshot
    ) throws {
        let state = command.replacementProtectedState
        let at = command.reading.wallTime
        func requireOrigin() throws {
            guard let currentActual,
                  command.expectedExecutionID == state.originExecutionID,
                  currentActual.executionID == state.originExecutionID,
                  currentActual.kind == state.originKind,
                  currentActual.workdaySnapshot == workday else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        }
        switch command.effect {
        case .beginDelay, .lockSuppression, .releaseToAsk:
            try requireOrigin()
            guard command.openingActual == nil,
                  !actuals.contains(where: { $0.plannedOccurrenceID == state.occurrenceID }) else {
                throw M3DataRepositoryError.invalidActualInterval
            }
        case let .startRest(source):
            try requireOrigin()
            guard state.occurrenceStartsAt <= at, at < state.occurrenceEndsAt,
                  !actuals.contains(where: { $0.plannedOccurrenceID == state.occurrenceID }),
                  let opening = command.openingActual,
                  opening.kind == .rest,
                  opening.plannedOccurrenceID == state.occurrenceID,
                  opening.startedAt == at,
                  opening.endedAt == nil,
                  opening.workdaySnapshot == workday,
                  opening.reasonCode == (source == .autoAfterStableClear
                    ? "m3.protectedRest.autoStart" : "m3.protectedRest.restNow") else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        case .suppressAtIdleExpiry:
            try requireOrigin()
            guard state.originKind == .idle,
                  at == state.occurrenceEndsAt,
                  at < workday.endsAt,
                  command.openingActual == nil else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        case .suppressAtNextFocus:
            try requireOrigin()
            guard state.originKind == .focus,
                  at >= state.occurrenceEndsAt,
                  at < workday.endsAt,
                  let opening = command.openingActual,
                  opening.kind == .focus,
                  opening.startedAt == at,
                  opening.endedAt == nil,
                  opening.workdaySnapshot == workday,
                  let focusID = opening.plannedOccurrenceID,
                  let focus = occurrences.first(where: { $0.occurrenceID == focusID }),
                  focus.kind == .focus,
                  focus.dateKey == state.workday.localDayKey,
                  focus.startsAt >= state.occurrenceEndsAt,
                  focus.startsAt <= at, at < focus.endsAt,
                  !actuals.contains(where: { $0.plannedOccurrenceID == focusID }) else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        case .suppressAtTrackingEnd:
            try requireOrigin()
            guard at == workday.endsAt,
                  state.occurrenceEndsAt <= at,
                  command.openingActual == nil else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
        }
    }

    private enum ProtectedRestActualValidationContext {
        case live(M3ActualInterval?)
        case history(ProtectedRestActualReceiptOrdering, retainedAbsentExecutionIDs: Set<UUID>)
    }

    private enum ProtectedRestActualOpeningRelation {
        case prestate
        case future
        case ambiguous
    }

    private struct ProtectedRestActualBoundaryEvidence {
        let at: Date
        let sessionRevision: Int?
        let actualIdentity: M3ActualInterval?
    }

    private struct ProtectedRestActualIntervalEvidence {
        var opening: ProtectedRestActualBoundaryEvidence?
        var closing: ProtectedRestActualBoundaryEvidence?
    }

    /// Receipt-derived session ordering for Actual rows. Typed receipts carry
    /// the runtime revision that makes equal wall-clock boundaries orderable.
    /// Legacy Actual receipts do not, so equal-time cases stay ambiguous.
    private struct ProtectedRestActualReceiptOrdering {
        private var intervals: [UUID: ProtectedRestActualIntervalEvidence] = [:]
        private var sessionRevisionOwners: [Int: UUID] = [:]
        private var protectedStateCommitRevisions: [UUID: Int] = [:]

        mutating func recordTransaction(
            operationID: UUID,
            expectedRevision: Int,
            commitRevision: Int,
            protectedStateEventID: UUID? = nil
        ) throws {
            guard expectedRevision >= 0, expectedRevision < Int.max,
                  commitRevision == expectedRevision + 1,
                  sessionRevisionOwners[commitRevision] == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            if let protectedStateEventID {
                guard protectedStateCommitRevisions[protectedStateEventID] == nil else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                protectedStateCommitRevisions[protectedStateEventID] = commitRevision
            }
            sessionRevisionOwners[commitRevision] = operationID
        }

        func commitRevision(forProtectedStateEvent eventID: UUID) -> Int? {
            protectedStateCommitRevisions[eventID]
        }

        /// Retention removes rows, while opening receipts retain their immutable
        /// identity. Reuse that evidence with the receipt-owned closing boundary.
        /// A legacy seeded origin has no opening receipt and is handled separately.
        func actualsIncludingRetainedOpeningEvidence(
            _ actuals: [M3ActualInterval],
            retainedAbsentExecutionIDs: Set<UUID>
        ) throws -> [M3ActualInterval] {
            var result = actuals
            for executionID in retainedAbsentExecutionIDs {
                guard let evidence = intervals[executionID],
                      let opening = evidence.opening?.actualIdentity,
                      let closing = evidence.closing else { continue }
                let retained = M3ActualInterval(
                    executionID: opening.executionID,
                    kind: opening.kind,
                    startedAt: opening.startedAt,
                    endedAt: closing.at,
                    plannedOccurrenceID: opening.plannedOccurrenceID,
                    provenanceKind: opening.provenanceKind,
                    provenancePayload: opening.provenancePayload,
                    reasonCode: opening.reasonCode,
                    evidencePayload: opening.evidencePayload,
                    workdaySnapshot: opening.workdaySnapshot
                )
                try CoreDataM3DataRepository.validateActual([retained])
                result.append(retained)
            }
            return result
        }

        func retainedSeedWasOpenAtCommand(
            executionID: UUID,
            at commandAt: Date,
            expectedSessionRevision: Int,
            afterCommit: Bool
        ) -> Bool {
            guard expectedSessionRevision < Int.max,
                  let evidence = intervals[executionID],
                  evidence.opening == nil,
                  let closing = evidence.closing,
                  closing.at >= commandAt else { return false }
            if let sessionRevision = closing.sessionRevision {
                return sessionRevision > expectedSessionRevision + (afterCommit ? 1 : 0)
            }
            return closing.at > commandAt
        }

        mutating func recordOpening(
            executionID: UUID?, at: Date, sessionRevision: Int?,
            actualIdentity: M3ActualInterval? = nil, operationID: UUID? = nil
        ) throws {
            guard let executionID else { return }
            guard at.timeIntervalSinceReferenceDate.isFinite,
                  sessionRevision.map({ $0 >= 0 }) ?? true else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            var evidence = intervals[executionID] ?? ProtectedRestActualIntervalEvidence(
                opening: nil, closing: nil
            )
            guard evidence.opening == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            evidence.opening = ProtectedRestActualBoundaryEvidence(
                at: at, sessionRevision: sessionRevision, actualIdentity: actualIdentity
            )
            intervals[executionID] = evidence
        }

        mutating func recordClosing(
            executionID: UUID?, at: Date, sessionRevision: Int?, operationID: UUID? = nil
        ) throws {
            guard let executionID else { return }
            guard at.timeIntervalSinceReferenceDate.isFinite,
                  sessionRevision.map({ $0 >= 0 }) ?? true else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            var evidence = intervals[executionID] ?? ProtectedRestActualIntervalEvidence(
                opening: nil, closing: nil
            )
            guard evidence.closing == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            evidence.closing = ProtectedRestActualBoundaryEvidence(
                at: at, sessionRevision: sessionRevision, actualIdentity: nil
            )
            intervals[executionID] = evidence
        }

        func validateAgainst(
            _ actuals: [M3ActualInterval],
            retentionState: M3RetentionState?
        ) throws -> Set<UUID> {
            let actualsByID = Dictionary(grouping: actuals, by: \.executionID)
            guard actualsByID.values.allSatisfy({ $0.count == 1 }) else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            let cutoff = retentionState?.historyClearedBefore
            var retainedAbsentExecutionIDs = Set<UUID>()
            for (executionID, evidence) in intervals {
                if let opening = evidence.opening, let closing = evidence.closing {
                    guard opening.at < closing.at else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                    if let openingRevision = opening.sessionRevision,
                       let closingRevision = closing.sessionRevision,
                       openingRevision >= closingRevision {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                }
                guard let actual = actualsByID[executionID]?.first else {
                    guard let cutoff,
                          let closing = evidence.closing,
                          closing.at <= cutoff,
                          evidence.opening.map({ $0.at <= cutoff }) ?? true else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                    retainedAbsentExecutionIDs.insert(executionID)
                    continue
                }
                guard evidence.opening.map({ opening in
                          opening.at == actual.startedAt
                              && (opening.actualIdentity.map {
                                  CoreDataM3DataRepository.sameActualIdentity(actual, $0)
                              } ?? true)
                      }) ?? true,
                      evidence.closing.map({ actual.endedAt == $0.at }) ?? true,
                      evidence.closing == nil || actual.endedAt != nil else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
            return retainedAbsentExecutionIDs
        }

        func openingRelation(
            for actual: M3ActualInterval,
            at commandAt: Date,
            expectedSessionRevision: Int
        ) -> ProtectedRestActualOpeningRelation {
            guard actual.startedAt <= commandAt else { return .future }
            guard let opening = intervals[actual.executionID]?.opening else {
                return actual.startedAt < commandAt ? .prestate : .ambiguous
            }
            guard opening.at == actual.startedAt, opening.at <= commandAt else { return .ambiguous }
            if let sessionRevision = opening.sessionRevision {
                return sessionRevision <= expectedSessionRevision ? .prestate : .future
            }
            return opening.at < commandAt ? .prestate : .ambiguous
        }

        func wasOpenAtCommand(
            _ actual: M3ActualInterval,
            at commandAt: Date,
            expectedSessionRevision: Int
        ) -> Bool {
            guard openingRelation(
                for: actual, at: commandAt, expectedSessionRevision: expectedSessionRevision
            ) == .prestate else { return false }
            if let closing = intervals[actual.executionID]?.closing {
                guard actual.endedAt == closing.at, closing.at >= commandAt else { return false }
                if let sessionRevision = closing.sessionRevision {
                    return sessionRevision > expectedSessionRevision
                }
                return closing.at > commandAt
            }
            return actual.endedAt == nil
        }

        func wasClosedByProtectedCommand(
            executionID: UUID,
            at commandAt: Date,
            expectedSessionRevision: Int,
            operationID: UUID
        ) -> Bool {
            guard expectedSessionRevision < Int.max,
                  let closing = intervals[executionID]?.closing else { return false }
            return closing.at == commandAt
                && closing.sessionRevision == expectedSessionRevision + 1
                && sessionRevisionOwners[expectedSessionRevision + 1] == operationID
        }

        func wasOpenedByProtectedCommand(
            _ actual: M3ActualInterval,
            at commandAt: Date,
            expectedSessionRevision: Int,
            operationID: UUID
        ) -> Bool {
            guard expectedSessionRevision < Int.max,
                  actual.startedAt == commandAt,
                  let opening = intervals[actual.executionID]?.opening else { return false }
            return opening.at == commandAt
                && opening.sessionRevision == expectedSessionRevision + 1
                && sessionRevisionOwners[expectedSessionRevision + 1] == operationID
        }

        func preservedOriginRemainsOpenAfterProtectedCommand(
            _ actual: M3ActualInterval,
            at commandAt: Date,
            expectedSessionRevision: Int
        ) -> Bool {
            guard expectedSessionRevision < Int.max,
                  openingRelation(
                    for: actual, at: commandAt, expectedSessionRevision: expectedSessionRevision
                  ) == .prestate else { return false }
            if let closing = intervals[actual.executionID]?.closing {
                guard actual.endedAt == closing.at, closing.at >= commandAt else { return false }
                if let sessionRevision = closing.sessionRevision {
                    return sessionRevision > expectedSessionRevision + 1
                }
                return closing.at > commandAt
            }
            return actual.endedAt == nil
        }

        func remainedOpenAfterProtectedCommand(
            _ actual: M3ActualInterval,
            at commandAt: Date,
            expectedSessionRevision: Int,
            operationID: UUID
        ) -> Bool {
            guard expectedSessionRevision < Int.max,
                  wasOpenedByProtectedCommand(
                    actual, at: commandAt, expectedSessionRevision: expectedSessionRevision,
                    operationID: operationID
                  ) else { return false }
            if let closing = intervals[actual.executionID]?.closing {
                guard actual.endedAt == closing.at, closing.at > commandAt else { return false }
                if let sessionRevision = closing.sessionRevision {
                    return sessionRevision > expectedSessionRevision + 1
                }
                return closing.at > commandAt
            }
            return actual.endedAt == nil
        }
    }

    private static func validateProtectedRestEffect(
        _ command: M3ProtectedRestTransitionCommand,
        expectedProtectedState: M3ProtectedRestState?,
        currentPending: M3PendingPayload?,
        actualContext: ProtectedRestActualValidationContext,
        actuals: [M3ActualInterval],
        occurrences: [M3PlannedOccurrence],
        occurrence: M3PlannedOccurrence,
        workday: M3WorkdaySnapshot
    ) throws {
        try validateProtectedRestStateAndPendingEffect(
            command,
            expectedProtectedState: expectedProtectedState,
            currentPending: currentPending,
            occurrence: occurrence
        )
        switch actualContext {
        case let .live(currentActual):
            try validateProtectedActualEffect(
                command, currentActual: currentActual, actuals: actuals,
                occurrences: occurrences, workday: workday
            )
        case let .history(actualOrdering, retainedAbsentExecutionIDs):
            try validateProtectedActualHistoryEffect(
                command, actuals: actuals, actualOrdering: actualOrdering,
                retainedAbsentExecutionIDs: retainedAbsentExecutionIDs,
                occurrences: occurrences, workday: workday
            )
        }
    }

    private static func validateProtectedRestStateAndPendingEffect(
        _ command: M3ProtectedRestTransitionCommand,
        expectedProtectedState: M3ProtectedRestState?,
        currentPending: M3PendingPayload?,
        occurrence: M3PlannedOccurrence
    ) throws {
        try validateProtectedRestStateChain(
            expected: expectedProtectedState,
            replacement: command.replacementProtectedState,
            effect: command.effect,
            pending: currentPending,
            occurrence: occurrence
        )
        try validateProtectedPendingTransition(command, currentPending: currentPending, occurrence: occurrence)
    }

    private static func validateProtectedActualHistoryEffect(
        _ command: M3ProtectedRestTransitionCommand,
        actuals: [M3ActualInterval],
        actualOrdering: ProtectedRestActualReceiptOrdering,
        retainedAbsentExecutionIDs: Set<UUID>,
        occurrences: [M3PlannedOccurrence],
        workday: M3WorkdaySnapshot
    ) throws {
        let state = command.replacementProtectedState
        let at = command.reading.wallTime
        let expectedSessionRevision = command.expectedSessionRevision
        guard command.expectedExecutionID == state.originExecutionID,
              state.firstDelayedAt <= at else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        let historicalActuals = try actualOrdering.actualsIncludingRetainedOpeningEvidence(
            actuals, retainedAbsentExecutionIDs: retainedAbsentExecutionIDs
        )
        let origins = historicalActuals.filter { $0.executionID == state.originExecutionID }
        let origin = origins.first
        if let origin {
            guard origins.count == 1,
                  origin.kind == state.originKind,
                  origin.workdaySnapshot == workday,
                  origin.startedAt <= state.firstDelayedAt,
                  actualOrdering.wasOpenAtCommand(
                    origin, at: at, expectedSessionRevision: expectedSessionRevision
                  ) else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        } else {
            // A pruned legacy seed has no opening payload to recover its row
            // fields. Its retained closing receipt must still prove pre-state
            // ordering, and each effect below verifies the required close owner.
            guard retainedAbsentExecutionIDs.contains(state.originExecutionID),
                  actualOrdering.retainedSeedWasOpenAtCommand(
                    executionID: state.originExecutionID, at: at,
                    expectedSessionRevision: expectedSessionRevision, afterCommit: false
                  ) else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
        func requireOriginClosedByCommand() throws {
            guard actualOrdering.wasClosedByProtectedCommand(
                executionID: state.originExecutionID, at: at,
                expectedSessionRevision: expectedSessionRevision, operationID: command.operationID
            ), origin.map({ at > $0.startedAt }) ?? true else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
        func requireOriginRemainsOpenAfterCommand() throws {
            let remainsOpen: Bool
            if let origin {
                remainsOpen = actualOrdering.preservedOriginRemainsOpenAfterProtectedCommand(
                    origin, at: at, expectedSessionRevision: expectedSessionRevision
                )
            } else {
                remainsOpen = actualOrdering.retainedSeedWasOpenAtCommand(
                    executionID: state.originExecutionID, at: at,
                    expectedSessionRevision: expectedSessionRevision, afterCommit: true
                )
            }
            guard remainsOpen else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
        func requireNoPriorPlannedActual(_ occurrenceID: UUID) throws {
            for actual in historicalActuals where actual.plannedOccurrenceID == occurrenceID {
                guard actualOrdering.openingRelation(
                    for: actual, at: at, expectedSessionRevision: expectedSessionRevision
                ) == .future else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
        }
        func requireHistoricalOpening(_ expected: M3ActualInterval) throws {
            let matches = historicalActuals.filter { sameActualIdentity($0, expected) }
            guard matches.count == 1,
                  let stored = matches.first,
                  actualOrdering.remainedOpenAfterProtectedCommand(
                    stored, at: at, expectedSessionRevision: expectedSessionRevision,
                    operationID: command.operationID
                  ) else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }

        switch command.effect {
        case .beginDelay, .lockSuppression, .releaseToAsk:
            guard command.openingActual == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            try requireOriginRemainsOpenAfterCommand()
            try requireNoPriorPlannedActual(state.occurrenceID)
        case let .startRest(source):
            try requireOriginClosedByCommand()
            try requireNoPriorPlannedActual(state.occurrenceID)
            guard state.occurrenceStartsAt <= at, at < state.occurrenceEndsAt,
                  let opening = command.openingActual,
                  opening.kind == .rest,
                  opening.plannedOccurrenceID == state.occurrenceID,
                  opening.startedAt == at,
                  opening.endedAt == nil,
                  opening.workdaySnapshot == workday,
                  opening.reasonCode == (source == .autoAfterStableClear
                    ? "m3.protectedRest.autoStart" : "m3.protectedRest.restNow") else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            try requireHistoricalOpening(opening)
        case .suppressAtIdleExpiry:
            guard state.originKind == .idle,
                  at == state.occurrenceEndsAt,
                  at < workday.endsAt,
                  command.openingActual == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            try requireOriginRemainsOpenAfterCommand()
        case .suppressAtNextFocus:
            try requireOriginClosedByCommand()
            guard state.originKind == .focus,
                  at >= state.occurrenceEndsAt,
                  at < workday.endsAt,
                  let opening = command.openingActual,
                  opening.kind == .focus,
                  opening.startedAt == at,
                  opening.endedAt == nil,
                  opening.workdaySnapshot == workday,
                  let focusID = opening.plannedOccurrenceID,
                  let focus = occurrences.first(where: { $0.occurrenceID == focusID }),
                  focus.kind == .focus,
                  focus.dateKey == state.workday.localDayKey,
                  focus.startsAt >= state.occurrenceEndsAt,
                  focus.startsAt <= at, at < focus.endsAt else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            try requireNoPriorPlannedActual(focusID)
            try requireHistoricalOpening(opening)
        case .suppressAtTrackingEnd:
            try requireOriginClosedByCommand()
            guard at == workday.endsAt,
                  state.occurrenceEndsAt <= at,
                  command.openingActual == nil else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }
    }

    private static func protectedRestActualReceiptOrdering(
        receipts: [M3ActionReceipt],
        actualIntervals: [M3ActualInterval],
        retentionState: M3RetentionState?
    ) throws -> (
        ordering: ProtectedRestActualReceiptOrdering,
        retainedAbsentExecutionIDs: Set<UUID>
    ) {
        var ordering = ProtectedRestActualReceiptOrdering()
        // Canonical batch authority gives otherwise legacy Actual receipts
        // their exact ordered commit positions. Ordinary unowned receipts
        // retain nil ordering evidence and their existing ambiguity rules.
        var boundaryRevisions: [UUID: Int] = [:]
        for receipt in receipts where M3DayBoundaryAuthority.hasRequestFormatMarker(in: receipt.requestData) {
            _ = try M3DayBoundaryAuthority.validatedResult(receipt: receipt, receipts: receipts, runtimeRevision: nil)
            let authority = try decoder.decode(M3DayBoundaryAuthority.self, from: receipt.requestData)
            for (index, step) in authority.command.steps.enumerated() {
                guard case .actual = step else { continue }
                guard boundaryRevisions.updateValue(authority.command.expectedSessionRevision + index + 1,
                    forKey: step.operationID) == nil else { throw M3DataRepositoryError.invalidTypedPayload }
            }
        }
        for receipt in receipts {
            if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                guard let command = try? decoder.decode(
                    M3ProtectedRestTransitionCommand.self, from: receipt.requestData
                ), let result = try? decoder.decode(
                    M3ProtectedRestTransitionReceipt.self, from: receipt.resultData
                ), command.operationID == receipt.operationID,
                   result.sessionRevision == command.expectedSessionRevision + 1 else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try ordering.recordTransaction(
                    operationID: receipt.operationID,
                    expectedRevision: command.expectedSessionRevision,
                    commitRevision: result.sessionRevision,
                    protectedStateEventID: command.stateEventID
                )
                try ordering.recordClosing(
                    executionID: result.endedExecutionID, at: command.reading.wallTime,
                    sessionRevision: result.sessionRevision
                )
                try ordering.recordOpening(
                    executionID: command.openingActual?.executionID, at: command.reading.wallTime,
                    sessionRevision: result.sessionRevision,
                    actualIdentity: command.openingActual
                )
                continue
            }
            if let command = try? decoder.decode(M3AskFirstTransitionCommand.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(
                    M3AskFirstTransitionReceipt.self, from: receipt.resultData
                ), command.operationID == receipt.operationID,
                   result.sessionRevision == command.expectedSessionRevision + 1 else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try ordering.recordTransaction(
                    operationID: receipt.operationID,
                    expectedRevision: command.expectedSessionRevision,
                    commitRevision: result.sessionRevision
                )
                try ordering.recordClosing(
                    executionID: result.endedExecutionID, at: command.reading.wallTime,
                    sessionRevision: result.sessionRevision
                )
                try ordering.recordOpening(
                    executionID: command.openingActual?.executionID, at: command.reading.wallTime,
                    sessionRevision: result.sessionRevision,
                    actualIdentity: command.openingActual
                )
                continue
            }
            if let command = try? decoder.decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(
                    M3LifecycleBoundaryReceipt.self, from: receipt.resultData
                ), command.operationID == receipt.operationID,
                   result.sessionRevision == command.expectedSessionRevision + 1 else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try ordering.recordTransaction(
                    operationID: receipt.operationID,
                    expectedRevision: command.expectedSessionRevision,
                    commitRevision: result.sessionRevision,
                    protectedStateEventID: command.protectedRestTransition?.eventID
                )
                try ordering.recordClosing(
                    executionID: result.endedExecutionID, at: command.reading.wallTime,
                    sessionRevision: result.sessionRevision
                )
                if case let .replace(opening) = command.actualMutation {
                    try ordering.recordOpening(
                        executionID: opening?.executionID, at: command.reading.wallTime,
                        sessionRevision: result.sessionRevision,
                        actualIdentity: opening
                    )
                }
                continue
            }
#if DEBUG
            if let command = try? decoder.decode(A18TrackingEndCommand.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(A18TrackingEndReceipt.self, from: receipt.resultData),
                      command.operationID == receipt.operationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try ordering.recordTransaction(
                    operationID: receipt.operationID,
                    expectedRevision: command.expectedRevision,
                    commitRevision: result.resultingRevision
                )
                try ordering.recordClosing(
                    executionID: result.closedExecutionID, at: command.transition.at,
                    sessionRevision: result.resultingRevision
                )
                continue
            }
            if let command = try? decoder.decode(A17LifecycleEvidenceCommand.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(A17LifecycleEvidenceReceipt.self, from: receipt.resultData),
                      command.operationID == receipt.operationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try ordering.recordTransaction(
                    operationID: receipt.operationID,
                    expectedRevision: command.expectedRevision,
                    commitRevision: result.resultingRevision
                )
                if let closedExecutionID = result.closedExecutionID,
                   let closed = actualIntervals.first(where: { $0.executionID == closedExecutionID }),
                   let endedAt = closed.endedAt {
                    try ordering.recordClosing(
                        executionID: closedExecutionID, at: endedAt,
                        sessionRevision: result.resultingRevision
                    )
                }
                continue
            }
            if let command = try? decoder.decode(A17LifecycleRecoveryCommand.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(A17LifecycleRecoveryReceipt.self, from: receipt.resultData),
                      command.operationID == receipt.operationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try ordering.recordTransaction(
                    operationID: receipt.operationID,
                    expectedRevision: command.expectedRevision,
                    commitRevision: result.resultingRevision
                )
                if let closedExecutionID = result.closedExecutionID,
                   let closed = actualIntervals.first(where: { $0.executionID == closedExecutionID }),
                   let endedAt = closed.endedAt {
                    try ordering.recordClosing(
                        executionID: closedExecutionID, at: endedAt,
                        sessionRevision: result.resultingRevision
                    )
                }
                if let openedExecutionID = result.openedExecutionID,
                   let opened = actualIntervals.first(where: { $0.executionID == openedExecutionID }) {
                    try ordering.recordOpening(
                        executionID: openedExecutionID, at: opened.startedAt,
                        sessionRevision: result.resultingRevision
                    )
                }
                continue
            }
#endif
            if let command = try? decoder.decode(M3ActualTransition.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(
                    M3ActualTransitionResult.self, from: receipt.resultData
                ), command.operationID == receipt.operationID,
                   result.activeExecutionID == command.start?.executionID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let revision = boundaryRevisions[receipt.operationID]
                if let revision {
                    try ordering.recordTransaction(operationID: receipt.operationID,
                        expectedRevision: revision - 1, commitRevision: revision)
                }
                try ordering.recordClosing(
                    executionID: result.endedExecutionID, at: command.at, sessionRevision: revision
                )
                try ordering.recordOpening(
                    executionID: command.start?.executionID, at: command.at, sessionRevision: revision,
                    actualIdentity: command.start.map { start in
                        M3ActualInterval(
                            executionID: start.executionID,
                            kind: start.kind,
                            startedAt: command.at,
                            endedAt: nil,
                            plannedOccurrenceID: start.plannedOccurrenceID,
                            provenanceKind: start.plannedOccurrenceID == nil ? .manual : .selectedDayPlan,
                            reasonCode: "nativeTransition",
                            workdaySnapshot: command.runtimeContext.map { context in
                                M3WorkdaySnapshot(
                                    ruleID: context.coverageRuleID,
                                    ruleRevision: context.coverageRuleRevision,
                                    localDayKey: context.coverageLocalDayKey,
                                    startsAt: context.coverageStartAt,
                                    endsAt: context.coverageEndAt,
                                    timeZoneIdentifier: context.coverageTimeZoneIdentifier
                                )
                            }
                        )
                    }
                )
            }
        }
        let retainedAbsentExecutionIDs = try ordering.validateAgainst(
            actualIntervals, retentionState: retentionState
        )
        return (ordering, retainedAbsentExecutionIDs)
    }

    static func validateAskFirstMissedRestBatch(
        command: M3AskFirstTransitionCommand,
        occurrences: [M3PlannedOccurrence],
        actuals: [M3ActualInterval],
        pendingHistory: [(M3ActionEvent, M3PendingPayload)],
        outcomes: [(M3ActionEvent, M3AskFirstOutcomeEvent)],
        workday: M3WorkdaySnapshot?
    ) throws -> [Date] {
        guard command.effect == .closeAtNextFocus || command.effect == .closeAtTrackingEnd else {
            guard command.observedMissedRestOccurrences == nil else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            return []
        }
        guard let pending = command.expectedPending,
              let details = pending.askFirst,
              details.targetKind == .rest,
              details.continuingFocusExecutionID != nil,
              let workday,
              let originalRest = occurrences.first(where: { $0.occurrenceID == pending.occurrenceID }),
              originalRest.kind == .rest,
              originalRest.dateKey == workday.localDayKey,
              originalRest.startsAt == details.occurrenceStartsAt,
              originalRest.endsAt == details.occurrenceEndsAt else {
            throw M3DataRepositoryError.staleAskFirstTransition
        }

        let ordered = occurrences.sorted { $0.startsAt < $1.startsAt }
        var expectedMissedRests: [M3AskFirstMissedRestOccurrence] = []
        var cursor = originalRest.endsAt
        while cursor < workday.endsAt,
              let next = ordered.first(where: { $0.startsAt == cursor }),
              next.kind == .rest,
              next.dateKey == originalRest.dateKey {
            guard next.startsAt >= workday.startsAt, next.endsAt <= workday.endsAt else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
            let missed = M3AskFirstMissedRestOccurrence(
                generationID: command.missedRestGenerationID(at: expectedMissedRests.count),
                occurrenceID: next.occurrenceID,
                planRevision: next.planRevision,
                startsAt: next.startsAt,
                endsAt: next.endsAt
            )
            expectedMissedRests.append(missed)
            cursor = next.endsAt
        }
        let supplied = command.observedMissedRestOccurrences ?? []
        guard supplied == expectedMissedRests else {
            throw M3DataRepositoryError.staleAskFirstTransition
        }
        let thisCommandOutcomeIDs = Set(command.additionalOutcomeEventIDs ?? [])
        for missed in expectedMissedRests {
            guard !actuals.contains(where: { $0.plannedOccurrenceID == missed.occurrenceID }),
                  !pendingHistory.contains(where: {
                      $0.1.occurrenceID == missed.occurrenceID
                          || $0.1.generationID == missed.generationID
                  }),
                  !outcomes.contains(where: {
                      !thisCommandOutcomeIDs.contains($0.0.eventID)
                          && ($0.1.occurrenceID == missed.occurrenceID
                              || $0.1.generationID == missed.generationID)
                  }) else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
        }

        let missedTimeline = [originalRest] + expectedMissedRests.compactMap { missed in
            ordered.first(where: { $0.occurrenceID == missed.occurrenceID })
        }
        guard missedTimeline.count == expectedMissedRests.count + 1 else {
            throw M3DataRepositoryError.staleAskFirstTransition
        }
        let nextFocus = ordered.first(where: {
            $0.kind == .focus && $0.dateKey == originalRest.dateKey
                && $0.startsAt >= (missedTimeline.last?.endsAt ?? originalRest.endsAt)
                && $0.startsAt < workday.endsAt
        })
        if command.effect == .closeAtNextFocus {
            guard let nextFocus, nextFocus.startsAt <= command.reading.wallTime else {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
        }

        // A nil batch remains the legacy single-Pending transition and keeps
        // its original resolution timestamp. A nonempty batch uses each
        // scheduled adjacent-block boundary below.
        guard !expectedMissedRests.isEmpty else { return [command.reading.wallTime] }

        return missedTimeline.enumerated().map { index, rest in
            if index + 1 < missedTimeline.count {
                return missedTimeline[index + 1].startsAt
            }
            return nextFocus?.startsAt ?? workday.endsAt
        }
    }

#if DEBUG
    func failNextLifecycleBoundaryForTesting() {
        lifecycleFaultLock.withLock { failNextLifecycleBoundary = true }
    }

    func failNextAskFirstTransitionForTesting() {
        lifecycleFaultLock.withLock { failNextAskFirstTransition = true }
    }

    func failNextRestExtensionForTesting() {
        lifecycleFaultLock.withLock { failNextRestExtension = true }
    }

    func failNextA17RecoveryForTesting() {
        lifecycleFaultLock.withLock { failNextA17Recovery = true }
    }
#endif

    private func validateAskFirstPlanBinding(
        _ pending: M3PendingPayload,
        occurrences: [M3PlannedOccurrence],
        configurationData: Data,
        at date: Date,
        allowsTrackingEnd: Bool
    ) throws -> M3WorkdaySnapshot {
        guard let details = pending.askFirst,
              let occurrence = occurrences.first(where: {
                  $0.occurrenceID == pending.occurrenceID
              }),
              occurrence.kind == details.targetKind,
              occurrence.planRevision == details.planRevision,
              occurrence.startsAt == details.occurrenceStartsAt,
              occurrence.endsAt == details.occurrenceEndsAt,
              occurrence.dateKey == SelectedDayPlanDate(
                  iso8601Date: occurrence.dateKey
              )?.storageKey,
              let day = SelectedDayPlanDate(iso8601Date: occurrence.dateKey),
              let zone = TimeZone(identifier: occurrence.anchorTimeZoneIdentifier) else {
            throw M3DataRepositoryError.staleAskFirstTransition
        }
        let configuration: GentleLoopConfiguration
        do {
            configuration = try Self.decoder.decode(GentleLoopConfiguration.self, from: configurationData)
            try configuration.validate()
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        guard let window = try configuration.workWindow(on: day, fallbackTimeZone: zone),
              window.localDayKey == occurrence.dateKey,
              window.timeZoneIdentifier == occurrence.anchorTimeZoneIdentifier,
              occurrence.startsAt >= window.startAt,
              occurrence.endsAt <= window.endAt else {
            throw M3DataRepositoryError.staleAskFirstTransition
        }
        let workday = M3WorkdaySnapshot(
            ruleID: window.ruleID, ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey, startsAt: window.startAt,
            endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier
        )
        let validationDate: Date
        if allowsTrackingEnd, date == window.endAt {
            validationDate = date.addingTimeInterval(-0.001)
        } else {
            validationDate = date
        }
        try Self.validateLifecycleWorkday(workday, at: validationDate, configuration: configuration)
        return workday
    }

    private func validateAskFirstIdleOpening(
        _ opening: M3ActualInterval?,
        at date: Date,
        expectedWorkday: M3WorkdaySnapshot
    ) throws {
        guard let opening, opening.kind == .idle,
              opening.startedAt == date, opening.endedAt == nil,
              opening.plannedOccurrenceID == nil,
              opening.workdaySnapshot == expectedWorkday,
              opening.reasonCode == "m3.askFirst.pending" else {
            throw M3DataRepositoryError.invalidActualInterval
        }
    }

    private static func validateLifecycleWorkday(
        _ snapshot: M3WorkdaySnapshot,
        at date: Date,
        configuration: GentleLoopConfiguration
    ) throws {
        guard let planDate = SelectedDayPlanDate(iso8601Date: snapshot.localDayKey),
              planDate.storageKey == snapshot.localDayKey,
              let zone = TimeZone(identifier: snapshot.timeZoneIdentifier),
              let window = try configuration.workWindow(on: planDate, fallbackTimeZone: zone),
              window.contains(date),
              window.ruleID == snapshot.ruleID,
              window.ruleRevision == snapshot.ruleRevision,
              window.localDayKey == snapshot.localDayKey,
              window.startAt == snapshot.startsAt,
              window.endAt == snapshot.endsAt,
              window.timeZoneIdentifier == snapshot.timeZoneIdentifier else {
            throw M3DataRepositoryError.staleLifecycleBoundary
        }
    }

    private func validateRuntimeContext(
        _ runtimeContext: M3RuntimeTransitionContext,
        transition: M3ActualTransition,
        current: NSManagedObject?,
        runtime: NSManagedObject
    ) throws {
        guard runtimeContext.boundOccurrenceIsEligible(at: transition.at) else {
            throw M3DataRepositoryError.staleRuntimeAction
        }
        try runtimeContext.validateShape(for: transition)
        let currentExecutionID = current?.value(forKey: "executionID") as? UUID
        switch runtimeContext.expectedPredecessor {
        case .noOpenActual:
            guard current == nil else {
                throw M3DataRepositoryError.staleRuntimeAction
            }
        case let .execution(expectedExecutionID):
            guard currentExecutionID == expectedExecutionID else {
                throw M3DataRepositoryError.staleRuntimeAction
            }
        }
        guard runtime.value(forKey: "activeExecutionID") as? UUID
                == currentExecutionID,
              runtime.value(forKey: "deviceID") as? UUID
                == runtimeContext.deviceID,
              let configurationData = runtime.value(forKey: "configuration") as? Data,
              configurationData.base64EncodedString() == runtimeContext.configurationToken
        else {
            throw M3DataRepositoryError.staleRuntimeAction
        }

        if runtimeContext.requestKind == .syncTrackedState,
           let current,
           current.value(forKey: "kind") as? String == M3ActualKind.rest.rawValue,
           let executionID = current.value(forKey: "executionID") as? UUID,
           let extensionProgress = try M3RestExtensionLedger.progress(
                for: executionID,
                in: self.fetchActionEvents()
           ) {
            guard transition.at >= extensionProgress.effectiveEndAt else {
                throw M3DataRepositoryError.staleRuntimeAction
            }
            let occurrence = try self.fetchPlanned().first(where: {
                $0.startsAt <= transition.at && transition.at < $0.endsAt
            })
            let scheduledKind: M3ActualKind = switch occurrence?.kind {
            case .focus: .focus
            case .rest: .rest
            case nil: .idle
            }
            guard runtimeContext.targetKind == scheduledKind,
                  runtimeContext.plannedOccurrenceID == occurrence?.occurrenceID else {
                throw M3DataRepositoryError.staleRuntimeAction
            }
        }

        let configuration: GentleLoopConfiguration
        do {
            configuration = try Self.decoder.decode(
                GentleLoopConfiguration.self,
                from: configurationData
            )
            try configuration.validate()
        } catch {
            throw M3DataRepositoryError.staleRuntimeAction
        }
        guard
            let date = SelectedDayPlanDate(iso8601Date: runtimeContext.dateKey),
            let fallbackZone = TimeZone(
                identifier: runtimeContext.coverageTimeZoneIdentifier
            )
        else {
            throw M3DataRepositoryError.staleRuntimeAction
        }
        let calculatedCoverage: WorkWindowMatch?
        do {
            calculatedCoverage = try configuration.workWindow(
                on: date,
                fallbackTimeZone: fallbackZone
            )
        } catch {
            throw M3DataRepositoryError.staleRuntimeAction
        }
        guard let currentCoverage = calculatedCoverage,
            currentCoverage.ruleID == runtimeContext.coverageRuleID,
            currentCoverage.ruleRevision == runtimeContext.coverageRuleRevision,
            currentCoverage.localDayKey == runtimeContext.coverageLocalDayKey,
            currentCoverage.startAt == runtimeContext.coverageStartAt,
            currentCoverage.endAt == runtimeContext.coverageEndAt,
            currentCoverage.timeZoneIdentifier
                == runtimeContext.coverageTimeZoneIdentifier,
            currentCoverage.utcOffsetAtStart
                == runtimeContext.coverageUTCOffsetAtStart
        else {
            throw M3DataRepositoryError.staleRuntimeAction
        }

        let at = transition.at
        guard at.timeIntervalSinceReferenceDate.isFinite else {
            throw M3DataRepositoryError.invalidRuntimeContext
        }
        if runtimeContext.requestKind == .leaveTracking {
            guard at == runtimeContext.coverageEndAt else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        } else {
            guard at >= runtimeContext.coverageStartAt,
                  at < runtimeContext.coverageEndAt else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
        }

        if let boundOccurrence = runtimeContext.boundOccurrence {
            guard let occurrence = try self.fetchPlanned().first(where: {
                $0.occurrenceID == boundOccurrence.occurrenceID
            }), occurrence == boundOccurrence else {
                throw M3DataRepositoryError.staleRuntimeAction
            }
        }
    }

    public func validate() throws {
        let snapshot = try loadSnapshot()
        try Self.validateSnapshot(snapshot)
        if let audit = try M3NativeReceiptAuthority.audit(snapshot) {
            guard let admission = rootAdmission, audit.origin.root == M3NativeRootIdentity(admission.stamp) else {
                throw M3NativeSessionError.invalidAuthority
            }
        }
        try validateMetadata()
    }

    private static let managedSchemaSentinel = Data("GentleLoop.ManagedRoot.V3".utf8)

    private func metadataSchemaVersion(_ row: NSManagedObject) throws -> Int {
        if modelSchemaVersion == 3 {
            guard row.value(forKey: "schemaVersion") as? Data == Self.managedSchemaSentinel else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return 3
        }
        guard let version = row.value(forKey: "schemaVersion") as? Int else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return version
    }

    private func validateMetadata() throws {
        try perform {
            guard let row = try self.fetchOne(named: Entity.metadata, predicate: nil),
                  try self.metadataSchemaVersion(row) == self.modelSchemaVersion else {
                throw M3DataRepositoryError.storeUnavailable
            }
            if let admission = self.rootAdmission {
                guard let rootID = row.value(forKey: "managedRootID") as? UUID,
                      let epoch = row.value(forKey: "managedRootEpoch") as? Int else { throw StorageRootAdmissionError.invalidPair }
                try admission.validatePair(rootID: rootID, epoch: epoch)
            }
        }
    }

    func loadPlanDocument(dateKey: String, observedAt: Date? = nil) throws -> M3PlanDocument? {
        if let observedAt {
            try performMutation { try self.latchPlanLocks(at: observedAt, dateKey: dateKey) }
        }
        return try perform {
            guard let object = try self.fetchOne(
                named: Entity.planDocument,
                predicate: NSPredicate(format: "dateKey == %@", dateKey)
            ) else { return nil }
            return try self.decodePlanDocument(object)
        }
    }

    /// One read-only fetch for the displayed dates. Unrelated runtime or CLI
    /// proposal writes never trigger another full selected-day validation.
    func changedPlanDates(comparedTo plans: [SelectedDayPlanDate: SelectedDayPlan]) throws -> Set<SelectedDayPlanDate> {
        try perform {
            let datesByKey = Dictionary(uniqueKeysWithValues: plans.keys.map { ($0.storageKey, $0) })
            let rows = try self.fetchObjects(named: Entity.planDocument,
                predicate: NSPredicate(format: "dateKey IN %@", Array(datesByKey.keys) as NSArray))
            var missing = Set(plans.keys)
            var changed: Set<SelectedDayPlanDate> = []
            for row in rows {
                let document = try self.decodePlanDocument(row)
                guard let date = datesByKey[document.dateKey], missing.remove(date) != nil else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let stored = try Self.decoder.decode(SelectedDayPlan.self, from: document.payload)
                if stored != plans[date] { changed.insert(date) }
            }
            for date in missing where plans[date] != .empty(for: date) { changed.insert(date) }
            return changed
        }
    }

    /// Contextual selected-day read. Validate exact UTC/evidence before any
    /// observation lock metadata, with both operations under one transaction.
    func loadValidatedSelectedDayPlan(
        for date: SelectedDayPlanDate, observedAt: Date? = nil
    ) throws -> SelectedDayPlan? {
        try performMutation {
            guard let object = try self.fetchOne(named: Entity.planDocument,
                predicate: NSPredicate(format: "dateKey == %@", date.storageKey)) else { return nil }
            let plan = try Self.decoder.decode(SelectedDayPlan.self, from: self.decodePlanDocument(object).payload)
            guard plan.date == date else { throw SelectedDayPlanStoreError.invalidPlan(.invalidDate) }
            guard let configurationData = try self.fetchRuntime()?.configuration else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let configuration = try Self.decoder.decode(GentleLoopConfiguration.self, from: configurationData)
            try configuration.validate()
            try plan.validateStructure(within: Self.workday(for: date, configuration: configuration))
            if let evidence = plan.resolutionEvidence {
                guard evidence.anchorTimeZoneIdentifier == configuration.workdayCalendar?.anchorTimeZoneIdentifier else {
                    throw M3DataRepositoryError.inconsistentPlanProjection
                }
            }
            let version = M3SelectedDayResolutionDatabase.system.sample()
            try M3SelectedDayPlanResolver.validateProjection(plan,
                occurrences: try self.fetchPlanned().filter { $0.dateKey == date.storageKey }, databaseVersion: version)
            if let observedAt { try self.latchPlanLocks(at: observedAt, dateKey: date.storageKey) }
            guard M3SelectedDayResolutionDatabase.system.sample() == version else {
                throw M3SelectedDayResolutionError.staleContext
            }
            return try Self.decoder.decode(SelectedDayPlan.self, from: self.decodePlanDocument(object).payload)
        }
    }

    /// Monotonic per-plan metadata survives relaunch and Actual retention. This
    /// runs in the same transaction as binding, trusted-time observation or clear.
    private func latchPlanLocks(at observedAt: Date, dateKey: String? = nil,
                                additionalBoundIDs: Set<UUID> = []) throws {
        let predicate = dateKey.map { NSPredicate(format: "dateKey == %@", $0) }
        let documents = try fetchObjects(named: Entity.planDocument, predicate: predicate).map { object in
            guard let data = object.value(forKey: "payload") as? Data else { throw M3DataRepositoryError.storeUnavailable }
            return (object, try Self.decoder.decode(SelectedDayPlan.self, from: data))
        }
        let candidates = Set(documents.flatMap { _, plan in
            plan.blocks.map(\.id).filter { !plan.immutableBlockIDs.contains($0) }
        })
        guard !candidates.isEmpty else { return }
        var trustedAt = observedAt
        if let data = try fetchOne(named: Entity.runtime, predicate: nil)?.value(forKey: "session") as? Data {
            // Read just the existing watermark, without materializing history.
            struct TrustedTime: Decodable { let greatestTrustedWallTime: Date }
            trustedAt = max(trustedAt, try Self.decoder.decode(TrustedTime.self, from: data).greatestTrustedWallTime)
        }
        let ids = Array(candidates) as NSArray
        let boundIDs = Set(try fetchObjects(named: Entity.actual,
                                           predicate: NSPredicate(format: "plannedOccurrenceID IN %@", ids))
            .compactMap { $0.value(forKey: "plannedOccurrenceID") as? UUID }).union(additionalBoundIDs)
        let elapsedIDs = Set(try fetchObjects(named: Entity.plan,
                                             predicate: NSPredicate(format: "occurrenceID IN %@ AND startsAt <= %@", ids, trustedAt as NSDate))
            .compactMap { $0.value(forKey: "occurrenceID") as? UUID })
        for (object, plan) in documents {
            let locks = Set(plan.immutableBlockIDs).union(boundIDs.union(elapsedIDs).intersection(plan.blocks.map(\.id)))
            guard locks != Set(plan.immutableBlockIDs) else { continue }
            let locked = SelectedDayPlan(date: plan.date, revision: plan.revision, blocks: plan.blocks,
                                        tombstonedBlockIDs: plan.tombstonedBlockIDs,
                                        immutableBlockIDs: locks.sorted { $0.uuidString < $1.uuidString },
                                        resolutionEvidence: plan.resolutionEvidence)
            object.setValue(try Self.encoder.encode(locked), forKey: "payload")
        }
    }

    func selectedDayResolutionContext(
        for date: SelectedDayPlanDate,
        expectedRevision: Int,
        timeZone: TimeZone,
        database: M3SelectedDayResolutionDatabase = .system
    ) throws -> M3SelectedDayResolutionContext {
        try perform {
            let plan = try self.fetchOne(named: Entity.planDocument,
                                        predicate: NSPredicate(format: "dateKey == %@", date.storageKey))
                .map { try Self.decoder.decode(SelectedDayPlan.self, from: self.decodePlanDocument($0).payload) }
            guard (plan?.revision ?? 0) == expectedRevision else {
                throw SelectedDayPlanStoreError.staleRevision(expected: expectedRevision, actual: plan?.revision ?? 0)
            }
            return M3SelectedDayResolutionContext(date: date, currentPlan: plan, expectedRevision: expectedRevision,
                configuration: try self.fetchRuntime()?.configuration,
                anchorTimeZoneIdentifier: timeZone.identifier, timeZoneDatabaseVersion: database.sample())
        }
    }

    @discardableResult
    func replacePlanDocument(
        _ command: M3SelectedDayPlanReplacement,
        database: M3SelectedDayResolutionDatabase = .system,
        validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void
    ) throws -> SelectedDayPlan {
        try replacePlanDocument(command, database: database, validatingRestoration: { current in
            try validate(current)
            return nil
        })
    }

    @discardableResult
    func replacePlanDocument(
        _ command: M3SelectedDayPlanReplacement,
        database: M3SelectedDayResolutionDatabase = .system,
        fallbackTimeZone: TimeZone? = nil,
        validatingRestoration validate: @escaping @Sendable (SelectedDayPlan) throws -> SelectedDayPlanValidatedRestoration?
    ) throws -> SelectedDayPlan {
        let proposed = command.proposedPlan, expected = command.expectedContext
        try proposed.validateStructure()
        return try performMutation {
            let existing = try self.fetchOne(named: Entity.planDocument,
                predicate: NSPredicate(format: "dateKey == %@", proposed.date.storageKey))
            let persisted = try existing.map {
                try Self.decoder.decode(SelectedDayPlan.self, from: self.decodePlanDocument($0).payload)
            }
            let current = persisted ?? .empty(for: proposed.date)
            guard current.revision == expected.expectedRevision else {
                throw SelectedDayPlanStoreError.staleRevision(expected: expected.expectedRevision, actual: current.revision)
            }
            let configurationData = try self.fetchRuntime()?.configuration
            guard proposed.date == expected.date, persisted == expected.currentPlan, configurationData == expected.configuration,
                  current.date == proposed.date else { throw M3SelectedDayResolutionError.staleContext }
            guard proposed.resolutionEvidence == current.resolutionEvidence else {
                throw M3SelectedDayResolutionError.evidenceMutation
            }
            let boundIDs = Set(try self.fetchActual().compactMap(\.plannedOccurrenceID))
            let lockedIDs = Set(current.immutableBlockIDs).union(boundIDs.intersection(current.blocks.map(\.id)))
            // A locked block stays exactly as it was, except a Focus whose
            // only change is its end: the plan's edit policy (run next, in
            // `validate`) admits that only while the Focus is in progress and
            // its new end is still to come.
            for block in current.blocks where lockedIDs.contains(block.id) {
                guard proposed.blocks.contains(block)
                        || proposed.blocks.contains(where: { $0.changesOnlyEndOfFocus(block) }) else {
                    throw PlanCommandServiceError.pastTimeReadOnly
                }
            }
            let restoration = try validate(current)
            if let restoration {
                let receipt = restoration.receipt
                guard restoration.currentPlan == current, restoration.proposedPlan == proposed,
                      receipt.date == current.date, receipt.deletionRevision == current.revision,
                      current.tombstonedBlockIDs.contains(receipt.block.id),
                      !current.blocks.contains(where: { $0.id == receipt.block.id }),
                      proposed.blocks.contains(receipt.block),
                      !proposed.tombstonedBlockIDs.contains(receipt.block.id) else {
                    throw M3SelectedDayResolutionError.staleContext
                }
            }
            let candidate = SelectedDayPlan(date: proposed.date, revision: proposed.revision, blocks: proposed.blocks,
                tombstonedBlockIDs: proposed.tombstonedBlockIDs,
                immutableBlockIDs: Array(lockedIDs.union(proposed.immutableBlockIDs)).sorted { $0.uuidString < $1.uuidString },
                resolutionEvidence: proposed.resolutionEvidence)
            try candidate.validateStructure()
            let allOccurrences = try self.fetchPlanned()
            let currentOccurrences = allOccurrences.filter { $0.dateKey == proposed.date.storageKey }
            if current.revision == candidate.revision {
                guard current.blocks == candidate.blocks,
                      current.tombstonedBlockIDs == candidate.tombstonedBlockIDs else {
                    throw M3SelectedDayResolutionError.invalidRevision
                }
                let databaseVersion = database.sample()
                guard databaseVersion == expected.timeZoneDatabaseVersion else { throw M3SelectedDayResolutionError.staleContext }
                try M3SelectedDayPlanResolver.validateProjection(current, occurrences: currentOccurrences,
                                                                databaseVersion: databaseVersion)
                if current != candidate {
                    existing?.setValue(try Self.encoder.encode(candidate), forKey: "payload")
                }
                guard database.sample() == databaseVersion else { throw M3SelectedDayResolutionError.staleContext }
                return candidate // metadata never re-resolves/replaces occurrence or reminder rows
            }
            let (nextRevision, overflow) = current.revision.addingReportingOverflow(1)
            guard !overflow, candidate.revision == nextRevision else { throw M3SelectedDayResolutionError.invalidRevision }
            guard let configurationData else { throw M3SelectedDayResolutionError.contextUnavailable }
            let configuration = try Self.decoder.decode(GentleLoopConfiguration.self, from: configurationData)
            try configuration.validate()
            guard let writer = TimeZone(identifier: expected.anchorTimeZoneIdentifier) else {
                throw M3SelectedDayResolutionError.contextUnavailable
            }
            let calendarAnchor = configuration.workdayCalendar?.anchorTimeZoneIdentifier
            if let calendarAnchor, calendarAnchor != expected.anchorTimeZoneIdentifier {
                if fallbackTimeZone != nil { throw SelectedDayPlanAuthorityError.anchorMismatch }
                throw M3SelectedDayResolutionError.staleContext
            }
            // Before a recurring calendar is established the committed occurrence
            // anchors and the session/fallback zone still own the write (G1).
            let runtime = try self.fetchRuntime()
            try WorkdayMutationPolicy.requirePlanWriteAuthority(runtime: runtime, existing: allOccurrences,
                writing: [], writer: writer, fallback: fallbackTimeZone)
            let version = try database.require(expected.timeZoneDatabaseVersion)
            try candidate.validateStructure(within: configuration.workday(for: candidate.date))
            let resolution = try M3SelectedDayPlanResolver.resolve(proposed: candidate,
                current: calendarAnchor == nil && current.blocks.isEmpty ? nil : persisted,
                currentOccurrences: currentOccurrences, anchor: expected.anchorTimeZoneIdentifier,
                databaseVersion: version, restoration: restoration)
            let occurrences = resolution.occurrences
            let durablePlan = calendarAnchor == nil ? candidate : resolution.plan
            try Self.validatePlanned(allOccurrences.filter { $0.dateKey != proposed.date.storageKey } + occurrences)
            _ = try database.require(version)
            let payload = try Self.encoder.encode(durablePlan)
            if let existing { existing.setValue(payload, forKey: "payload") }
            else { self.insert(M3PlanDocument(dateKey: proposed.date.storageKey, payload: payload)) }
            for object in try self.fetchObjects(named: Entity.plan,
                predicate: NSPredicate(format: "dateKey == %@", proposed.date.storageKey)) { self.context.delete(object) }
            for occurrence in occurrences { self.insert(occurrence, dateKey: proposed.date.storageKey) }
            for reminder in try self.fetchObjects(named: Entity.reminderDocument,
                predicate: NSPredicate(format: "dateKey == %@", proposed.date.storageKey)) {
                guard let payload = reminder.value(forKey: "payload") as? Data else { throw M3DataRepositoryError.invalidTypedPayload }
                let evidence = try Self.decoder.decode([SelectedDayPlanReminderOccurrence].self, from: payload)
                let retained = evidence.compactMap { $0.rebased(from: current, to: durablePlan) }
                if retained.isEmpty { self.context.delete(reminder) }
                else { reminder.setValue(try Self.encoder.encode(retained), forKey: "payload") }
            }
            _ = try database.require(version) // a changed provider rolls the entire body back
            return durablePlan
        }
    }

    /// Durable start/end instants for one plan date, as authored.
    func loadPlannedOccurrences(dateKey: String) throws -> [M3PlannedOccurrence] {
        try perform { try self.fetchPlanned(predicate: NSPredicate(format: "dateKey == %@", dateKey)) }
    }

    /// Durable occurrences for an inclusive range of zero-padded date keys, in
    /// one fetch, so a week reads its authored anchors without a full snapshot.
    func loadPlannedOccurrences(fromDateKey first: String, throughDateKey last: String) throws -> [M3PlannedOccurrence] {
        try perform {
            try self.fetchPlanned(predicate: NSPredicate(format: "dateKey >= %@ AND dateKey <= %@", first, last))
        }
    }

    /// The distinct anchor zones stored occurrences carry, from one narrow
    /// column read that materializes no occurrence or other record.
    func loadPlannedAnchorIdentifiers() throws -> Set<String> {
        try perform {
            let request = NSFetchRequest<NSDictionary>(entityName: Entity.plan)
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = ["anchorTimeZoneIdentifier"]
            request.returnsDistinctResults = true
            // Dictionary results read the store; each read starts from a reset context.
            request.includesPendingChanges = false
            return Set(try self.context.fetch(request).compactMap { $0["anchorTimeZoneIdentifier"] as? String })
        }
    }

    func loadReminderDocument(dateKey: String) throws -> M3ReminderDocument? {
        try perform {
            guard let object = try self.fetchOne(
                named: Entity.reminderDocument,
                predicate: NSPredicate(format: "dateKey == %@", dateKey)
            ), let payload = object.value(forKey: "payload") as? Data else {
                return nil
            }
            return M3ReminderDocument(dateKey: dateKey, payload: payload)
        }
    }

    func replaceReminderDocument(_ document: M3ReminderDocument) throws {
        try performMutation {
            if let existing = try self.fetchOne(
                named: Entity.reminderDocument,
                predicate: NSPredicate(format: "dateKey == %@", document.dateKey)
            ) {
                existing.setValue(document.payload, forKey: "payload")
            } else {
                self.insert(document)
            }
        }
    }

    func updateReminderDocument(
        dateKey: String,
        _ update: @escaping @Sendable (Data?) throws -> Data
    ) throws {
        try performMutation {
            let existing = try self.fetchOne(
                named: Entity.reminderDocument,
                predicate: NSPredicate(format: "dateKey == %@", dateKey)
            )
            let payload = try update(existing?.value(forKey: "payload") as? Data)
            guard let planPayload = try self.fetchOne(
                named: Entity.planDocument,
                predicate: NSPredicate(format: "dateKey == %@", dateKey)
            )?.value(forKey: "payload") as? Data else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let plan = try Self.decoder.decode(
                SelectedDayPlan.self,
                from: planPayload
            )
            let reminders = try Self.decoder.decode(
                [SelectedDayPlanReminderOccurrence].self,
                from: payload
            )
            for reminder in reminders {
                _ = try SelectedDayPlanReminderRuntime(
                    plan: plan,
                    occurrence: reminder
                )
            }
            if let existing {
                existing.setValue(payload, forKey: "payload")
            } else {
                self.insert(M3ReminderDocument(dateKey: dateKey, payload: payload))
            }
        }
    }

    func replaceRuntime(_ runtime: M3RuntimeState) throws {
        try performMutation {
            try self.deleteAll(named: Entity.runtime)
            self.insert(runtime)
        }
    }

    func updateConfiguration(
        _ data: Data,
        validating validate: @escaping @Sendable (Data, [Data]) throws -> Void
    ) throws {
        try performMutation {
            guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil),
                  let current = runtime.value(forKey: "configuration") as? Data else {
                throw M3DataRepositoryError.storeUnavailable
            }
            let plans = try self.fetchObjects(named: Entity.planDocument, predicate: nil)
                .compactMap { $0.value(forKey: "payload") as? Data }
            try validate(current, plans)
            runtime.setValue(data, forKey: "configuration")
        }
    }

    /// Transform configuration with its current plan/evidence under one writer
    /// lock and one Core Data commit. No caller can validate an old plan then
    /// install a window that excludes a concurrently saved block.
    func mutateWorkdayConfiguration(
        _ transform: @escaping @Sendable (M3RuntimeState, [M3PlanDocument], [M3PlannedOccurrence], Bool) throws -> Data
    ) throws {
        try commitWorkdayConfiguration { runtime, documents, occurrences, hasActual -> (Data, Void) in
            (try transform(runtime, documents, occurrences, hasActual), ())
        }
    }

    /// Also returns a value derived in the committed transaction, so callers
    /// learn what was written without a separate, fallible read-back.
    func commitWorkdayConfiguration<Committed: Sendable>(
        _ transform: @escaping @Sendable (M3RuntimeState, [M3PlanDocument], [M3PlannedOccurrence], Bool) throws -> (Data, Committed)
    ) throws -> Committed {
        try performMutation {
            guard let runtime = try self.fetchRuntime(),
                  let object = try self.fetchOne(named: Entity.runtime, predicate: nil) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            let (data, committed) = try transform(runtime, self.fetchPlanDocuments(), self.fetchPlanned(), !self.fetchActual().isEmpty)
            object.setValue(data, forKey: "configuration")
            return committed
        }
    }

    /// Runs a `commitWorkdayConfiguration` transform on the same inputs and
    /// writes nothing, so a caller can see what that commit would store now.
    func previewWorkdayConfiguration<Committed: Sendable>(
        _ transform: @escaping @Sendable (M3RuntimeState, [M3PlanDocument], [M3PlannedOccurrence], Bool) throws -> (Data, Committed)
    ) throws -> Committed {
        try perform {
            guard let runtime = try self.fetchRuntime() else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return try transform(runtime, self.fetchPlanDocuments(), self.fetchPlanned(), !self.fetchActual().isEmpty).1
        }
    }

    func updateOnboarding(_ data: Data?) throws {
        try performMutation {
            guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            runtime.setValue(data, forKey: "onboarding")
        }
    }

    func updateSession(
        _ data: Data,
        actualIntervals: [M3ActualInterval],
        expectedRevision: Int,
        deletingActuals deletionRule:
            @escaping @Sendable (Data?) throws -> M3ActualDeletionRule
    ) throws -> Int {
        try Self.validateActual(actualIntervals)
        return try performMutation {
            guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            let currentRevision = Int(
                runtime.value(forKey: "sessionRevision") as? Int64 ?? -1
            )
            guard currentRevision == expectedRevision else {
                throw M3DataRepositoryError.staleRuntimeRevision
            }
            let deletionRule = try deletionRule(
                runtime.value(forKey: "session") as? Data
            )
            let retention = try self.fetchRetentionState()
            try Self.validateActualRetention(actualIntervals, retention: retention)
            try Self.validateSessionRetention(data, retention: retention)
            // Latch before retention/history clearing can remove binding evidence.
            let snapshot = try Self.decoder.decode(SessionSnapshot.self, from: data)
            try self.latchPlanLocks(at: snapshot.greatestTrustedWallTime,
                                    additionalBoundIDs: Set(actualIntervals.compactMap(\.plannedOccurrenceID)))
            let existing = try self.fetchActual()
            let incomingByID = Dictionary(
                uniqueKeysWithValues: actualIntervals.map {
                    ($0.executionID, $0)
                }
            )
            for current in existing where current.endedAt != nil {
                if let incoming = incomingByID[current.executionID],
                   incoming != current {
                    throw M3DataRepositoryError.invalidActualInterval
                }
            }
            if let open = existing.first(where: { $0.endedAt == nil }) {
                if let incoming = incomingByID[open.executionID] {
                    guard Self.sameActualIdentity(open, incoming),
                          incoming.endedAt == nil
                            || incoming.endedAt! > open.startedAt else {
                            throw M3DataRepositoryError.invalidActualInterval
                    }
                } else if !deletionRule.authorizesRemoval(of: open) {
                    throw M3DataRepositoryError.invalidActualInterval
                }
            }
            let incomingIDs = Set(incomingByID.keys)
            let retainedActual = existing.filter {
                $0.endedAt != nil
                    && !incomingIDs.contains($0.executionID)
                    && !deletionRule.authorizesRemoval(of: $0)
            }
            let mergedActual = retainedActual + actualIntervals
            try Self.validateActual(mergedActual)
            try self.deleteAll(named: Entity.actual)
            for interval in mergedActual { self.insert(interval) }
            runtime.setValue(data, forKey: "session")
            runtime.setValue(
                mergedActual.first(where: { $0.endedAt == nil })?.executionID,
                forKey: "activeExecutionID"
            )
            let nextRevision = currentRevision + 1
            runtime.setValue(Int64(nextRevision), forKey: "sessionRevision")
            return nextRevision
        }
    }

    func replaceSessionForReset(
        _ data: Data,
        actualIntervals: [M3ActualInterval]
    ) throws -> Int {
        try Self.validateActual(actualIntervals)
        return try performMutation {
            let retention = try self.fetchRetentionState()
            try Self.validateActualRetention(actualIntervals, retention: retention)
            try Self.validateSessionRetention(data, retention: retention)
            guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            try self.deleteAll(named: Entity.actual)
            for interval in actualIntervals { self.insert(interval) }
            runtime.setValue(data, forKey: "session")
            runtime.setValue(
                actualIntervals.first(where: { $0.endedAt == nil })?.executionID,
                forKey: "activeExecutionID"
            )
            let current = Int(runtime.value(forKey: "sessionRevision") as? Int64 ?? 0)
            let next = current + 1
            runtime.setValue(Int64(next), forKey: "sessionRevision")
            return next
        }
    }

    @discardableResult
    func resetAuthority(
        configuration: Data,
        onboarding: Data,
        session: Data
    ) throws -> Int {
        do {
            let decodedConfiguration = try Self.decoder.decode(
                GentleLoopConfiguration.self,
                from: configuration
            )
            try decodedConfiguration.validate()
            let decodedOnboarding = try Self.decoder.decode(
                OnboardingProgress.self,
                from: onboarding
            )
            try decodedOnboarding.validate()
            let decodedSession = try Self.decoder.decode(
                SessionSnapshot.self,
                from: session
            )
            try FileSessionSnapshotStore.validate(decodedSession)
            guard decodedSession.state.activeIntent == nil else {
                throw M3DataRepositoryError.invalidRuntimeLink
            }
        } catch let error as M3DataRepositoryError {
            throw error
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        return try performMutation {
            try Self.validateSessionRetention(session, retention: self.fetchRetentionState())
            guard let runtime = try self.fetchOne(named: Entity.runtime, predicate: nil) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            runtime.setValue(configuration, forKey: "configuration")
            runtime.setValue(onboarding, forKey: "onboarding")
            runtime.setValue(session, forKey: "session")
            let revision = runtime.value(forKey: "sessionRevision") as? Int64 ?? 0
            runtime.setValue(revision + 1, forKey: "sessionRevision")
            runtime.setValue(nil, forKey: "activeExecutionID")
            try self.deleteAll(named: Entity.actual)
            try self.deleteAll(named: Entity.plan)
            try self.deleteAll(named: Entity.planDocument)
            try self.deleteAll(named: Entity.reminderDocument)
            try self.deleteAll(named: Entity.receipt)
            try self.deleteAll(named: Entity.lifecycle)
            try self.deleteAll(named: Entity.actionEvent)
            try self.deleteAll(named: Entity.planProposal)
            try self.deleteAll(named: Entity.quarantine)
            return Int(revision + 1)
        }
    }

    func clearPlansAndReminders() throws {
        try performMutation {
            try self.deleteAll(named: Entity.plan)
            try self.deleteAll(named: Entity.planDocument)
            try self.deleteAll(named: Entity.reminderDocument)
            try self.deleteAll(named: Entity.receipt)
            try self.deleteAll(named: Entity.planProposal)
        }
    }

    func loadPlanProposal(id: UUID) throws -> Data? {
        try perform {
            try self.fetchOne(
                named: Entity.planProposal,
                predicate: NSPredicate(format: "proposalID == %@", id as CVarArg)
            )?.value(forKey: "payload") as? Data
        }
    }

    func savePlanProposal(_ data: Data, id: UUID) throws {
        try performMutation {
            if let existing = try self.fetchOne(
                named: Entity.planProposal,
                predicate: NSPredicate(format: "proposalID == %@", id as CVarArg)
            ) {
                guard existing.value(forKey: "payload") as? Data == data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return
            }
            self.insert(M3PlanProposalDocument(proposalID: id, payload: data))
        }
    }

    func removePlanProposal(id: UUID) throws {
        try performMutation {
            if let existing = try self.fetchOne(
                named: Entity.planProposal,
                predicate: NSPredicate(format: "proposalID == %@", id as CVarArg)
            ) {
                self.context.delete(existing)
            }
        }
    }

    public func loadStoreMetadata() throws -> M3StoreMetadata {
        try perform {
            guard let object = try self.fetchOne(
                named: Entity.metadata,
                predicate: nil
            ) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            let version = try self.metadataSchemaVersion(object)
            return M3StoreMetadata(
                schemaVersion: version,
                legacyMigrationCompletedAt: object.value(
                    forKey: "legacyMigrationCompletedAt"
                ) as? Date,
                legacyBackupPath: object.value(
                    forKey: "legacyBackupPath"
                ) as? String,
                migrationSessionID: object.value(
                    forKey: "migrationSessionID"
                ) as? UUID
            )
        }
    }

    func recordLegacyMigration(
        completedAt: Date,
        backupURL: URL,
        sessionID: UUID
    ) throws {
        try performMutation {
            guard let metadata = try self.fetchOne(
                named: Entity.metadata,
                predicate: nil
            ) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            metadata.setValue(
                completedAt,
                forKey: "legacyMigrationCompletedAt"
            )
            metadata.setValue(
                backupURL.path,
                forKey: "legacyBackupPath"
            )
            metadata.setValue(
                sessionID,
                forKey: "migrationSessionID"
            )
        }
    }

    public func shutdown() throws {
        // A caller-held authority lease cannot cross a context-queue hop:
        // another context may already be waiting for that caller's lease.
        guard !M3AuthorityLock.isHeldByCurrentThread else {
            throw M3DataRepositoryError.storeUnavailable
        }
        if isShutDown { return }
        try withRootContext(closing: true) {
            guard !self.isShutDown else { return }
            guard !self.openingUnderAuthorityLock else {
                throw M3DataRepositoryError.storeUnavailable
            }
            // Match normal operations: context first, authority second. Closing
            // another instance may change SQLite files too, so it must exclude
            // the inventory reader just like a mutation does.
            try M3AuthorityLock.withLock(at: self.dataRootURL) {
                try self.detachPersistentStores()
            }
        }
    }

    /// Construction and migration hold authority on their caller thread before
    /// entering Core Data's queue. Only those private paths may reuse that outer
    /// lease; no opening repository has escaped to callers yet.
    private func shutdownDuringOpening() throws {
        guard M3AuthorityLock.isHeldByCurrentThread else {
            throw M3DataRepositoryError.storeUnavailable
        }
        try context.performAndWait {
            guard self.openingUnderAuthorityLock else {
                throw M3DataRepositoryError.storeUnavailable
            }
            try self.detachPersistentStores()
        }
    }

    /// Requires this context's queue and the post-open or outer opening lease.
    private func detachPersistentStores() throws {
        guard !isShutDown else { return }
        context.reset()
        for store in coordinator.persistentStores {
            try coordinator.remove(store)
        }
        isShutDown = true
        attachmentPin?.detached()
        attachmentPin = nil
    }

    private func ensureMetadata(allowCreation: Bool) throws {
        try performMutation(intent: .metadata) {
            let matches = try self.fetchObjects(
                named: Entity.metadata,
                predicate: nil
            )
            if matches.isEmpty {
                guard allowCreation else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                let metadata = NSEntityDescription.insertNewObject(
                    forEntityName: Entity.metadata,
                    into: self.context
                )
                metadata.setValue(
                    self.modelSchemaVersion == 3 ? Self.managedSchemaSentinel as Any : self.modelSchemaVersion as Any,
                    forKey: "schemaVersion"
                )
                metadata.setValue("singleton", forKey: "singletonKey")
                if let admission = self.rootAdmission {
                    metadata.setValue(admission.stamp.rootID, forKey: "managedRootID")
                    metadata.setValue(admission.stamp.epoch, forKey: "managedRootEpoch")
                }
            } else if matches.count != 1 {
                throw M3DataRepositoryError.storeUnavailable
            }
        }
    }

    /// Managed creation and cooperative attachment admission surround this
    /// binding. The descriptor detects replacement of this concrete attachment's
    /// pathname; it is not a private Core Data file-descriptor attestation.
    private final class ManagedStoreIdentity: @unchecked Sendable {
        let url: URL
        let fd: Int32
        let device: dev_t
        let inode: ino_t
        init(url: URL, root: URL) throws {
            self.url = url
            fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw StorageRootAdmissionError.invalidPair }
            var file = stat(), parent = stat()
            guard fstat(fd, &file) == 0, lstat(root.path, &parent) == 0,
                  file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
                  file.st_dev == parent.st_dev else {
                Darwin.close(fd); throw StorageRootAdmissionError.invalidPair
            }
            device = file.st_dev; inode = file.st_ino
        }
        func validate() throws {
            var file = stat()
            guard lstat(url.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
                  file.st_nlink == 1, file.st_dev == device, file.st_ino == inode else {
                throw StorageRootAdmissionError.invalidPair
            }
        }
        deinit { Darwin.close(fd) }
    }

    private func withRootContext<T>(closing: Bool = false, _ body: @Sendable () throws -> T) throws -> T {
        let borrowed = try rootAdmission?.borrowedPermit()
        if rootAdmission != nil, StorageRootAdmission.hasCallerHeldLowerLock {
            guard Thread.current.threadDictionary[Self.executionKey] as? CoreDataM3DataRepository === self else {
                throw StorageRootAdmissionError.invalidPermit
            }
        }
        try borrowed?.requireExecution(self, allowingUnbound: !StorageRootAdmission.hasCallerHeldLowerLock)
        return try StorageRootAdmission.withCall(at: dataRootURL, admission: rootAdmission,
                                                borrowing: borrowed, closing: closing) { permit in
            try self.managedStoreIdentity?.validate()
            return try context.performAndWait {
                let dictionary = Thread.current.threadDictionary
                let prior = dictionary[Self.executionKey]
                dictionary[Self.executionKey] = self
                defer { dictionary[Self.executionKey] = prior }
                if let permit { return try permit.withBorrowed(execution: self, body) }
                return try body()
            }
        }
    }

    private func perform<T>(
        _ body: @escaping @Sendable () throws -> T
    ) throws -> T {
        if openingUnderAuthorityLock {
            return try context.performAndWait {
                guard !self.isShutDown else { throw M3DataRepositoryError.storeUnavailable }
                if let permit = self.openingPermit { return try permit.withBorrowed(execution: self, body) }
                return try body()
            }
        }
        return try withRootContext {
            let isReentrant = M3AuthorityLock.isHeldByCurrentThread
            return try M3AuthorityLock.withLock(at: self.dataRootURL) {
                guard !self.isShutDown else { throw M3DataRepositoryError.storeUnavailable }
                if !isReentrant { self.context.reset() }
                return try body()
            }
        }
    }

    private func performMutation<T>(
        intent: NativeWriteIntent = .other,
        _ body: @escaping @Sendable () throws -> T
    ) throws -> T {
        try perform {
            try self.guardNativeWrite(intent)
            // Only the enclosing B02 operation saves or rolls back. Nested
            // typed writers still run all their ordinary strict validators.
            if self.composingDayBoundary || self.nativeComposition != nil {
                let result = try body()
                #if DEBUG
                if self.nativeComposition != nil {
                    switch intent {
                    case let .actual(id), let .boundary(id), let .lifecycle(id), let .ask(id), let .cleanup(id), let .diagnostic(id), let .scheduledEnd(id), let .protectedPending(id), let .protectedBase(id), let .protectedSettings(id), let .executionPolicy(id), let .globalPendingClose(id):
                        try self.consumeNativeSessionFault(.afterOwnedChild(id))
                    default: break
                    }
                }
                #endif
                return result
            }
            let nativeRoot: Bool
            if case .root = intent { nativeRoot = true } else { nativeRoot = false }
            if nativeRoot { self.nativeRootInProgress = true }
            defer { if nativeRoot { self.nativeRootInProgress = false } }
            do {
                let result = try body()
                if self.context.hasChanges {
                    try self.context.save()
                }
                return result
            } catch {
                self.context.rollback()
                throw error
            }
        }
    }

    private func fetchPlanned(predicate: NSPredicate? = nil) throws -> [M3PlannedOccurrence] {
        try fetchObjects(named: Entity.plan, predicate: predicate).map { object in
            guard
                let id = object.value(forKey: "occurrenceID") as? UUID,
                let dateKey = object.value(forKey: "dateKey") as? String,
                let rawKind = object.value(forKey: "kind") as? String,
                let kind = M3PlanKind(rawValue: rawKind),
                let startsAt = object.value(forKey: "startsAt") as? Date,
                let endsAt = object.value(forKey: "endsAt") as? Date,
                let zone = object.value(
                    forKey: "anchorTimeZoneIdentifier"
                ) as? String
            else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3PlannedOccurrence(
                occurrenceID: id,
                dateKey: dateKey,
                planRevision: Int(
                    object.value(forKey: "planRevision") as? Int64 ?? -1
                ),
                kind: kind,
                startsAt: startsAt,
                endsAt: endsAt,
                anchorTimeZoneIdentifier: zone
            )
        }.sorted { lhs, rhs in
            if lhs.startsAt != rhs.startsAt { return lhs.startsAt < rhs.startsAt }
            return lhs.occurrenceID.uuidString < rhs.occurrenceID.uuidString
        }
    }

    private func fetchActual() throws -> [M3ActualInterval] {
        try fetchActualObjects().map { object in
            guard
                let id = object.value(forKey: "executionID") as? UUID,
                let rawKind = object.value(forKey: "kind") as? String,
                let kind = M3ActualKind(rawValue: rawKind),
                let startedAt = object.value(forKey: "startedAt") as? Date
            else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3ActualInterval(
                executionID: id,
                kind: kind,
                startedAt: startedAt,
                endedAt: object.value(forKey: "endedAt") as? Date,
                plannedOccurrenceID: object.value(
                    forKey: "plannedOccurrenceID"
                ) as? UUID,
                provenanceKind: M3ActualProvenanceKind(rawValue:
                    object.value(forKey: "provenanceKind") as? String ?? ""
                ) ?? .manual,
                provenancePayload: object.value(forKey: "provenancePayload") as? Data,
                reasonCode: object.value(forKey: "reasonCode") as? String ?? "legacy",
                evidencePayload: object.value(forKey: "evidencePayload") as? Data,
                workdaySnapshot: try (object.value(forKey: "workdaySnapshot") as? Data)
                    .map { try Self.decoder.decode(M3WorkdaySnapshot.self, from: $0) }
            )
        }.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.executionID.uuidString < rhs.executionID.uuidString
        }
    }

    private func fetchRuntime() throws -> M3RuntimeState? {
        let matches = try fetchObjects(named: Entity.runtime, predicate: nil)
        guard matches.count <= 1 else {
            throw M3DataRepositoryError.storeUnavailable
        }
        guard let object = matches.first else { return nil }
        guard
            let deviceID = object.value(forKey: "deviceID") as? UUID,
            let configuration = object.value(forKey: "configuration") as? Data
        else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return M3RuntimeState(
            deviceID: deviceID,
            configuration: configuration,
            session: object.value(forKey: "session") as? Data,
            onboarding: object.value(forKey: "onboarding") as? Data,
            activeExecutionID: object.value(
                forKey: "activeExecutionID"
            ) as? UUID,
            sessionRevision: Int(
                object.value(forKey: "sessionRevision") as? Int64 ?? -1
            )
        )
    }

    private func fetchPlanDocuments() throws -> [M3PlanDocument] {
        try fetchObjects(named: Entity.planDocument, predicate: nil)
            .map(decodePlanDocument)
            .sorted { $0.dateKey < $1.dateKey }
    }

    private func decodePlanDocument(_ object: NSManagedObject) throws -> M3PlanDocument {
        guard let dateKey = object.value(forKey: "dateKey") as? String,
              let payload = object.value(forKey: "payload") as? Data else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return M3PlanDocument(dateKey: dateKey, payload: payload)
    }

    private func fetchReminderDocuments() throws -> [M3ReminderDocument] {
        try fetchObjects(named: Entity.reminderDocument, predicate: nil).map { object in
            guard let dateKey = object.value(forKey: "dateKey") as? String,
                  let payload = object.value(forKey: "payload") as? Data else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3ReminderDocument(dateKey: dateKey, payload: payload)
        }.sorted { $0.dateKey < $1.dateKey }
    }

    private func fetchActionReceipts() throws -> [M3ActionReceipt] {
        try fetchObjects(named: Entity.receipt, predicate: nil).map { object in
            guard let operationID = object.value(forKey: "operationID") as? UUID,
                  let requestData = object.value(forKey: "requestData") as? Data,
                  let resultData = object.value(forKey: "resultData") as? Data else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3ActionReceipt(
                operationID: operationID,
                requestData: requestData,
                resultData: resultData
            )
        }.sorted { $0.operationID.uuidString < $1.operationID.uuidString }
    }

    private func fetchLifecycleIntervals() throws -> [M3LifecycleInterval] {
        try fetchObjects(named: Entity.lifecycle, predicate: nil).map { object in
            guard let id = object.value(forKey: "intervalID") as? UUID,
                  let rawKind = object.value(forKey: "kind") as? String,
                  let kind = M3LifecycleKind(rawValue: rawKind),
                  let startedAt = object.value(forKey: "startedAt") as? Date,
                  let reasonCode = object.value(forKey: "reasonCode") as? String else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3LifecycleInterval(
                intervalID: id,
                kind: kind,
                startedAt: startedAt,
                endedAt: object.value(forKey: "endedAt") as? Date,
                reasonCode: reasonCode,
                evidencePayload: object.value(forKey: "evidencePayload") as? Data
            )
        }.sorted { $0.startedAt < $1.startedAt }
    }

    private func fetchActionEvents() throws -> [M3ActionEvent] {
        try fetchObjects(named: Entity.actionEvent, predicate: nil).map { object in
            guard let eventID = object.value(forKey: "eventID") as? UUID,
                  let key = object.value(forKey: "idempotencyKey") as? UUID,
                  let occurredAt = object.value(forKey: "occurredAt") as? Date,
                  let kind = object.value(forKey: "kind") as? String else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3ActionEvent(
                eventID: eventID,
                idempotencyKey: key,
                occurredAt: occurredAt,
                kind: kind,
                payload: object.value(forKey: "payload") as? Data
            )
        }.sorted {
            // Events of one instant come back from a fetch in no fixed order,
            // and the order differs between the context before a save and the
            // store after it. A total order makes the snapshot the save
            // validated and the one read back encode the same, so the audit
            // of the saved journal reuses the replay it already passed.
            if $0.occurredAt != $1.occurredAt { return $0.occurredAt < $1.occurredAt }
            return $0.eventID.uuidString < $1.eventID.uuidString
        }
    }

    private func fetchDeviceIdentities() throws -> [M3DeviceIdentity] {
        try fetchObjects(named: Entity.deviceIdentity, predicate: nil).map { object in
            guard let deviceID = object.value(forKey: "deviceID") as? UUID,
                  let createdAt = object.value(forKey: "createdAt") as? Date else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3DeviceIdentity(deviceID: deviceID, createdAt: createdAt)
        }.sorted { $0.deviceID.uuidString < $1.deviceID.uuidString }
    }

    private func fetchRetentionState() throws -> M3RetentionState? {
        let matches = try fetchObjects(named: Entity.retention, predicate: nil)
        guard matches.count <= 1 else {
            throw M3DataRepositoryError.storeUnavailable
        }
        guard let object = matches.first else { return nil }
        guard let cutoff = object.value(forKey: "historyClearedBefore") as? Date,
              let zone = object.value(forKey: "sampledTimeZoneIdentifier") as? String,
              let code = object.value(forKey: "resolutionCode") as? String else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return M3RetentionState(
            historyClearedBefore: cutoff,
            sampledTimeZoneIdentifier: zone,
            configurationRevision: Int(
                object.value(forKey: "configurationRevision") as? Int64 ?? -1
            ),
            resolutionCode: code
        )
    }

    private func fetchPlanProposals() throws -> [M3PlanProposalDocument] {
        try fetchObjects(named: Entity.planProposal, predicate: nil).map { object in
            guard let id = object.value(forKey: "proposalID") as? UUID,
                  let payload = object.value(forKey: "payload") as? Data else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3PlanProposalDocument(proposalID: id, payload: payload)
        }.sorted { $0.proposalID.uuidString < $1.proposalID.uuidString }
    }

    private func fetchQuarantine() throws -> [M3QuarantineRecord] {
        try fetchObjects(named: Entity.quarantine, predicate: nil).map {
            object in
            guard
                let id = object.value(forKey: "recordID") as? UUID,
                let source = object.value(forKey: "sourceName") as? String,
                let reason = object.value(forKey: "reason") as? String,
                let payload = object.value(forKey: "payload") as? Data
            else {
                throw M3DataRepositoryError.storeUnavailable
            }
            return M3QuarantineRecord(
                id: id,
                sourceName: source,
                reason: reason,
                payload: payload
            )
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func fetchActualObjects() throws -> [NSManagedObject] {
        try fetchObjects(named: Entity.actual, predicate: nil)
    }

    private func fetchObjects(
        named name: String,
        predicate: NSPredicate?
    ) throws -> [NSManagedObject] {
        let request = NSFetchRequest<NSManagedObject>(entityName: name)
        request.predicate = predicate
        request.includesPendingChanges = true
        return try context.fetch(request)
    }

    private func fetchOne(
        named name: String,
        predicate: NSPredicate?
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: name)
        request.predicate = predicate
        request.fetchLimit = 2
        request.includesPendingChanges = true
        let matches = try context.fetch(request)
        guard matches.count <= 1 else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return matches.first
    }

    private func deleteAll(named name: String) throws {
        for object in try fetchObjects(named: name, predicate: nil) {
            context.delete(object)
        }
    }

    private func insert(_ occurrence: M3PlannedOccurrence) {
        insert(occurrence, dateKey: occurrence.dateKey)
    }

    private func insert(_ occurrence: M3PlannedOccurrence, dateKey: String) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.plan,
            into: context
        )
        object.setValue(occurrence.occurrenceID, forKey: "occurrenceID")
        object.setValue(dateKey, forKey: "dateKey")
        object.setValue(Int64(occurrence.planRevision), forKey: "planRevision")
        object.setValue(occurrence.kind.rawValue, forKey: "kind")
        object.setValue(occurrence.startsAt, forKey: "startsAt")
        object.setValue(occurrence.endsAt, forKey: "endsAt")
        object.setValue(
            occurrence.anchorTimeZoneIdentifier,
            forKey: "anchorTimeZoneIdentifier"
        )
    }

    private func insert(_ interval: M3ActualInterval) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.actual,
            into: context
        )
        object.setValue(interval.executionID, forKey: "executionID")
        object.setValue(interval.kind.rawValue, forKey: "kind")
        object.setValue(interval.startedAt, forKey: "startedAt")
        object.setValue(interval.endedAt, forKey: "endedAt")
        object.setValue(
            interval.plannedOccurrenceID,
            forKey: "plannedOccurrenceID"
        )
        object.setValue(interval.provenanceKind.rawValue, forKey: "provenanceKind")
        object.setValue(interval.provenancePayload, forKey: "provenancePayload")
        object.setValue(interval.reasonCode, forKey: "reasonCode")
        object.setValue(interval.evidencePayload, forKey: "evidencePayload")
        object.setValue(
            try? interval.workdaySnapshot.map { try Self.encoder.encode($0) },
            forKey: "workdaySnapshot"
        )
    }

    private func insert(_ runtime: M3RuntimeState) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.runtime,
            into: context
        )
        object.setValue(runtime.deviceID, forKey: "deviceID")
        object.setValue("singleton", forKey: "singletonKey")
        object.setValue(runtime.configuration, forKey: "configuration")
        object.setValue(runtime.session, forKey: "session")
        object.setValue(runtime.onboarding, forKey: "onboarding")
        object.setValue(runtime.activeExecutionID, forKey: "activeExecutionID")
        object.setValue(Int64(runtime.sessionRevision), forKey: "sessionRevision")
    }

    private func insert(_ document: M3PlanDocument) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.planDocument,
            into: context
        )
        object.setValue(document.dateKey, forKey: "dateKey")
        object.setValue(document.payload, forKey: "payload")
    }

    private func insert(_ document: M3ReminderDocument) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.reminderDocument,
            into: context
        )
        object.setValue(document.dateKey, forKey: "dateKey")
        object.setValue(document.payload, forKey: "payload")
    }

    private func insert(_ receipt: M3ActionReceipt) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.receipt,
            into: context
        )
        object.setValue(receipt.operationID, forKey: "operationID")
        object.setValue(receipt.requestData, forKey: "requestData")
        object.setValue(receipt.resultData, forKey: "resultData")
    }

    private func insert(_ record: M3QuarantineRecord) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.quarantine,
            into: context
        )
        object.setValue(record.id, forKey: "recordID")
        object.setValue(record.sourceName, forKey: "sourceName")
        object.setValue(record.reason, forKey: "reason")
        object.setValue(record.payload, forKey: "payload")
    }

    private func insert(_ interval: M3LifecycleInterval) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.lifecycle,
            into: context
        )
        object.setValue(interval.intervalID, forKey: "intervalID")
        object.setValue(interval.kind.rawValue, forKey: "kind")
        object.setValue(interval.startedAt, forKey: "startedAt")
        object.setValue(interval.endedAt, forKey: "endedAt")
        object.setValue(interval.reasonCode, forKey: "reasonCode")
        object.setValue(interval.evidencePayload, forKey: "evidencePayload")
    }

    private func insert(_ event: M3ActionEvent) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.actionEvent,
            into: context
        )
        object.setValue(event.eventID, forKey: "eventID")
        object.setValue(event.idempotencyKey, forKey: "idempotencyKey")
        object.setValue(event.occurredAt, forKey: "occurredAt")
        object.setValue(event.kind, forKey: "kind")
        object.setValue(event.payload, forKey: "payload")
    }

    private func insert(_ identity: M3DeviceIdentity) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.deviceIdentity,
            into: context
        )
        object.setValue(identity.deviceID, forKey: "deviceID")
        object.setValue(identity.createdAt, forKey: "createdAt")
    }

    private func insert(_ retention: M3RetentionState) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.retention,
            into: context
        )
        object.setValue("singleton", forKey: "singletonKey")
        object.setValue(
            retention.historyClearedBefore,
            forKey: "historyClearedBefore"
        )
        object.setValue(
            retention.sampledTimeZoneIdentifier,
            forKey: "sampledTimeZoneIdentifier"
        )
        object.setValue(
            Int64(retention.configurationRevision),
            forKey: "configurationRevision"
        )
        object.setValue(retention.resolutionCode, forKey: "resolutionCode")
    }

    private func insert(_ proposal: M3PlanProposalDocument) {
        let object = NSEntityDescription.insertNewObject(
            forEntityName: Entity.planProposal,
            into: context
        )
        object.setValue(proposal.proposalID, forKey: "proposalID")
        object.setValue(proposal.payload, forKey: "payload")
    }

    /// Run the established receipt/Actual ordering audit for B02 even when
    /// no Protected Rest state exists. Retained opening evidence remains legal.
    static func validateDayBoundaryActualAudit(_ snapshot: M3DataSnapshot) throws {
        if M3NativeWire.contains(snapshot) {
            _ = try M3NativeReceiptAuthority.audit(snapshot)
            return // The shared reconstruction proves each boundary and point disposition.
        }
        let authorities = snapshot.actionReceipts.filter {
            M3DayBoundaryAuthority.hasRequestFormatMarker(in: $0.requestData)
        }
        guard !authorities.isEmpty else { return }
        do {
            let audit = try protectedRestActualReceiptOrdering(receipts: snapshot.actionReceipts,
                actualIntervals: snapshot.actualIntervals, retentionState: snapshot.retentionState)
            let actuals = try audit.ordering.actualsIncludingRetainedOpeningEvidence(snapshot.actualIntervals,
                retainedAbsentExecutionIDs: audit.retainedAbsentExecutionIDs)
            for receipt in authorities {
                let command = try decoder.decode(M3DayBoundaryAuthority.self, from: receipt.requestData).command
                guard let predecessor = command.expectedExecutionID else { continue }
                if let actual = actuals.first(where: { $0.executionID == predecessor }) {
                    guard actual.workdaySnapshot == command.predecessorWorkday,
                          actual.endedAt == command.predecessorWorkday?.endsAt else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                } else {
                    // A pruned legacy seed has no opening payload. Its owned
                    // closing receipt and supported retention cutoff still apply.
                    guard audit.retainedAbsentExecutionIDs.contains(predecessor) else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                }
            }
        } catch { throw M3DataRepositoryError.invalidTypedPayload }
    }

    private static func validateSnapshot(_ snapshot: M3DataSnapshot) throws {
        let nativeAudit = try M3NativeReceiptAuthority.audit(snapshot)
        try validatePlanned(snapshot.plannedOccurrences)
        try validateActual(snapshot.actualIntervals)
        try validateLifecycle(snapshot.lifecycleIntervals)
        try validateActionEvents(snapshot.actionEvents)
#if DEBUG
        try A17LifecycleJournal.validate(
            events: snapshot.actionEvents,
            runtimeRevision: snapshot.runtime?.sessionRevision
        )
#endif
        _ = try M3PendingPayload.current(in: snapshot.actionEvents)
        _ = try M3LifecycleBoundaryCheckpoint.latest(in: snapshot.actionEvents)
        try validateAskFirstAudit(
            snapshot.actionEvents, receipts: snapshot.actionReceipts,
            plannedOccurrences: snapshot.plannedOccurrences,
            actualIntervals: snapshot.actualIntervals + (nativeAudit?.retiredPoints.values.map(\.original) ?? []),
            nativeCleanups: nativeAudit?.pendingCleanups ?? [:], nativeProtected: nativeAudit?.protectedPending ?? [:], nativeOutcomes: nativeAudit?.protectedOutcomes ?? [:], nativeGlobal: nativeAudit?.globalPendingCloses ?? [:]
        )
        if let nativeAudit {
            for a in snapshot.actualIntervals where a.kind == .rest && a.plannedOccurrenceID != nil {
                guard let o = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == a.plannedOccurrenceID }),
                      M3RuntimeTransitionContext.isEligibleBoundRestStart(a, occurrence: o, receipts: snapshot.actionReceipts,
                        nativeOpenings: nativeAudit.validatedOpenings) else { throw M3DataRepositoryError.invalidRuntimeContext }
            }
            _ = try protectedPendingHistoryIndex(events: snapshot.actionEvents, receipts: snapshot.actionReceipts,
                runtimeRevision: snapshot.runtime?.sessionRevision, nativeCleanups: nativeAudit.pendingCleanups, nativeProtected: nativeAudit.protectedPending, nativeGlobal: nativeAudit.globalPendingCloses)
        }
        try validateDeviceIdentities(snapshot.deviceIdentities)
        try validateRetention(snapshot.retentionState)
        let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
        if let runtime = snapshot.runtime {
            guard runtime.sessionRevision >= 0,
                  runtime.activeExecutionID == open.first?.executionID else {
                throw M3DataRepositoryError.invalidRuntimeLink
            }
            let configuration: GentleLoopConfiguration
            do {
                configuration = try decoder.decode(
                    GentleLoopConfiguration.self,
                    from: runtime.configuration
                )
                try configuration.validate()
                if let sessionData = runtime.session {
                    let session = try decoder.decode(
                        SessionSnapshot.self,
                        from: sessionData
                    )
                    try FileSessionSnapshotStore.validate(session)
                    guard session.state.activeIntent?.id
                            == runtime.activeExecutionID else {
                        throw M3DataRepositoryError.invalidRuntimeLink
                    }
                    let compatibilityActual = try M3SessionSnapshotStore
                        .actuals(from: session)
                    for interval in compatibilityActual {
                        guard snapshot.actualIntervals.contains(interval) else {
                            throw M3DataRepositoryError.invalidTypedPayload
                        }
                    }
                }
                if let onboardingData = runtime.onboarding {
                    let onboarding = try decoder.decode(
                        OnboardingProgress.self,
                        from: onboardingData
                    )
                    try onboarding.validate()
                }
            } catch let error as M3DataRepositoryError {
                throw error
            } catch {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            try validatePlanDocuments(
                snapshot.planDocuments,
                occurrences: snapshot.plannedOccurrences,
                configuration: configuration
            )
            try validateReminderDocuments(
                snapshot.reminderDocuments,
                plans: snapshot.planDocuments
            )
            guard snapshot.deviceIdentities.isEmpty
                    || snapshot.deviceIdentities.contains(where: {
                        $0.deviceID == runtime.deviceID
                    }) else {
                throw M3DataRepositoryError.invalidDeviceIdentity
            }
        } else if !open.isEmpty {
            throw M3DataRepositoryError.invalidRuntimeLink
        } else if !snapshot.planDocuments.isEmpty
                    || !snapshot.reminderDocuments.isEmpty
                    || !snapshot.plannedOccurrences.isEmpty {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        try validateReceipts(
            snapshot.actionReceipts,
            events: snapshot.actionEvents,
            actualIntervals: snapshot.actualIntervals,
            lifecycleIntervals: snapshot.lifecycleIntervals
        )
        try M3DayBoundaryAuthority.validateLedger(snapshot.actionReceipts,
            runtimeRevision: snapshot.runtime?.sessionRevision)
        // The shared native index already proves every B02 opening/closing and
        // exact retired-point disposition. Legacy authority keeps its own audit.
        if nativeAudit == nil { try validateDayBoundaryActualAudit(snapshot) }
        try validateProtectedRestAudit(
            snapshot.actionEvents,
            receipts: snapshot.actionReceipts,
            plannedOccurrences: snapshot.plannedOccurrences,
            actualIntervals: snapshot.actualIntervals,
            runtime: snapshot.runtime,
            retentionState: snapshot.retentionState, nativeOutcomes: nativeAudit?.protectedOutcomes ?? [:],
            nativeCleanups: nativeAudit?.pendingCleanups ?? [:], nativeProtected: nativeAudit?.protectedPending ?? [:], nativeGlobal: nativeAudit?.globalPendingCloses ?? [:]
        )
        try validateRestExtensionLedger(
            snapshot.actionEvents,
            receipts: snapshot.actionReceipts,
            actualIntervals: snapshot.actualIntervals
        )
        guard Set(snapshot.planProposals.map(\.proposalID)).count
                == snapshot.planProposals.count else {
            throw M3DataRepositoryError.duplicateOperationID
        }
    }

    private static func validatePlanDocuments(
        _ documents: [M3PlanDocument],
        occurrences: [M3PlannedOccurrence],
        configuration: GentleLoopConfiguration
    ) throws {
        guard Set(documents.map(\.dateKey)).count == documents.count else {
            throw M3DataRepositoryError.inconsistentPlanProjection
        }
        var plansByDate: [String: SelectedDayPlan] = [:]
        do {
            for document in documents {
                guard let date = SelectedDayPlanDate(
                    iso8601Date: document.dateKey
                ) else {
                    throw M3DataRepositoryError.inconsistentPlanProjection
                }
                let plan = try decoder.decode(
                    SelectedDayPlan.self,
                    from: document.payload
                )
                guard plan.date == date else {
                    throw M3DataRepositoryError.inconsistentPlanProjection
                }
                try plan.validateStructure(within: try workday(
                    for: date,
                    configuration: configuration
                ))
                if let evidence = plan.resolutionEvidence {
                    guard evidence.anchorTimeZoneIdentifier == configuration.workdayCalendar?.anchorTimeZoneIdentifier else {
                        throw M3DataRepositoryError.inconsistentPlanProjection
                    }
                }
                plansByDate[document.dateKey] = plan
            }
        } catch let error as M3DataRepositoryError {
            throw error
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        guard Set(occurrences.map(\.dateKey)).isSubset(
            of: Set(plansByDate.keys)
        ) else {
            throw M3DataRepositoryError.inconsistentPlanProjection
        }
        for (dateKey, plan) in plansByDate {
            try M3SelectedDayPlanResolver.validateProjection(plan,
                occurrences: occurrences.filter { $0.dateKey == dateKey },
                databaseVersion: M3SelectedDayResolutionDatabase.system.sample())
        }
    }

    private static func validateReminderDocuments(
        _ documents: [M3ReminderDocument],
        plans: [M3PlanDocument]
    ) throws {
        guard Set(documents.map(\.dateKey)).count == documents.count else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        let plansByDate = Dictionary(uniqueKeysWithValues: try plans.map {
            ($0.dateKey, try decoder.decode(SelectedDayPlan.self, from: $0.payload))
        })
        do {
            for document in documents {
                guard let plan = plansByDate[document.dateKey] else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let reminders = try decoder.decode(
                    [SelectedDayPlanReminderOccurrence].self,
                    from: document.payload
                )
                for reminder in reminders {
                    _ = try SelectedDayPlanReminderRuntime(
                        plan: plan,
                        occurrence: reminder
                    )
                }
            }
        } catch let error as M3DataRepositoryError {
            throw error
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }

    private static func validateReceipts(
        _ receipts: [M3ActionReceipt],
        events: [M3ActionEvent],
        actualIntervals: [M3ActualInterval],
        lifecycleIntervals: [M3LifecycleInterval]
    ) throws {
        guard Set(receipts.map(\.operationID)).count == receipts.count else {
            throw M3DataRepositoryError.duplicateOperationID
        }
        do {
            for receipt in receipts {
                if M3NativeWire.isRoot(receipt.requestData) {
                    let parentID: UUID?, childRevision: Int?
                    if let child = try? M3NativeWire.decode(M3NativeExecutionPolicyChild.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-session-execution-policy-child", child.version == 1,
                              child.operationID == receipt.operationID,
                              child.operationID == M3NativeWire.id(child.parentOperationID, "execution-policy-child"),
                              child.eventID == M3NativeWire.id(child.parentOperationID, "execution-policy-event"),
                              result.sessionRevision == child.sessionRevision, result.eventID == child.eventID,
                              events.contains(where: { $0.eventID == child.eventID && $0.kind == M3NativeExecutionPolicyChild.eventKind && $0.payload == (try? M3NativeWire.encode(child)) }),
                              let parent = receipts.first(where: { $0.operationID == child.parentOperationID }),
                              try M3NativeWire.decode(M3NativeSessionReceipt.self, parent.resultData).effects.executionPolicy?.child == child else { throw M3DataRepositoryError.invalidTypedPayload }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativeGlobalPendingClose.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-session-global-pending-close", child.operationID == receipt.operationID,
                              result.sessionRevision == child.sessionRevision, result.eventID == child.eventID,
                              let parent = receipts.first(where: { $0.operationID == child.parentOperationID }),
                              try M3NativeWire.decode(M3NativeSessionReceipt.self, parent.resultData).effects.globalEpisode?.pendingCloses?.contains(child) == true else { throw M3DataRepositoryError.invalidTypedPayload }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativeProtectedSettingsChild.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-protected-rest-settings-child", child.operationID == receipt.operationID,
                              result.sessionRevision == child.sessionRevision, result.eventID == child.eventID,
                              events.contains(where: { $0.eventID == child.eventID && $0.kind == M3NativeProtectedSettingsChild.eventKind && $0.payload == (try? M3NativeWire.encode(child)) }) else { throw M3DataRepositoryError.invalidTypedPayload }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativeProtectedBaseChild.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-protected-rest-base", child.operationID == receipt.operationID,
                              result.sessionRevision == child.expectedRevision + 1 else { throw M3DataRepositoryError.invalidTypedPayload }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativeProtectedPending.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-protected-rest-pending", child.operationID == receipt.operationID,
                              child.sessionRevision == result.sessionRevision, result.eventID == child.eventID,
                              events.contains(where: { $0.eventID == child.eventID && $0.payload == (try? M3NativeWire.encode(child.replacement)) }) else { throw M3DataRepositoryError.invalidTypedPayload }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativePendingCleanup.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-session-pending-cleanup", child.operationID == receipt.operationID,
                              result.sessionRevision == child.sessionRevision, result.eventID == child.eventID else {
                            throw M3DataRepositoryError.invalidTypedPayload
                        }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativeDiagnosticChild.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData)
                        guard child.format == "m3-native-session-diagnostic-child", child.operationID == receipt.operationID,
                              result.sessionRevision == child.expectedRevision + 1, result.eventID == child.event.eventID else {
                            throw M3DataRepositoryError.invalidTypedPayload
                        }
                        parentID = child.parentOperationID; childRevision = result.sessionRevision
                    } else if let child = try? M3NativeWire.decode(M3NativeScheduledEnd.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3ActualTransitionResult.self, receipt.resultData)
                        guard child.format == "m3-native-session-scheduled-end", child.operationID == receipt.operationID,
                              result.endedExecutionID == child.expected.executionID, result.activeExecutionID == nil else {
                            throw M3DataRepositoryError.invalidTypedPayload
                        }
                        parentID = child.parentOperationID; childRevision = child.expectedRevision + 1
                    } else { parentID = nil; childRevision = nil }
                    if let parentID, let childRevision {
                        guard let parent = receipts.first(where: { $0.operationID == parentID }),
                              let root = try? M3NativeWire.decode(M3NativeSessionReceipt.self, parent.resultData),
                              root.effects.children.contains(receipt), root.revision >= childRevision else {
                            throw M3DataRepositoryError.invalidTypedPayload
                        }
                        // Exact command, parent, effect and revision slot were
                        // reconstructed by the common native snapshot audit.
                        continue
                    }
                    if let child = try? M3NativeWire.decode(M3NativeLifecycleChild.self, receipt.requestData) {
                        let result = try M3NativeWire.decode(M3NativeLifecycleChildResult.self, receipt.resultData)
                        guard child.format == "m3-native-session-lifecycle-child", child.version == 1,
                              child.operationID == receipt.operationID,
                              child.operationID == M3NativeWire.id(child.parentOperationID, "lifecycle-child"),
                              let parent = receipts.first(where: { $0.operationID == child.parentOperationID }),
                              let root = try? M3NativeWire.decode(M3NativeSessionReceipt.self, parent.resultData),
                              root.effects.children.contains(receipt),
                              root.effects.revisionOwners.first == child.operationID,
                              let parentCommand = try? M3NativeWire.decode(M3NativeSessionCommand.self, parent.requestData),
                              result.revision == parentCommand.expectedRevision + 1,
                              root.revision == parentCommand.expectedRevision + root.effects.revisionOwners.count,
                              root.effects.lifecycle?.state == result.state,
                              root.activeExecutionID == result.activeExecutionID else {
                            throw M3DataRepositoryError.invalidTypedPayload
                        }
                        continue
                    }
                    let command = try M3NativeWire.decode(M3NativeSessionCommand.self, receipt.requestData)
                    let result = try M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)
                    guard command.format == M3NativeWire.requestFormat, command.version == 1,
                          result.format == M3NativeWire.resultFormat, result.version == 1,
                          command.operationID == receipt.operationID, result.operationID == receipt.operationID,
                          result.commitID == command.frameID else { throw M3DataRepositoryError.invalidTypedPayload }
                    // The full snapshot shared audit has already reconstructed
                    // exact effects, membership, retired points and revision slots.
                    continue
                }
                if M3DayBoundaryAuthority.hasRequestFormatMarker(in: receipt.requestData) {
                    _ = try M3DayBoundaryAuthority.validatedResult(receipt: receipt, receipts: receipts, runtimeRevision: nil)
                    continue
                }
#if DEBUG
                if let command = try? decoder.decode(A18TrackingEndCommand.self, from: receipt.requestData) {
                    let result = try decoder.decode(A18TrackingEndReceipt.self, from: receipt.resultData)
                    try A18TrackingEndReceiptValidator.validate(command, receipt: result,
                        receiptOperationID: receipt.operationID, events: events, actualIntervals: actualIntervals)
                    continue
                }
                if let evidence = try? decoder.decode(
                    A17LifecycleEvidenceCommand.self,
                    from: receipt.requestData
                ) {
                    let result = try decoder.decode(
                        A17LifecycleEvidenceReceipt.self,
                        from: receipt.resultData
                    )
                    try A17LifecycleReceiptValidator.validate(
                        evidence,
                        receipt: result,
                        receiptOperationID: receipt.operationID,
                        events: events,
                        actualIntervals: actualIntervals
                    )
                    continue
                }
                if let recovery = try? decoder.decode(
                    A17LifecycleRecoveryCommand.self,
                    from: receipt.requestData
                ) {
                    let result = try decoder.decode(
                        A17LifecycleRecoveryReceipt.self,
                        from: receipt.resultData
                    )
                    try A17LifecycleReceiptValidator.validate(
                        recovery,
                        receipt: result,
                        receiptOperationID: receipt.operationID,
                        events: events,
                        actualIntervals: actualIntervals,
                        lifecycleIntervals: lifecycleIntervals
                    )
                    continue
                }
#endif
                if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                    guard let command = try? decoder.decode(
                        M3ProtectedRestTransitionCommand.self,
                        from: receipt.requestData
                    ) else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                    try command.validateShape()
                    let result = try decoder.decode(
                        M3ProtectedRestTransitionReceipt.self,
                        from: receipt.resultData
                    )
                    let closesActual: Bool
                    switch command.effect {
                    case .startRest, .suppressAtNextFocus, .suppressAtTrackingEnd:
                        closesActual = true
                    case .beginDelay, .lockSuppression, .releaseToAsk, .suppressAtIdleExpiry:
                        closesActual = false
                    }
                    let expectedActive: UUID?
                    if let opening = command.openingActual {
                        expectedActive = opening.executionID
                    } else if command.effect == .suppressAtTrackingEnd {
                        expectedActive = nil
                    } else {
                        expectedActive = command.expectedExecutionID
                    }
                    guard command.operationID == receipt.operationID,
                          result.sessionRevision == command.expectedSessionRevision + 1,
                          result.generationID == command.replacementProtectedState.generationID,
                          result.protectedRevision == command.replacementProtectedState.revision,
                          result.protectedStateEventID == command.stateEventID,
                          result.pendingEventID == command.pendingEventID,
                          result.pendingRevision == command.pendingTransition?.replacement?.revision,
                          result.outcomeEventID == command.outcomeEventID,
                          result.endedExecutionID == (closesActual ? command.expectedExecutionID : nil),
                          result.activeExecutionID == expectedActive else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                    continue
                }
                if M3RestExtensionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                    guard let command = try? decoder.decode(
                        M3RestExtensionCommand.self,
                        from: receipt.requestData
                    ) else {
                        throw M3DataRepositoryError.invalidRestExtension
                    }
                    try command.validateShape()
                    let result = try decoder.decode(
                        M3RestExtensionReceipt.self,
                        from: receipt.resultData
                    )
                    guard command.operationID == receipt.operationID,
                          result == command.receipt else {
                        throw M3DataRepositoryError.invalidRestExtension
                    }
                    continue
                }

                if let request = try? decoder.decode(M3ActualTransition.self, from: receipt.requestData) {
                    try request.runtimeContext?.validateShape(for: request)
                    _ = try decoder.decode(M3ActualTransitionResult.self, from: receipt.resultData)
                    guard request.operationID == receipt.operationID else {
                        throw M3DataRepositoryError.duplicateOperationID
                    }
                    continue
                }

                if let askFirst = try? decoder.decode(
                    M3AskFirstTransitionCommand.self,
                    from: receipt.requestData
                ) {
                    try askFirst.validateShape()
                    let result = try decoder.decode(
                        M3AskFirstTransitionReceipt.self,
                        from: receipt.resultData
                    )
                    guard askFirst.operationID == receipt.operationID,
                          result.sessionRevision == askFirst.expectedSessionRevision + 1,
                          result.pendingGenerationID == askFirst.replacementPending.generationID,
                          result.pendingRevision == askFirst.replacementPending.revision,
                          result.outcomeEventID == askFirst.outcomeEventID,
                          result.additionalOutcomeEventIDs == askFirst.additionalOutcomeEventIDs else {
                        throw M3DataRepositoryError.duplicateOperationID
                    }
                    let closesCurrent: Bool
                    switch askFirst.effect {
                    case .offer:
                        closesCurrent = askFirst.openingActual != nil
                    case .start, .closeAtNextFocus, .closeAtTrackingEnd:
                        closesCurrent = askFirst.expectedExecutionID != nil
                    case .skip, .hide, .finalRetry, .expireIdle, .replaceAdjacentRest:
                        closesCurrent = false
                    }
                    let expectedEnded = closesCurrent ? askFirst.expectedExecutionID : nil
                    let expectedActive: UUID?
                    if let opening = askFirst.openingActual {
                        expectedActive = opening.executionID
                    } else if askFirst.effect == .closeAtTrackingEnd {
                        expectedActive = nil
                    } else {
                        expectedActive = askFirst.expectedExecutionID
                    }
                    guard result.endedExecutionID == expectedEnded,
                          result.activeExecutionID == expectedActive else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                    continue
                }

                let boundary = try decoder.decode(
                    M3LifecycleBoundaryCommand.self,
                    from: receipt.requestData
                )
                try boundary.validateShape()
                let result = try decoder.decode(
                    M3LifecycleBoundaryReceipt.self,
                    from: receipt.resultData
                )
                guard boundary.operationID == receipt.operationID,
                      result.sessionRevision == boundary.expectedSessionRevision + 1 else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                let expectedActiveExecutionID: UUID?
                let expectedEndedExecutionID: UUID?
                switch boundary.actualMutation {
                case .preserve:
                    expectedActiveExecutionID = boundary.expectedExecutionID
                    expectedEndedExecutionID = nil
                case let .replace(opening):
                    expectedActiveExecutionID = opening?.executionID
                    expectedEndedExecutionID = boundary.expectedExecutionID
                }
                let expectedLifecycleIntervalID: UUID?
                switch boundary.lifecycleMutation {
                case .preserve:
                    expectedLifecycleIntervalID = boundary.expectedLifecycleIntervalID
                case let .upsert(interval):
                    expectedLifecycleIntervalID = interval.endedAt == nil ? interval.intervalID : nil
                }
                guard result.activeExecutionID == expectedActiveExecutionID,
                      result.endedExecutionID == expectedEndedExecutionID,
                      result.lifecycleIntervalID == expectedLifecycleIntervalID,
                      (result.lifecycleIntervalID != nil) == (!boundary.activeReasons.isEmpty),
                      result.protectedStateEventID == boundary.protectedRestTransition?.eventID,
                      result.protectedGenerationID == boundary.protectedRestTransition?.replacement.generationID,
                      result.protectedRevision == boundary.protectedRestTransition?.replacement.revision else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        } catch let error as M3DataRepositoryError {
            throw error
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }

    private struct ScheduledRestWinnerHistoryEntry {
        let generationID: UUID
        let occurrenceID: UUID
        let commitRevision: Int
    }

    /// Outcomes become visible at their owning transaction's commit revision,
    /// including an A08 command's additional missed-occurrence outcomes.
    private static func scheduledRestWinnerHistory(
        events: [M3ActionEvent], receipts: [M3ActionReceipt],
        nativeOutcomes: [UUID: M3NativeProtectedOutcome] = [:],
        nativeGlobal: [UUID: M3NativeGlobalPendingClose] = [:]
    ) throws -> [ScheduledRestWinnerHistoryEntry] {
        var owners: [UUID: Int] = [:]
        for receipt in receipts {
            let eventIDs: [UUID]
            let expectedRevision: Int
            let commitRevision: Int
            if let child = nativeGlobal.values.first(where: { $0.operationID == receipt.operationID }) {
                guard receipt.requestData == (try M3NativeWire.encode(child)),
                      receipt.resultData == (try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: child.sessionRevision, eventID: child.eventID))) else { throw M3DataRepositoryError.invalidTypedPayload }
                eventIDs = [child.outcomeEventID]; expectedRevision = child.expectedSessionRevision; commitRevision = child.sessionRevision
            } else if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                guard let command = try? decoder.decode(M3ProtectedRestTransitionCommand.self, from: receipt.requestData),
                      let result = try? decoder.decode(M3ProtectedRestTransitionReceipt.self, from: receipt.resultData) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                eventIDs = [command.outcomeEventID].compactMap { $0 }
                expectedRevision = command.expectedSessionRevision
                commitRevision = result.sessionRevision
            } else if let command = try? decoder.decode(M3AskFirstTransitionCommand.self, from: receipt.requestData) {
                guard let result = try? decoder.decode(M3AskFirstTransitionReceipt.self, from: receipt.resultData) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                eventIDs = [command.outcomeEventID].compactMap { $0 } + (command.additionalOutcomeEventIDs ?? [])
                expectedRevision = command.expectedSessionRevision
                commitRevision = result.sessionRevision
            } else if let child = try? M3NativeWire.decode(M3NativeDiagnosticChild.self, receipt.requestData),
                      let value = nativeOutcomes[child.event.eventID] {
                guard child.event.kind == M3NativeProtectedRest.outcomeKind,
                      child.event.payload == (try M3NativeWire.encode(value)),
                      let result = try? M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData),
                      result.eventID == child.event.eventID else { throw M3DataRepositoryError.invalidProtectedRestTransition }
                eventIDs = [child.event.eventID]; expectedRevision = child.expectedRevision; commitRevision = result.sessionRevision
            } else { continue }
            guard expectedRevision >= 0, expectedRevision < Int.max,
                  commitRevision == expectedRevision + 1 else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            for eventID in eventIDs {
                guard owners[eventID] == nil else { throw M3DataRepositoryError.invalidProtectedRestTransition }
                owners[eventID] = commitRevision
            }
        }
        let outcomes = try M3AskFirstOutcomeEvent.all(in: events).map {
            (eventID: $0.0.eventID, generationID: $0.1.generationID, occurrenceID: $0.1.occurrenceID)
        } + M3ProtectedRestOutcomeEvent.all(in: events).map {
            (eventID: $0.0.eventID, generationID: $0.1.generationID, occurrenceID: $0.1.occurrenceID)
        }
        return try outcomes.map { outcome in
            guard let commitRevision = owners[outcome.eventID] else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            return ScheduledRestWinnerHistoryEntry(
                generationID: outcome.generationID, occurrenceID: outcome.occurrenceID,
                commitRevision: commitRevision
            )
        }
    }

    private static func validateProtectedRestAudit(
        _ events: [M3ActionEvent],
        receipts: [M3ActionReceipt],
        plannedOccurrences: [M3PlannedOccurrence],
        actualIntervals: [M3ActualInterval],
        runtime: M3RuntimeState?,
        retentionState: M3RetentionState?,
        nativeOutcomes: [UUID: M3NativeProtectedOutcome] = [:],
        nativeCleanups: [UUID: M3NativePendingCleanup] = [:],
        nativeProtected: [UUID: M3NativeProtectedPending] = [:],
        nativeGlobal: [UUID: M3NativeGlobalPendingClose] = [:]
    ) throws {
        let stateEntries = try M3ProtectedRestState.all(in: events).sorted {
            $0.1.revision < $1.1.revision
        }
        let projectedOutcomes = try M3ProtectedRestOutcomeEvent.all(in: events)
        for (event, value) in projectedOutcomes where event.kind == M3NativeProtectedRest.outcomeKind {
            guard let native = nativeOutcomes[event.eventID], native.protected == value,
                  event.payload == (try M3NativeWire.encode(native)) else { throw M3DataRepositoryError.invalidProtectedRestTransition }
        }
        let outcomeEntries = projectedOutcomes.filter { $0.0.kind != M3NativeProtectedRest.outcomeKind }
        let hasProtectedLifecycleTransition = receipts.contains { receipt in
            guard let command = try? decoder.decode(
                M3LifecycleBoundaryCommand.self, from: receipt.requestData
            ) else { return false }
            return command.protectedRestTransition != nil
        }
        guard !stateEntries.isEmpty || !outcomeEntries.isEmpty
                || receipts.contains(where: {
                    M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: $0.requestData)
                })
                || hasProtectedLifecycleTransition else {
            return
        }
        let pendingHistoryIndex = try Self.protectedPendingHistoryIndex(
            events: events, receipts: receipts, runtimeRevision: runtime?.sessionRevision,
            nativeCleanups: nativeCleanups, nativeProtected: nativeProtected, nativeGlobal: nativeGlobal
        )
        let actualOrderingEvidence = try Self.protectedRestActualReceiptOrdering(
            receipts: receipts,
            actualIntervals: actualIntervals,
            retentionState: retentionState
        )
        let actualOrdering = actualOrderingEvidence.ordering
        let retainedAbsentExecutionIDs = actualOrderingEvidence.retainedAbsentExecutionIDs
        let winners = try M3ScheduledRestResolution.winners(in: events)
        let winnerHistory = try scheduledRestWinnerHistory(events: events, receipts: receipts, nativeOutcomes: nativeOutcomes, nativeGlobal: nativeGlobal)
        var protectedCommands: [UUID: M3ProtectedRestTransitionCommand] = [:]
        var lifecycleCommands: [UUID: M3LifecycleBoundaryCommand] = [:]
        var lifecycleBoundaries: [M3LifecycleBoundaryCommand] = []
        var outcomeCommands: [UUID: M3ProtectedRestTransitionCommand] = [:]

        for receipt in receipts {
            if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                guard let command = try? decoder.decode(
                    M3ProtectedRestTransitionCommand.self,
                    from: receipt.requestData
                ), command.operationID == receipt.operationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try command.validateShape()
                guard protectedCommands[command.stateEventID] == nil else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                protectedCommands[command.stateEventID] = command
                if let outcomeEventID = command.outcomeEventID {
                    guard outcomeCommands[outcomeEventID] == nil else {
                        throw M3DataRepositoryError.duplicateOperationID
                    }
                    outcomeCommands[outcomeEventID] = command
                }
                continue
            }
            guard let boundary = try? decoder.decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData) else { continue }
            try boundary.validateShape()
            guard boundary.operationID == receipt.operationID else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            lifecycleBoundaries.append(boundary)
            if let transition = boundary.protectedRestTransition {
                guard lifecycleCommands[transition.eventID] == nil else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                lifecycleCommands[transition.eventID] = boundary
            }
        }

        guard protectedCommands.count + lifecycleCommands.count == stateEntries.count,
              Set(protectedCommands.keys).isDisjoint(with: Set(lifecycleCommands.keys)) else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        guard stateEntries.enumerated().allSatisfy({ index, pair in
            pair.1.revision == index
        }) else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }

        var statesAtCommit: [(state: M3ProtectedRestState, commitRevision: Int)] = []
        if !stateEntries.isEmpty {
            guard let runtimeRevision = runtime?.sessionRevision, runtimeRevision >= 0 else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            var priorStateCommitRevision = 0
            for (event, state) in stateEntries {
                guard let commitRevision = actualOrdering.commitRevision(
                    forProtectedStateEvent: event.eventID
                ), commitRevision > priorStateCommitRevision, commitRevision <= runtimeRevision else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                statesAtCommit.append((state, commitRevision))
                priorStateCommitRevision = commitRevision
            }
        }

        for boundary in lifecycleBoundaries.sorted(by: { $0.expectedSessionRevision < $1.expectedSessionRevision }) {
            let prior = statesAtCommit.last { $0.commitRevision <= boundary.expectedSessionRevision }?.state
            let priorWinner = prior.map { state in
                winnerHistory.contains {
                    $0.generationID == state.generationID && $0.commitRevision <= boundary.expectedSessionRevision
                }
            } ?? false
            if !boundary.activeReasons.isEmpty, prior?.isUnresolved == true, !priorWinner {
                guard boundary.protectedRestTransition?.expected == prior else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
            if let transition = boundary.protectedRestTransition {
                guard transition.expected == prior, !priorWinner, !boundary.activeReasons.isEmpty else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
        }

        var priorState: M3ProtectedRestState?
        for (event, state) in stateEntries {
            guard event.kind == M3ProtectedRestState.eventKind,
                  event.idempotencyKey == event.eventID,
                  event.occurredAt == state.updatedAt else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            if let command = protectedCommands[event.eventID] {
                guard command.stateEventID == event.eventID,
                      command.replacementProtectedState == state,
                      command.expectedProtectedState == priorState else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                guard !winnerHistory.contains(where: {
                    $0.commitRevision <= command.expectedSessionRevision
                        && ($0.generationID == state.generationID || $0.occurrenceID == state.occurrenceID)
                }) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let occurrence = plannedOccurrences.first(where: { $0.occurrenceID == state.occurrenceID })
                guard let occurrence,
                      let configurationData = Data(base64Encoded: command.configurationToken) else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let configuration: GentleLoopConfiguration
                do {
                    configuration = try decoder.decode(GentleLoopConfiguration.self, from: configurationData)
                    try configuration.validate()
                } catch {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let workday = try Self.validateProtectedRestBinding(
                    state,
                    occurrence: occurrence,
                    configuration: configuration,
                    at: command.reading.wallTime
                )
                guard workday == state.workday else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let currentPending = try pendingHistoryIndex.pending(
                    atSessionRevision: command.expectedSessionRevision
                )
                guard currentPending == command.expectedPending else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                let referencedExecutionIDs = Set(
                    [state.originExecutionID, command.openingActual?.executionID].compactMap { $0 }
                )
                let absentExecutionIDs = Set(referencedExecutionIDs.filter { executionID in
                    !actualIntervals.contains(where: { $0.executionID == executionID })
                })
                if !absentExecutionIDs.isEmpty {
                    let retentionCoversCommand = retentionState.map {
                        command.reading.wallTime <= $0.historyClearedBefore
                    } == true
                    guard retentionCoversCommand,
                          absentExecutionIDs.isSubset(of: retainedAbsentExecutionIDs) else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                }
                try Self.validateProtectedRestEffect(
                    command,
                    expectedProtectedState: priorState,
                    currentPending: currentPending,
                    actualContext: .history(
                        actualOrdering, retainedAbsentExecutionIDs: retainedAbsentExecutionIDs
                    ),
                    actuals: actualIntervals,
                    occurrences: plannedOccurrences,
                    occurrence: occurrence,
                    workday: workday
                )
            } else if let boundary = lifecycleCommands[event.eventID],
                      let transition = boundary.protectedRestTransition {
                guard transition.eventID == event.eventID,
                      transition.expected == priorState,
                      transition.replacement == state,
                      transition.replacement.phase == .interruptedByAway,
                      !boundary.activeReasons.isEmpty else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            } else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            priorState = state
        }

        guard outcomeCommands.count == outcomeEntries.count else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        for (event, outcome) in outcomeEntries {
            if let native = nativeOutcomes[event.eventID] {
                guard event.kind == M3NativeProtectedRest.outcomeKind, native.protected == outcome,
                      event.payload == (try M3NativeWire.encode(native)) else { throw M3DataRepositoryError.invalidProtectedRestTransition }
                continue
            }
            guard let command = outcomeCommands[event.eventID],
                  command.outcomeEventID == event.eventID,
                  event.kind == M3ProtectedRestOutcomeEvent.eventKind,
                  event.idempotencyKey == event.eventID,
                  event.occurredAt == (command.observedAt ?? command.reading.wallTime),
                  let state = stateEntries.first(where: {
                      $0.1.generationID == outcome.generationID && $0.1.revision == command.replacementProtectedState.revision
                  })?.1,
                  state.phase == .resolved,
                  outcome.generationID == state.generationID,
                  outcome.occurrenceID == state.occurrenceID,
                  outcome.planRevision == state.planRevision,
                  outcome.occurrenceStartsAt == state.occurrenceStartsAt,
                  outcome.occurrenceEndsAt == state.occurrenceEndsAt,
                  outcome.originExecutionID == state.originExecutionID,
                  outcome.originKind == state.originKind,
                  outcome.workday == state.workday,
                  outcome.resolvedAt == command.reading.wallTime else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            switch command.effect {
            case let .startRest(source):
                guard outcome.kind == .started,
                      outcome.startSource == source,
                      outcome.startedExecutionID == command.openingActual?.executionID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .suppressAtIdleExpiry, .suppressAtNextFocus, .suppressAtTrackingEnd:
                guard outcome.kind == .suppressedByProtectedApp,
                      outcome.startSource == nil,
                      outcome.startedExecutionID == nil else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .beginDelay, .lockSuppression, .releaseToAsk:
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
        }

        let latestByGeneration = Dictionary(grouping: stateEntries.map(\.1), by: \.generationID)
            .compactMapValues { $0.max(by: { $0.revision < $1.revision }) }
        for (generationID, state) in latestByGeneration {
            let winner = winners[generationID]
            switch state.phase {
            case .delayed, .suppressionLocked, .interruptedByAway:
                guard winner == nil else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .releasedToAsk:
                if case .protected? = winner {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            case .resolved:
                guard case .protected? = winner else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            }
        }
    }

    private struct ProtectedPendingMutation {
        let expected: M3PendingPayload?
        let replacement: M3PendingPayload
        let commitRevision: Int
    }

    private struct ProtectedPendingHistoryIndex {
        let seed: M3PendingPayload?
        let mutations: [ProtectedPendingMutation]

        func pending(atSessionRevision sessionRevision: Int) throws -> M3PendingPayload? {
            guard sessionRevision >= 0 else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            var value = seed
            for mutation in mutations where mutation.commitRevision <= sessionRevision {
                value = mutation.replacement
            }
            return value
        }
    }

    private static func protectedPendingHistoryIndex(
        events: [M3ActionEvent],
        receipts: [M3ActionReceipt],
        runtimeRevision: Int?,
        nativeCleanups: [UUID: M3NativePendingCleanup] = [:],
        nativeProtected: [UUID: M3NativeProtectedPending] = [:],
        nativeGlobal: [UUID: M3NativeGlobalPendingClose] = [:]
    ) throws -> ProtectedPendingHistoryIndex {
        let history = try M3PendingPayload.all(in: events)
        let eventsByID = Dictionary(grouping: events, by: \.eventID)
        var mutationsByID: [UUID: ProtectedPendingMutation] = [:]

        func record(
            eventID: UUID?, expected: M3PendingPayload?, replacement: M3PendingPayload?,
            commitRevision: Int, expectedSessionRevision: Int, occurredAt: Date
        ) throws {
            guard let eventID, let replacement,
                  expected != replacement,
                  expectedSessionRevision >= 0, expectedSessionRevision < Int.max,
                  commitRevision == expectedSessionRevision + 1,
                  runtimeRevision.map({ commitRevision <= $0 }) ?? true,
                  mutationsByID[eventID] == nil,
                  let matchingEvents = eventsByID[eventID], matchingEvents.count == 1,
                  let event = matchingEvents.first,
                  event.kind == M3PendingPayload.eventKind,
                  event.idempotencyKey == eventID,
                  event.occurredAt == occurredAt,
                  let payload = event.payload,
                  let persisted = try? decoder.decode(M3PendingPayload.self, from: payload),
                  persisted == replacement,
                  replacement.updatedAt == occurredAt else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            mutationsByID[eventID] = ProtectedPendingMutation(
                expected: expected, replacement: replacement, commitRevision: commitRevision
            )
        }

        for receipt in receipts {
            if let change = nativeGlobal.values.first(where: { $0.operationID == receipt.operationID }) {
                guard receipt.requestData == (try M3NativeWire.encode(change)),
                      receipt.resultData == (try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: change.sessionRevision, eventID: change.eventID))) else { throw M3DataRepositoryError.invalidTypedPayload }
                try record(eventID: change.eventID, expected: change.expected, replacement: change.replacement,
                    commitRevision: change.sessionRevision, expectedSessionRevision: change.expectedSessionRevision,
                    occurredAt: change.replacement.updatedAt)
                continue
            }
            if let change = nativeProtected.values.first(where: { $0.operationID == receipt.operationID }) {
                guard receipt.requestData == (try M3NativeWire.encode(change)),
                      receipt.resultData == (try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: change.sessionRevision, eventID: change.eventID))) else { throw M3DataRepositoryError.invalidTypedPayload }
                try record(eventID: change.eventID, expected: change.expected, replacement: change.replacement,
                    commitRevision: change.sessionRevision, expectedSessionRevision: change.expectedSessionRevision,
                    occurredAt: change.replacement.updatedAt)
                continue
            }
            if let cleanup = nativeCleanups.values.first(where: { $0.operationID == receipt.operationID }) {
                guard receipt.requestData == (try M3NativeWire.encode(cleanup)),
                      let result = try? M3NativeWire.decode(M3NativeDiagnosticReceipt.self, receipt.resultData),
                      result.sessionRevision == cleanup.sessionRevision, result.eventID == cleanup.eventID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try record(eventID: cleanup.eventID, expected: cleanup.expected, replacement: cleanup.replacement,
                    commitRevision: cleanup.sessionRevision, expectedSessionRevision: cleanup.expectedSessionRevision,
                    occurredAt: cleanup.boundary)
                continue
            }
            if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                guard let command = try? decoder.decode(
                    M3ProtectedRestTransitionCommand.self, from: receipt.requestData
                ), let result = try? decoder.decode(
                    M3ProtectedRestTransitionReceipt.self, from: receipt.resultData
                ), command.operationID == receipt.operationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                guard let transition = command.pendingTransition,
                      transition.expected != transition.replacement else {
                    guard command.pendingEventID == nil,
                          command.pendingTransition?.eventID == nil else {
                        throw M3DataRepositoryError.invalidProtectedRestTransition
                    }
                    continue
                }
                guard transition.eventID == command.pendingEventID,
                      result.pendingEventID == command.pendingEventID,
                      result.pendingRevision == transition.replacement?.revision else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try record(
                    eventID: command.pendingEventID, expected: transition.expected,
                    replacement: transition.replacement, commitRevision: result.sessionRevision,
                    expectedSessionRevision: command.expectedSessionRevision,
                    occurredAt: command.reading.wallTime
                )
                continue
            }
            if let command = try? decoder.decode(
                M3AskFirstTransitionCommand.self, from: receipt.requestData
            ) {
                guard let result = try? decoder.decode(
                    M3AskFirstTransitionReceipt.self, from: receipt.resultData
                ), command.operationID == receipt.operationID,
                   result.pendingRevision == command.replacementPending.revision,
                   result.pendingGenerationID == command.replacementPending.generationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                try record(
                    eventID: command.pendingEventID, expected: command.expectedPending,
                    replacement: command.replacementPending, commitRevision: result.sessionRevision,
                    expectedSessionRevision: command.expectedSessionRevision,
                    occurredAt: command.reading.wallTime
                )
                continue
            }
            guard let command = try? decoder.decode(
                M3LifecycleBoundaryCommand.self, from: receipt.requestData
            ), command.pendingTransition.expected != command.pendingTransition.replacement else {
                continue
            }
            guard let result = try? decoder.decode(
                M3LifecycleBoundaryReceipt.self, from: receipt.resultData
            ), command.operationID == receipt.operationID else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            try record(
                eventID: command.pendingTransition.eventID,
                expected: command.pendingTransition.expected,
                replacement: command.pendingTransition.replacement,
                commitRevision: result.sessionRevision,
                expectedSessionRevision: command.expectedSessionRevision,
                occurredAt: command.reading.wallTime
            )
        }

        let orderedHistory = history.sorted {
            if $0.1.updatedAt != $1.1.updatedAt { return $0.1.updatedAt < $1.1.updatedAt }
            return $0.1.revision < $1.1.revision
        }
        var sawOwnedMutation = false
        var legacySeeds: [M3PendingPayload] = []
        for (event, pending) in orderedHistory {
            if mutationsByID[event.eventID] != nil {
                sawOwnedMutation = true
            } else {
                guard !sawOwnedMutation, pending.askFirst == nil else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                legacySeeds.append(pending)
            }
        }

        var current = legacySeeds.last
        let mutations = mutationsByID.values.sorted { $0.commitRevision < $1.commitRevision }
        var priorCommitRevision = 0
        for mutation in mutations {
            guard mutation.commitRevision > priorCommitRevision,
                  mutation.expected == current,
                  mutation.replacement.revision == (current?.revision ?? -1) + 1 else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            current = mutation.replacement
            priorCommitRevision = mutation.commitRevision
        }

        return ProtectedPendingHistoryIndex(seed: legacySeeds.last, mutations: mutations)
    }

    private static func validateAskFirstAudit(
        _ events: [M3ActionEvent],
        receipts: [M3ActionReceipt],
        plannedOccurrences: [M3PlannedOccurrence],
        actualIntervals: [M3ActualInterval],
        nativeCleanups: [UUID: M3NativePendingCleanup] = [:],
        nativeProtected: [UUID: M3NativeProtectedPending] = [:],
        nativeOutcomes: [UUID: M3NativeProtectedOutcome] = [:],
        nativeGlobal: [UUID: M3NativeGlobalPendingClose] = [:]
    ) throws {
        let pendingHistory = try M3PendingPayload.all(in: events)
        let outcomes = try M3AskFirstOutcomeEvent.all(in: events)
        var commandsByPendingID: [UUID: M3AskFirstTransitionCommand] = [:]
        var commandsByOutcomeID: [UUID: (command: M3AskFirstTransitionCommand, additionalIndex: Int?)] = [:]
        var lifecyclePendingByID: [UUID: M3LifecycleBoundaryCommand] = [:]
        var protectedPendingByID: [UUID: M3ProtectedRestTransitionCommand] = [:]
        for receipt in receipts {
            if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                guard let command = try? decoder.decode(
                    M3ProtectedRestTransitionCommand.self,
                    from: receipt.requestData
                ), command.operationID == receipt.operationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                if let eventID = command.pendingEventID {
                    guard commandsByPendingID[eventID] == nil,
                          protectedPendingByID[eventID] == nil,
                          command.pendingTransition?.eventID == eventID else {
                        throw M3DataRepositoryError.duplicateOperationID
                    }
                    protectedPendingByID[eventID] = command
                }
                continue
            }
            if let command = try? decoder.decode(
                M3AskFirstTransitionCommand.self,
                from: receipt.requestData
            ) {
                guard command.operationID == receipt.operationID,
                      commandsByPendingID[command.pendingEventID] == nil else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                commandsByPendingID[command.pendingEventID] = command
                var commandOutcomeIDs: [(UUID, Int?)] = []
                if let outcomeID = command.outcomeEventID {
                    commandOutcomeIDs.append((outcomeID, nil))
                }
                commandOutcomeIDs.append(contentsOf: (command.additionalOutcomeEventIDs ?? []).enumerated().map {
                    ($0.element, $0.offset)
                })
                guard Set(commandOutcomeIDs.map(\.0)).count == commandOutcomeIDs.count else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                for (outcomeID, additionalIndex) in commandOutcomeIDs {
                    guard commandsByOutcomeID[outcomeID] == nil else {
                        throw M3DataRepositoryError.duplicateOperationID
                    }
                    commandsByOutcomeID[outcomeID] = (command, additionalIndex)
                }
                continue
            }
            guard let boundary = try? decoder.decode(
                M3LifecycleBoundaryCommand.self,
                from: receipt.requestData
            ) else { continue }
            try boundary.validateShape()
            guard boundary.operationID == receipt.operationID,
                  let expected = boundary.pendingTransition.expected,
                  let replacement = boundary.pendingTransition.replacement,
                  expected != replacement,
                  expected.askFirst != nil, replacement.askFirst != nil,
                  let eventID = boundary.pendingTransition.eventID else { continue }
            guard lifecyclePendingByID[eventID] == nil else {
                throw M3DataRepositoryError.duplicateOperationID
            }
            lifecyclePendingByID[eventID] = boundary
        }
        let eventsByID = Dictionary(uniqueKeysWithValues: events.map { ($0.eventID, $0) })
        for command in commandsByPendingID.values {
            guard let event = eventsByID[command.pendingEventID],
                  event.kind == M3PendingPayload.eventKind,
                  event.idempotencyKey == command.pendingEventID,
                  event.occurredAt == command.reading.wallTime,
                  let payload = event.payload,
                  let pending = try? decoder.decode(M3PendingPayload.self, from: payload),
                  pending == command.replacementPending else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let commandOutcomeIDs = [command.outcomeEventID].compactMap { $0 }
                + (command.additionalOutcomeEventIDs ?? [])
            for outcomeID in commandOutcomeIDs {
                guard let outcomeEvent = eventsByID[outcomeID],
                      outcomeEvent.kind == M3AskFirstOutcomeEvent.eventKind,
                      outcomeEvent.idempotencyKey == outcomeID else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        }
        for (event, pending) in pendingHistory where pending.askFirst != nil {
            guard event.idempotencyKey == event.eventID,
                  event.occurredAt == pending.updatedAt else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            if let command = commandsByPendingID[event.eventID] {
                guard command.replacementPending == pending else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            } else if let boundary = lifecyclePendingByID[event.eventID] {
                guard let expected = boundary.pendingTransition.expected,
                      expected.status == .awaitingDecision,
                      let replacement = boundary.pendingTransition.replacement,
                      replacement == pending,
                      replacement.status == .interruptedByAway,
                      replacement.generationID == expected.generationID,
                      replacement.occurrenceID == expected.occurrenceID,
                      replacement.revision == expected.revision + 1,
                      replacement.updatedAt == boundary.reading.wallTime,
                      replacement.askFirst == expected.askFirst,
                      !boundary.activeReasons.isEmpty else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            } else if let command = protectedPendingByID[event.eventID] {
                guard command.pendingTransition?.replacement == pending,
                      command.pendingTransition?.eventID == event.eventID,
                      command.expectedPending == command.pendingTransition?.expected,
                      event.occurredAt == command.reading.wallTime,
                      pending.occurrenceID == command.replacementProtectedState.occurrenceID,
                      pending.generationID == command.replacementProtectedState.generationID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
            } else if let change = nativeProtected[event.eventID] {
                // nativeProtected contains only exact canonical replay facts
                // (or the current exact composition), never decoded authority.
                let recoveredOffer = change.reason == .restored && change.expected.status != .awaitingDecision
                    && pending.status == .awaitingDecision && pending.generationID != change.expected.generationID
                    && pending.createdAt == pending.updatedAt && pending.askFirst?.initialBoundary == pending.updatedAt
                    && pending.askFirst?.continuingFocusExecutionID == nil
                guard change.replacement == pending,
                      recoveredOffer || (change.expected.status == .awaitingDecision && pending.generationID == change.expected.generationID),
                      pending.occurrenceID == change.expected.occurrenceID,
                      pending.revision == change.expected.revision + 1,
                      receipts.contains(where: { $0.operationID == change.operationID && $0.requestData == (try? M3NativeWire.encode(change)) }) else { throw M3DataRepositoryError.invalidTypedPayload }
            } else if let change = nativeGlobal[event.eventID] {
                guard change.expected.status == .awaitingDecision, change.replacement == pending,
                      pending.status == .closed, pending.generationID == change.expected.generationID,
                      pending.occurrenceID == change.expected.occurrenceID, pending.askFirst == change.expected.askFirst,
                      pending.revision == change.expected.revision + 1,
                      receipts.contains(where: { $0.operationID == change.operationID && $0.requestData == (try? M3NativeWire.encode(change)) }) else { throw M3DataRepositoryError.invalidTypedPayload }
            } else if let cleanup = nativeCleanups[event.eventID] {
                guard cleanup.replacement == pending, cleanup.expected.status == .awaitingDecision,
                      pending.generationID == cleanup.expected.generationID,
                      pending.occurrenceID == cleanup.expected.occurrenceID,
                      pending.askFirst == cleanup.expected.askFirst,
                      pending.revision == cleanup.expected.revision + 1,
                      pending.updatedAt == cleanup.boundary,
                      pending.status == (cleanup.classification == .away ? .interruptedByAway : .closed),
                      receipts.contains(where: { $0.operationID == cleanup.operationID && $0.requestData == (try? M3NativeWire.encode(cleanup)) }) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            } else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        for (event, outcome) in outcomes {
            if let change = nativeGlobal.values.first(where: { $0.outcomeEventID == event.eventID }) {
                guard change.outcome == outcome, event.kind == M3AskFirstOutcomeEvent.eventKind,
                      event.idempotencyKey == change.outcomeEventID, event.occurredAt == change.replacement.updatedAt,
                      event.payload == (try M3NativeWire.encode(change.outcome)) else { throw M3DataRepositoryError.invalidTypedPayload }
                continue
            }
            if let native = nativeOutcomes[event.eventID] {
                guard event.kind == M3NativeProtectedRest.outcomeKind, native.ask == outcome,
                      event.payload == (try M3NativeWire.encode(native)) else { throw M3DataRepositoryError.invalidTypedPayload }
                continue
            }
            guard let source = commandsByOutcomeID[event.eventID],
                  let expected = source.command.expectedPending,
                  let details = expected.askFirst else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            let command = source.command
            let batchBoundaries = try Self.validateAskFirstMissedRestBatch(
                command: command, occurrences: plannedOccurrences,
                actuals: actualIntervals, pendingHistory: pendingHistory, outcomes: outcomes,
                workday: actualIntervals.first(where: {
                    $0.executionID == command.expectedExecutionID
                })?.workdaySnapshot
            )
            let expectedGenerationID: UUID
            let expectedOccurrenceID: UUID
            let expectedInitialBoundary: Date
            let expectedResolvedAt: Date
            let expectedOutcomeKind: M3AskFirstOutcomeKind
            let expectedContinuingFocusID: UUID?
            if let additionalIndex = source.additionalIndex {
                guard let missedRests = command.observedMissedRestOccurrences,
                      missedRests.indices.contains(additionalIndex),
                      batchBoundaries.indices.contains(additionalIndex + 1) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let missed = missedRests[additionalIndex]
                guard !pendingHistory.contains(where: {
                    $0.1.generationID == missed.generationID
                        || $0.1.occurrenceID == missed.occurrenceID
                }) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                expectedGenerationID = missed.generationID
                expectedOccurrenceID = missed.occurrenceID
                expectedInitialBoundary = missed.startsAt
                expectedResolvedAt = batchBoundaries[additionalIndex + 1]
                expectedOutcomeKind = .missedNoResponse
                expectedContinuingFocusID = details.continuingFocusExecutionID
            } else {
                guard let kind = command.effect.outcomeKind else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                expectedGenerationID = expected.generationID
                expectedOccurrenceID = expected.occurrenceID
                expectedInitialBoundary = details.initialBoundary
                expectedResolvedAt = batchBoundaries.first ?? command.reading.wallTime
                expectedOutcomeKind = kind
                expectedContinuingFocusID = details.continuingFocusExecutionID
            }
            guard event.idempotencyKey == event.eventID,
                  event.occurredAt == (command.observedAt ?? command.reading.wallTime),
                  outcome.generationID == expectedGenerationID,
                  outcome.occurrenceID == expectedOccurrenceID,
                  outcome.kind == expectedOutcomeKind,
                  outcome.initialBoundary == expectedInitialBoundary,
                  outcome.resolvedAt == expectedResolvedAt,
                  outcome.continuingFocusExecutionID == expectedContinuingFocusID else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            if source.additionalIndex == nil {
                let generationHistory = pendingHistory.filter { $0.1.generationID == outcome.generationID }
                guard let latest = generationHistory.max(by: { $0.1.revision < $1.1.revision })?.1 else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                switch command.effect {
                case .replaceAdjacentRest:
                    guard latest.status == .awaitingDecision,
                          let replacementDetails = command.replacementPending.askFirst,
                          replacementDetails.targetKind == .rest,
                          replacementDetails.initialBoundary == outcome.resolvedAt,
                          replacementDetails.continuingFocusExecutionID == details.continuingFocusExecutionID,
                          command.replacementPending.generationID != outcome.generationID else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                case .start, .skip, .expireIdle, .closeAtNextFocus, .closeAtTrackingEnd:
                    guard latest.status == .closed else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                case .offer, .hide, .finalRetry:
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            } else if command.effect != .closeAtNextFocus && command.effect != .closeAtTrackingEnd {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            switch outcome.kind {
            case .started, .skipped:
                guard source.additionalIndex == nil,
                      outcome.resolvedAt < details.occurrenceEndsAt else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .expiredNoResponse:
                guard source.additionalIndex == nil,
                      outcome.resolvedAt == details.occurrenceEndsAt,
                      details.continuingFocusExecutionID == nil else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case .missedNoResponse:
                if let additionalIndex = source.additionalIndex {
                    guard let missed = command.observedMissedRestOccurrences?[additionalIndex],
                          outcome.resolvedAt >= missed.endsAt,
                          details.continuingFocusExecutionID != nil else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                } else if outcome.resolvedAt < details.occurrenceEndsAt
                    || details.continuingFocusExecutionID == nil || details.targetKind != .rest {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        }
        guard Set(outcomes.map { $0.1.generationID }).count == outcomes.count else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
    }

    private static func validatePlanned(
        _ occurrences: [M3PlannedOccurrence]
    ) throws {
        guard Set(occurrences.map(\.occurrenceID)).count == occurrences.count
        else {
            throw M3DataRepositoryError.duplicatePlannedOccurrenceID
        }
        for occurrence in occurrences {
            guard
                occurrence.planRevision >= 0,
                SelectedDayPlanDate(iso8601Date: occurrence.dateKey) != nil,
                occurrence.endsAt > occurrence.startsAt,
                TimeZone(identifier: occurrence.anchorTimeZoneIdentifier) != nil
            else {
                throw M3DataRepositoryError.invalidPlannedOccurrence
            }
        }
        let ordered = occurrences.sorted { $0.startsAt < $1.startsAt }
        for (first, second) in zip(ordered, ordered.dropFirst()) {
            if second.startsAt < first.endsAt {
                throw M3DataRepositoryError.plannedOverlap
            }
        }
    }

    private static func validateActual(
        _ intervals: [M3ActualInterval]
    ) throws {
        guard Set(intervals.map(\.executionID)).count == intervals.count else {
            throw M3DataRepositoryError.duplicateExecutionID
        }
        let open = intervals.filter { $0.endedAt == nil }
        guard open.count <= 1 else {
            throw M3DataRepositoryError.multipleOpenActualIntervals
        }
        for interval in intervals {
            if let endedAt = interval.endedAt, endedAt <= interval.startedAt {
                throw M3DataRepositoryError.invalidActualInterval
            }
            if interval.provenanceKind == .manual,
               interval.plannedOccurrenceID != nil || interval.provenancePayload != nil {
                throw M3DataRepositoryError.invalidActualInterval
            }
            if interval.provenanceKind == .selectedDayPlan,
               interval.plannedOccurrenceID == nil {
                throw M3DataRepositoryError.invalidActualInterval
            }
            if [.routine, .schedule].contains(interval.provenanceKind),
               interval.provenancePayload == nil {
                throw M3DataRepositoryError.invalidActualInterval
            }
            guard !interval.reasonCode.isEmpty else {
                throw M3DataRepositoryError.invalidActualInterval
            }
            if let workday = interval.workdaySnapshot {
                guard workday.ruleRevision >= 0,
                      SelectedDayPlanDate(
                        iso8601Date: workday.localDayKey
                      ) != nil,
                      workday.endsAt > workday.startsAt,
                      TimeZone(
                        identifier: workday.timeZoneIdentifier
                      ) != nil else {
                    throw M3DataRepositoryError.invalidActualInterval
                }
            }
        }
        let ordered = intervals.sorted { $0.startedAt < $1.startedAt }
        for (first, second) in zip(ordered, ordered.dropFirst()) {
            if first.endedAt == nil || second.startedAt < first.endedAt! {
                throw M3DataRepositoryError.actualOverlap
            }
        }
    }

    private static func sameActualIdentity(
        _ lhs: M3ActualInterval,
        _ rhs: M3ActualInterval
    ) -> Bool {
        lhs.executionID == rhs.executionID
            && lhs.kind == rhs.kind
            && lhs.startedAt == rhs.startedAt
            && lhs.plannedOccurrenceID == rhs.plannedOccurrenceID
            && lhs.provenanceKind == rhs.provenanceKind
            && lhs.provenancePayload == rhs.provenancePayload
            && lhs.reasonCode == rhs.reasonCode
            && lhs.evidencePayload == rhs.evidencePayload
            && lhs.workdaySnapshot == rhs.workdaySnapshot
    }

    private static func validateLifecycle(
        _ intervals: [M3LifecycleInterval]
    ) throws {
        guard Set(intervals.map(\.intervalID)).count == intervals.count,
              intervals.filter({ $0.endedAt == nil }).count <= 1 else {
            throw M3DataRepositoryError.invalidLifecycleInterval
        }
        for interval in intervals {
            guard !interval.reasonCode.isEmpty,
                  interval.endedAt == nil
                    || interval.endedAt! > interval.startedAt else {
                throw M3DataRepositoryError.invalidLifecycleInterval
            }
        }
        let ordered = intervals.sorted { $0.startedAt < $1.startedAt }
        for (first, second) in zip(ordered, ordered.dropFirst()) {
            if first.endedAt == nil || second.startedAt < first.endedAt! {
                throw M3DataRepositoryError.invalidLifecycleInterval
            }
        }
    }

    private static func validateActionEvents(_ events: [M3ActionEvent]) throws {
        guard Set(events.map(\.eventID)).count == events.count,
              Set(events.map(\.idempotencyKey)).count == events.count,
              events.allSatisfy({ !$0.kind.isEmpty }) else {
            throw M3DataRepositoryError.invalidActionEvent
        }
        _ = try M3RestExtensionLedger.commands(in: events)
    }

    private static func validateRestExtensionLedger(
        _ events: [M3ActionEvent],
        receipts: [M3ActionReceipt],
        actualIntervals: [M3ActualInterval]
    ) throws {
        let commands = try M3RestExtensionLedger.commands(in: events)
        let commandReceipts = receipts.compactMap { receipt -> M3ActionReceipt? in
            guard (try? decoder.decode(
                M3RestExtensionCommand.self,
                from: receipt.requestData
            )) != nil else {
                return nil
            }
            return receipt
        }
        guard commands.count == commandReceipts.count else {
            throw M3DataRepositoryError.invalidRestExtension
        }

        let receiptsByID = Dictionary(uniqueKeysWithValues: commandReceipts.map {
            ($0.operationID, $0)
        })
        let eventsByID = Dictionary(uniqueKeysWithValues: events
            .filter { $0.kind == M3RestExtensionCommand.eventKind }
            .map { ($0.eventID, $0) })
        for command in commands {
            try command.validateShape()
            guard let receipt = receiptsByID[command.operationID],
                  let event = eventsByID[command.operationID],
                  let payload = event.payload,
                  payload == receipt.requestData,
                  let receiptCommand = try? decoder.decode(
                      M3RestExtensionCommand.self,
                      from: receipt.requestData
                  ),
                  receiptCommand == command else {
                throw M3DataRepositoryError.invalidRestExtension
            }
            let result = try decoder.decode(
                M3RestExtensionReceipt.self,
                from: receipt.resultData
            )
            guard receipt.operationID == command.operationID,
                  result == command.receipt else {
                throw M3DataRepositoryError.invalidRestExtension
            }
            if let actual = actualIntervals.first(where: {
                $0.executionID == command.executionID
            }) {
                guard actual.kind == .rest,
                      actual.startedAt == command.actualStartedAt,
                      actual.plannedOccurrenceID == command.plannedOccurrenceID,
                      actual.workdaySnapshot == command.workday,
                      (actual.endedAt.map { command.at <= $0 } ?? true) else {
                    throw M3DataRepositoryError.invalidRestExtension
                }
            }
        }

        let executionIDs = Set(commands.map(\.executionID))
        for executionID in executionIDs {
            _ = try M3RestExtensionLedger.progress(for: executionID, in: events)
        }
    }

    private static func validateRestExtensionWorkday(
        _ workday: M3WorkdaySnapshot,
        configurationData: Data
    ) throws {
        guard let date = SelectedDayPlanDate(iso8601Date: workday.localDayKey),
              let fallbackTimeZone = TimeZone(identifier: workday.timeZoneIdentifier) else {
            throw M3DataRepositoryError.invalidRestExtension
        }
        let configuration: GentleLoopConfiguration
        do {
            configuration = try decoder.decode(
                GentleLoopConfiguration.self,
                from: configurationData
            )
            try configuration.validate()
        } catch {
            throw M3DataRepositoryError.invalidRestExtension
        }
        let match: WorkWindowMatch?
        do {
            match = try configuration.workWindow(
                on: date,
                fallbackTimeZone: fallbackTimeZone
            )
        } catch {
            throw M3DataRepositoryError.invalidRestExtension
        }
        guard let match,
              match.localDayKey == workday.localDayKey,
              match.ruleID == workday.ruleID,
              match.ruleRevision == workday.ruleRevision,
              match.startAt == workday.startsAt,
              match.endAt == workday.endsAt,
              match.timeZoneIdentifier == workday.timeZoneIdentifier else {
            throw M3DataRepositoryError.staleRestExtension
        }
    }

    private static func restExtensionBaseEnd(
        for actual: M3ActualInterval,
        occurrences: [M3PlannedOccurrence],
        receipts: [M3ActionReceipt]
    ) throws -> Date {
        guard let workday = actual.workdaySnapshot else {
            throw M3DataRepositoryError.invalidRestExtension
        }
        if let occurrenceID = actual.plannedOccurrenceID {
            guard let occurrence = occurrences.first(where: {
                $0.occurrenceID == occurrenceID
            }),
            M3RuntimeTransitionContext.isEligibleBoundRestStart(
                actual,
                occurrence: occurrence,
                receipts: receipts
            ),
            occurrence.dateKey == workday.localDayKey else {
                throw M3DataRepositoryError.staleRestExtension
            }
            return occurrence.endsAt
        }
        return occurrences.filter {
            $0.dateKey == workday.localDayKey
                && $0.startsAt > actual.startedAt
        }.map(\.startsAt).min() ?? workday.endsAt
    }

    private static func validateDeviceIdentities(
        _ identities: [M3DeviceIdentity]
    ) throws {
        guard Set(identities.map(\.deviceID)).count == identities.count else {
            throw M3DataRepositoryError.invalidDeviceIdentity
        }
    }

    private static func validateSessionRetention(_ data: Data?, retention: M3RetentionState?) throws {
        try validateRetention(retention)
        guard let retention, let data else { return }
        let snapshot: SessionSnapshot
        do {
            snapshot = try decoder.decode(SessionSnapshot.self, from: data)
            try FileSessionSnapshotStore.validate(snapshot)
        } catch { throw M3DataRepositoryError.invalidTypedPayload }
        if M3HistoryRetention.containsEligibleSessionHistory(snapshot.state, cutoff: retention.historyClearedBefore) {
            throw M3DataRepositoryError.invalidRetentionState
        }
        // The caller persists its original bytes. This rejects known history;
        // it neither rewrites ignored fields nor certifies opaque content.
    }

    private static func validateActualRetention(
        _ intervals: [M3ActualInterval], retention: M3RetentionState?
    ) throws {
        try validateRetention(retention)
        if let retention, intervals.contains(where: {
            M3HistoryRetention.eligible($0, cutoff: retention.historyClearedBefore)
        }) {
            throw M3DataRepositoryError.invalidRetentionState
        }
    }

    private static func validateRetention(_ state: M3RetentionState?) throws {
        guard let state else { return }
        guard state.historyClearedBefore.timeIntervalSinceReferenceDate.isFinite,
              state.configurationRevision >= 0,
              TimeZone(identifier: state.sampledTimeZoneIdentifier) != nil,
              !state.resolutionCode.isEmpty else {
            throw M3DataRepositoryError.invalidRetentionState
        }
    }

    private static func workday(
        for date: SelectedDayPlanDate,
        configuration: GentleLoopConfiguration
    ) throws -> SelectedDayPlanWorkday {
        try configuration.workday(for: date)
    }

    private static func instant(
        date: SelectedDayPlanDate,
        minute: Int,
        timeZoneIdentifier: String
    ) throws -> Date {
        guard let zone = TimeZone(identifier: timeZoneIdentifier) else {
            throw M3DataRepositoryError.inconsistentPlanProjection
        }
        do { return try SelectedDayPlanTime.instant(on: date, minute: minute, in: zone) }
        catch { throw M3DataRepositoryError.inconsistentPlanProjection }
    }

    private static func makeModelV3() -> NSManagedObjectModel {
        let model = makeModelV2()
        model.versionIdentifiers = ["M3DataV3"]
        let metadata = model.entities.first { $0.name == Entity.metadata }!
        // V1 enabled inferred automatic migration. Merely adding paired fields
        // allowed that old binary to erase them before its validation failed.
        // This private discriminator cannot infer back to V1's integer type.
        (metadata.properties.first { $0.name == "schemaVersion" } as! NSAttributeDescription).attributeType = .binaryDataAttributeType
        let root = NSAttributeDescription(); root.name = "managedRootID"; root.attributeType = .UUIDAttributeType; root.isOptional = false
        let epoch = NSAttributeDescription(); epoch.name = "managedRootEpoch"; epoch.attributeType = .integer64AttributeType; epoch.isOptional = false
        metadata.properties += [root, epoch]
        return model
    }

    private static func makeModelV2() -> NSManagedObjectModel {
        let model = makeModelV1()
        model.versionIdentifiers = ["M3DataV2"]
        model.entitiesByName[Entity.actual]?.uniquenessConstraints = [["executionID"]]
        return model
    }

    // Immutable migration source: keep the shipped V1 entity hashes intact.
    private static func makeModelV1() -> NSManagedObjectModel {
        let model = NSManagedObjectModel()
        model.versionIdentifiers = ["M3DataV1"]
        model.entities = [
            entity(Entity.plan, [
                attribute("occurrenceID", .UUIDAttributeType, optional: false),
                attribute("dateKey", .stringAttributeType, optional: false),
                attribute("planRevision", .integer64AttributeType, optional: false),
                attribute("kind", .stringAttributeType, optional: false),
                attribute("startsAt", .dateAttributeType, optional: false),
                attribute("endsAt", .dateAttributeType, optional: false),
                attribute(
                    "anchorTimeZoneIdentifier",
                    .stringAttributeType,
                    optional: false
                ),
            ], uniqueness: [["occurrenceID"]]),
            entity(Entity.actual, [
                attribute("executionID", .UUIDAttributeType, optional: false),
                attribute("kind", .stringAttributeType, optional: false),
                attribute("startedAt", .dateAttributeType, optional: false),
                attribute("endedAt", .dateAttributeType, optional: true),
                attribute(
                    "plannedOccurrenceID",
                    .UUIDAttributeType,
                    optional: true
                ),
                attribute("provenanceKind", .stringAttributeType, optional: false),
                attribute("provenancePayload", .binaryDataAttributeType, optional: true),
                attribute("reasonCode", .stringAttributeType, optional: false),
                attribute("evidencePayload", .binaryDataAttributeType, optional: true),
                attribute("workdaySnapshot", .binaryDataAttributeType, optional: true),
            ], uniqueness: [["executionID"], ["plannedOccurrenceID"]]),
            entity(Entity.runtime, [
                attribute("singletonKey", .stringAttributeType, optional: false),
                attribute("deviceID", .UUIDAttributeType, optional: false),
                attribute("configuration", .binaryDataAttributeType, optional: false),
                attribute("session", .binaryDataAttributeType, optional: true),
                attribute("onboarding", .binaryDataAttributeType, optional: true),
                attribute("activeExecutionID", .UUIDAttributeType, optional: true),
                attribute("sessionRevision", .integer64AttributeType, optional: false),
            ], uniqueness: [["singletonKey"]]),
            entity(Entity.planDocument, [
                attribute("dateKey", .stringAttributeType, optional: false),
                attribute("payload", .binaryDataAttributeType, optional: false),
            ], uniqueness: [["dateKey"]]),
            entity(Entity.reminderDocument, [
                attribute("dateKey", .stringAttributeType, optional: false),
                attribute("payload", .binaryDataAttributeType, optional: false),
            ], uniqueness: [["dateKey"]]),
            entity(Entity.receipt, [
                attribute("operationID", .UUIDAttributeType, optional: false),
                attribute("requestData", .binaryDataAttributeType, optional: false),
                attribute("resultData", .binaryDataAttributeType, optional: false),
            ], uniqueness: [["operationID"]]),
            entity(Entity.lifecycle, [
                attribute("intervalID", .UUIDAttributeType, optional: false),
                attribute("kind", .stringAttributeType, optional: false),
                attribute("startedAt", .dateAttributeType, optional: false),
                attribute("endedAt", .dateAttributeType, optional: true),
                attribute("reasonCode", .stringAttributeType, optional: false),
                attribute("evidencePayload", .binaryDataAttributeType, optional: true),
            ], uniqueness: [["intervalID"]]),
            entity(Entity.actionEvent, [
                attribute("eventID", .UUIDAttributeType, optional: false),
                attribute("idempotencyKey", .UUIDAttributeType, optional: false),
                attribute("occurredAt", .dateAttributeType, optional: false),
                attribute("kind", .stringAttributeType, optional: false),
                attribute("payload", .binaryDataAttributeType, optional: true),
            ], uniqueness: [["eventID"], ["idempotencyKey"]]),
            entity(Entity.deviceIdentity, [
                attribute("deviceID", .UUIDAttributeType, optional: false),
                attribute("createdAt", .dateAttributeType, optional: false),
            ], uniqueness: [["deviceID"]]),
            entity(Entity.retention, [
                attribute("singletonKey", .stringAttributeType, optional: false),
                attribute("historyClearedBefore", .dateAttributeType, optional: false),
                attribute("sampledTimeZoneIdentifier", .stringAttributeType, optional: false),
                attribute("configurationRevision", .integer64AttributeType, optional: false),
                attribute("resolutionCode", .stringAttributeType, optional: false),
            ], uniqueness: [["singletonKey"]]),
            entity(Entity.planProposal, [
                attribute("proposalID", .UUIDAttributeType, optional: false),
                attribute("payload", .binaryDataAttributeType, optional: false),
            ], uniqueness: [["proposalID"]]),
            entity(Entity.quarantine, [
                attribute("recordID", .UUIDAttributeType, optional: false),
                attribute("sourceName", .stringAttributeType, optional: false),
                attribute("reason", .stringAttributeType, optional: false),
                attribute("payload", .binaryDataAttributeType, optional: false),
            ], uniqueness: [["recordID"]]),
            entity(Entity.metadata, [
                attribute("singletonKey", .stringAttributeType, optional: false),
                attribute("schemaVersion", .integer64AttributeType, optional: false),
                attribute(
                    "legacyMigrationCompletedAt",
                    .dateAttributeType,
                    optional: true
                ),
                attribute(
                    "legacyBackupPath",
                    .stringAttributeType,
                    optional: true
                ),
                attribute(
                    "migrationSessionID",
                    .UUIDAttributeType,
                    optional: true
                ),
            ], uniqueness: [["singletonKey"]]),
        ]
        return model
    }

    private static func entity(
        _ name: String,
        _ properties: [NSAttributeDescription],
        uniqueness: [[String]] = []
    ) -> NSEntityDescription {
        let entity = NSEntityDescription()
        entity.name = name
        entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        entity.properties = properties
        entity.uniquenessConstraints = uniqueness
        return entity
    }

    private static func attribute(
        _ name: String,
        _ type: NSAttributeType,
        optional: Bool
    ) -> NSAttributeDescription {
        let attribute = NSAttributeDescription()
        attribute.name = name
        attribute.attributeType = type
        attribute.isOptional = optional
        return attribute
    }

    private enum Entity {
        static let plan = "M3PlanOccurrence"
        static let actual = "M3ActualInterval"
        static let planDocument = "M3PlanDocument"
        static let reminderDocument = "M3ReminderDocument"
        static let runtime = "M3RuntimeState"
        static let receipt = "M3ActionReceipt"
        static let lifecycle = "M3LifecycleInterval"
        static let actionEvent = "M3ActionEvent"
        static let deviceIdentity = "M3DeviceIdentity"
        static let retention = "M3RetentionState"
        static let planProposal = "M3PlanProposal"
        static let quarantine = "M3QuarantineRecord"
        static let metadata = "M3StoreMetadata"
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private static let decoder = JSONDecoder()
}

#if DEBUG
private struct A17RepositoryObservation {
    let runtimeObject: NSManagedObject
    let runtime: M3RuntimeState
    let snapshot: M3DataSnapshot
    let openActualObject: NSManagedObject?
    let openActual: M3ActualInterval?
    let configuration: GentleLoopConfiguration
    let origin: A17LifecycleLabOrigin
    let checkpoint: A17LastValidCheckpoint?
    let markerBytes: Data?
}

extension CoreDataM3DataRepository: A17LifecycleRecoveryApplying {
    /// A18-1's only new mutation: typed tracking-end close plus a running,
    /// no-open checkpoint and receipt. There is exactly one context save.
    func applyA18TrackingEnd(_ command: A18TrackingEndCommand,
                            fault: A18CheckpointFault = .none) throws -> A18TrackingEndReceipt {
        let requestData = try command.requestData()
        let result: A18TrackingEndReceipt = try performMutation {
            if let saved = try self.fetchOne(named: Entity.receipt,
                predicate: NSPredicate(format: "operationID == %@", command.operationID as CVarArg)) {
                guard saved.value(forKey: "requestData") as? Data == requestData,
                      let bytes = saved.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(A18TrackingEndReceipt.self, from: bytes)
            }
            if case .beforeMutation = fault { throw A18CheckpointError.injectedBeforeMutation }
            try command.validateShape()
            guard let context = command.transition.runtimeContext,
                  case let .execution(executionID) = context.expectedPredecessor,
                  let configuration = Data(base64Encoded: context.configurationToken) else {
                throw A18CheckpointError.invalidCommand
            }
            let observed = try self.observeA17Context(
                expectedRevision: command.expectedRevision,
                expectedDeviceID: context.deviceID,
                expectedConfiguration: configuration,
                expectedOpenExecutionID: executionID, expectedOpenKind: .focus,
                expectedCheckpointID: command.expectedCheckpointID,
                expectedMarkerBytes: command.expectedMarkerBytes, now: command.transition.at
            )
            guard let actual = observed.openActual,
                  actual.kind == .focus, actual.startedAt >= context.coverageStartAt,
                  actual.startedAt < command.transition.at,
                  actual.workdaySnapshot == M3WorkdaySnapshot(
                    ruleID: context.coverageRuleID, ruleRevision: context.coverageRuleRevision,
                    localDayKey: context.coverageLocalDayKey, startsAt: context.coverageStartAt,
                    endsAt: context.coverageEndAt, timeZoneIdentifier: context.coverageTimeZoneIdentifier),
                  observed.snapshot.lifecycleIntervals.allSatisfy({ $0.endedAt != nil }),
                  let priorCheckpoint = observed.checkpoint, priorCheckpoint.isUsable(),
                  priorCheckpoint.openExecutionID == executionID, priorCheckpoint.openKind == .focus,
                  priorCheckpoint.at <= command.transition.at,
                  let priorMarker = try? Self.decoder.decode(A17LifecycleMarker.self, from: command.expectedMarkerBytes),
                  priorMarker.version == A17LifecycleMarker.currentVersion,
                  priorMarker.state == .running,
                  priorMarker.changedAt == priorCheckpoint.at,
                  priorMarker.sessionID == priorCheckpoint.sessionID,
                  command.marker.sessionID == priorMarker.sessionID else {
                throw A18CheckpointError.unsupportedState
            }
            try self.validateRuntimeContext(context, transition: command.transition,
                current: observed.openActualObject, runtime: observed.runtimeObject)
            let captured = try A17HistoricalSnapshotBuilder.capture(from: observed.snapshot, at: command.transition.at)
            guard A17HistoricalSnapshotBuilder.sameScheduleContent(command.checkpoint.historicalDays, captured) else {
                throw A17LifecycleRecoveryStoreError.invalidCheckpoint
            }
            let ids = Set([command.operationID, command.markerEventID, command.checkpoint.id])
            guard !observed.snapshot.actionEvents.contains(where: {
                ids.contains($0.eventID) || ids.contains($0.idempotencyKey)
            }) else { throw M3DataRepositoryError.invalidActionEvent }

            try self.closeA17ActualAndAway(at: command.transition.at, observed: observed)
            try self.latchPlanLocks(at: command.transition.at)
            self.insert(M3ActionEvent(eventID: command.markerEventID, idempotencyKey: command.markerEventID,
                occurredAt: command.transition.at, kind: A17LifecycleEventKind.marker,
                payload: try Self.encoder.encode(A17LifecycleMarkerEnvelope(
                    storeRevision: command.expectedRevision + 1,
                    markerBytes: Self.encoder.encode(command.marker)))))
            self.insert(M3ActionEvent(eventID: command.checkpoint.id, idempotencyKey: command.checkpoint.id,
                occurredAt: command.transition.at, kind: A17LifecycleEventKind.checkpoint,
                payload: try Self.encoder.encode(command.checkpoint)))
            observed.runtimeObject.setValue(nil, forKey: "activeExecutionID")
            observed.runtimeObject.setValue(Int64(command.expectedRevision + 1), forKey: "sessionRevision")
            let receipt = A18TrackingEndReceipt(operationID: command.operationID,
                resultingRevision: command.expectedRevision + 1, closedExecutionID: executionID,
                markerEventID: command.markerEventID, checkpointID: command.checkpoint.id)
            self.insert(M3ActionReceipt(operationID: command.operationID,
                requestData: requestData, resultData: try Self.encoder.encode(receipt)))
            try Self.validateSnapshot(self.snapshotOnContext())
            if case .beforeSave = fault { throw A18CheckpointError.injectedBeforeSave }
            return receipt
        }
        if case .afterCommitAcknowledgement = fault { throw A18CheckpointError.acknowledgementLost }
        return result
    }

    func recordEvidence(
        _ command: A17LifecycleEvidenceCommand
    ) throws -> A17LifecycleEvidenceReceipt {
        let requestData = try command.receiptRequestData()
        return try performMutation {
            if let saved = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(format: "operationID == %@", command.operationID as CVarArg)
            ) {
                guard saved.value(forKey: "requestData") as? Data == requestData,
                      let resultData = saved.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(A17LifecycleEvidenceReceipt.self, from: resultData)
            }

            try command.validateShape()
            let observed = try self.observeA17Context(
                expectedRevision: command.expectedRevision,
                expectedDeviceID: command.expectedDeviceID,
                expectedConfiguration: command.expectedConfiguration,
                expectedOpenExecutionID: command.expectedOpenExecutionID,
                expectedOpenKind: command.expectedOpenKind,
                expectedCheckpointID: command.expectedCheckpointID,
                expectedMarkerBytes: command.expectedMarkerBytes,
                now: command.now
            )
            guard command.operationID != command.markerEventID,
                  !observed.snapshot.actionEvents.contains(where: {
                      $0.eventID == command.markerEventID
                          || $0.idempotencyKey == command.markerEventID
                  }) else {
                throw M3DataRepositoryError.invalidActionEvent
            }

            let nextRevision = command.expectedRevision + 1
            var closedExecutionID: UUID?
            var activeExecutionID = observed.openActual?.executionID
            switch command.write {
            case let .checkpoint(marker, checkpoint):
                let capturedDays = try A17HistoricalSnapshotBuilder.capture(
                    from: observed.snapshot,
                    at: command.now
                )
                guard A17HistoricalSnapshotBuilder.sameScheduleContent(
                    checkpoint.historicalDays,
                    capturedDays
                ) else {
                    throw A17LifecycleRecoveryStoreError.invalidCheckpoint
                }
                if marker.state != .running {
                    try self.closeA17ActualAndAway(at: command.now, observed: observed)
                    closedExecutionID = observed.openActual?.executionID
                    activeExecutionID = nil
                }
                let markerBytes = try Self.encoder.encode(marker)
                self.insert(M3ActionEvent(
                    eventID: command.markerEventID,
                    idempotencyKey: command.markerEventID,
                    occurredAt: command.now,
                    kind: A17LifecycleEventKind.marker,
                    payload: try Self.encoder.encode(A17LifecycleMarkerEnvelope(
                        storeRevision: nextRevision,
                        markerBytes: markerBytes
                    ))
                ))
                self.insert(M3ActionEvent(
                    eventID: checkpoint.id,
                    idempotencyKey: checkpoint.id,
                    occurredAt: command.now,
                    kind: A17LifecycleEventKind.checkpoint,
                    payload: try Self.encoder.encode(checkpoint)
                ))
            case let .markerBytes(bytes):
                self.insert(M3ActionEvent(
                    eventID: command.markerEventID,
                    idempotencyKey: command.markerEventID,
                    occurredAt: command.now,
                    kind: A17LifecycleEventKind.marker,
                    payload: try Self.encoder.encode(A17LifecycleMarkerEnvelope(
                        storeRevision: nextRevision,
                        markerBytes: bytes
                    ))
                ))
            }

            observed.runtimeObject.setValue(activeExecutionID, forKey: "activeExecutionID")
            observed.runtimeObject.setValue(Int64(nextRevision), forKey: "sessionRevision")
            let result = A17LifecycleEvidenceReceipt(
                operationID: command.operationID,
                resultingRevision: nextRevision,
                markerEventID: command.markerEventID,
                activeExecutionID: activeExecutionID,
                checkpointID: {
                    if case let .checkpoint(_, value) = command.write { return value.id }
                    return command.expectedCheckpointID
                }(),
                closedExecutionID: closedExecutionID
            )
            self.insert(M3ActionReceipt(
                operationID: command.operationID,
                requestData: requestData,
                resultData: try Self.encoder.encode(result)
            ))
            try Self.validateSnapshot(self.snapshotOnContext())
            return result
        }
    }

    func applyRecovery(
        _ command: A17LifecycleRecoveryCommand
    ) throws -> A17LifecycleRecoveryReceipt {
        let requestData = try command.receiptRequestData()
        return try performMutation {
            if let saved = try self.fetchOne(
                named: Entity.receipt,
                predicate: NSPredicate(format: "operationID == %@", command.operationID as CVarArg)
            ) {
                guard saved.value(forKey: "requestData") as? Data == requestData,
                      let resultData = saved.value(forKey: "resultData") as? Data else {
                    throw M3DataRepositoryError.duplicateOperationID
                }
                return try Self.decoder.decode(A17LifecycleRecoveryReceipt.self, from: resultData)
            }

            try command.validateShape()
            let observed = try self.observeA17Context(
                expectedRevision: command.expectedRevision,
                expectedDeviceID: command.expectedDeviceID,
                expectedConfiguration: command.expectedConfiguration,
                expectedOpenExecutionID: command.expectedOpenExecutionID,
                expectedOpenKind: command.expectedOpenKind,
                expectedCheckpointID: command.expectedCheckpointID,
                expectedMarkerBytes: command.expectedMarkerBytes,
                now: command.now
            )
            guard !observed.snapshot.actionEvents.contains(where: {
                $0.eventID == command.recoveryMarkerEventID
                    || $0.eventID == command.recoveryCheckpointID
                    || $0.idempotencyKey == command.recoveryMarkerEventID
                    || $0.idempotencyKey == command.recoveryCheckpointID
            }) else {
                throw M3DataRepositoryError.invalidActionEvent
            }

            if observed.checkpoint == nil, observed.openActual != nil {
                throw A17LifecycleRecoveryStoreError.missingCheckpoint
            }

            let assessment = A17LifecycleEvidenceClassifier.classify(
                markerBytes: observed.markerBytes,
                checkpoint: observed.checkpoint,
                now: command.now
            )
            let currentSchedule = try self.a17CurrentSchedule(
                from: observed.snapshot,
                configuration: observed.configuration,
                at: command.now
            )
            let plan = try A17RecoveryPlanner.makePlan(
                assessment: assessment,
                checkpoint: observed.checkpoint,
                now: command.now,
                currentSchedule: currentSchedule,
                lifecycleIntervals: observed.snapshot.lifecycleIntervals
            )
            try self.validateA17Retention(
                observed.snapshot.retentionState,
                checkpoint: observed.checkpoint,
                plan: plan,
                now: command.now
            )
            try self.validateA17CurrentAway(
                actual: observed.openActual,
                lifecycleIntervals: observed.snapshot.lifecycleIntervals,
                at: command.now
            )

            var closedExecutionID: UUID?
            if let checkpoint = observed.checkpoint,
               let executionID = checkpoint.openExecutionID {
                guard let predecessor = observed.snapshot.actualIntervals.first(where: {
                    $0.executionID == executionID
                }), predecessor.kind == checkpoint.openKind,
                predecessor.startedAt < checkpoint.at,
                predecessor.endedAt.map({ $0 >= checkpoint.at }) ?? true else {
                    throw A17LifecycleRecoveryStoreError.staleCheckpoint
                }
                if predecessor.kind != .away {
                    guard let object = try self.fetchOne(
                        named: Entity.actual,
                        predicate: NSPredicate(format: "executionID == %@", executionID as CVarArg)
                    ) else {
                        throw A17LifecycleRecoveryStoreError.staleCheckpoint
                    }
                    if predecessor.endedAt != checkpoint.at {
                        object.setValue(checkpoint.at, forKey: "endedAt")
                    }
                    closedExecutionID = executionID
                }
            }

            if let currentActual = observed.openActual {
                if currentActual.kind == .away {
                    guard plan.currentTarget == .none(.knownAway) else {
                        throw A17LifecycleRecoveryStoreError.staleCheckpoint
                    }
                } else {
                    guard currentActual.executionID == observed.checkpoint?.openExecutionID,
                          currentActual.kind != .away else {
                        throw A17LifecycleRecoveryStoreError.staleCheckpoint
                    }
                }
            }

            let nextRevision = command.expectedRevision + 1
            var insertedLifecycleIDs: [UUID] = []
            var insertedActualIDs: [UUID] = []
            for segment in plan.gapSegments {
                guard segment.startAt < segment.endAt,
                      segment.startAt >= (observed.snapshot.retentionState?.historyClearedBefore ?? .distantPast) else {
                    throw A17LifecycleRecoveryStoreError.recoveryBlocked
                }
                let classification: M3LifecycleKind = segment.classification == .unknown
                    ? .unknown : .unavailable
                let actualKind: M3ActualKind = segment.classification == .unknown
                    ? .unknown : .unavailable
                let reasonCode = segment.classification == .unknown
                    ? "a17.lifecycle.unknown" : "a17.lifecycle.unavailable"
                let evidence = try Self.encoder.encode(A17RecoverySegmentEvidence(
                    version: 1,
                    checkpointID: observed.checkpoint!.id,
                    classification: segment.classification,
                    reason: assessment.reason
                ))
                let lifecycleID = UUID()
                let executionID = UUID()
                self.insert(M3LifecycleInterval(
                    intervalID: lifecycleID,
                    kind: classification,
                    startedAt: segment.startAt,
                    endedAt: segment.endAt,
                    reasonCode: reasonCode,
                    evidencePayload: evidence
                ))
                self.insert(M3ActualInterval(
                    executionID: executionID,
                    kind: actualKind,
                    startedAt: segment.startAt,
                    endedAt: segment.endAt,
                    plannedOccurrenceID: nil,
                    reasonCode: reasonCode,
                    evidencePayload: evidence,
                    workdaySnapshot: segment.workday
                ))
                insertedLifecycleIDs.append(lifecycleID)
                insertedActualIDs.append(executionID)
            }

            var openedExecutionID: UUID?
            var activeActual = observed.openActual?.kind == .away ? observed.openActual : nil
            if let opening = try self.makeA17CurrentActual(
                for: plan.currentTarget,
                at: command.now,
                configuration: observed.configuration,
                existingOccurrences: observed.snapshot.plannedOccurrences
            ) {
                guard activeActual == nil else {
                    throw A17LifecycleRecoveryStoreError.staleCheckpoint
                }
                self.insert(opening)
                insertedActualIDs.append(opening.executionID)
                openedExecutionID = opening.executionID
                activeActual = opening
            }
            if case .none(.knownAway) = plan.currentTarget {
                guard activeActual?.kind == .away else {
                    throw A17LifecycleRecoveryStoreError.recoveryBlocked
                }
            }

            let historicalDays = try A17HistoricalSnapshotBuilder.capture(
                from: observed.snapshot,
                at: command.now
            )
            let recoveryMarker = A17LifecycleMarker(
                sessionID: command.recoverySessionID,
                state: .running,
                changedAt: command.now
            )
            let recoveryCheckpoint = A17LastValidCheckpoint(
                id: command.recoveryCheckpointID,
                sessionID: command.recoverySessionID,
                storeRevision: nextRevision,
                at: command.now,
                openExecutionID: activeActual?.executionID,
                openKind: activeActual?.kind,
                historicalDays: historicalDays
            )
            let recoveryMarkerBytes = try Self.encoder.encode(recoveryMarker)
            self.insert(M3ActionEvent(
                eventID: command.recoveryMarkerEventID,
                idempotencyKey: command.recoveryMarkerEventID,
                occurredAt: command.now,
                kind: A17LifecycleEventKind.marker,
                payload: try Self.encoder.encode(A17LifecycleMarkerEnvelope(
                    storeRevision: nextRevision,
                    markerBytes: recoveryMarkerBytes
                ))
            ))
            self.insert(M3ActionEvent(
                eventID: recoveryCheckpoint.id,
                idempotencyKey: recoveryCheckpoint.id,
                occurredAt: command.now,
                kind: A17LifecycleEventKind.checkpoint,
                payload: try Self.encoder.encode(recoveryCheckpoint)
            ))
            observed.runtimeObject.setValue(activeActual?.executionID, forKey: "activeExecutionID")
            observed.runtimeObject.setValue(Int64(nextRevision), forKey: "sessionRevision")

            let result = A17LifecycleRecoveryReceipt(
                operationID: command.operationID,
                resultingRevision: nextRevision,
                closedExecutionID: closedExecutionID,
                insertedLifecycleIntervalIDs: insertedLifecycleIDs,
                insertedActualExecutionIDs: insertedActualIDs,
                openedExecutionID: openedExecutionID,
                activeExecutionID: activeActual?.executionID,
                activeKind: activeActual?.kind,
                markerEventID: command.recoveryMarkerEventID,
                checkpointID: recoveryCheckpoint.id,
                plan: plan,
                preservedMarkerBytes: assessment.markerBytesToPreserve
            )
            self.insert(M3ActionReceipt(
                operationID: command.operationID,
                requestData: requestData,
                resultData: try Self.encoder.encode(result)
            ))
            try Self.validateSnapshot(self.snapshotOnContext())
#if DEBUG
            let shouldFail = self.lifecycleFaultLock.withLock { () -> Bool in
                guard self.failNextA17Recovery else { return false }
                self.failNextA17Recovery = false
                return true
            }
            if shouldFail { throw M3DataRepositoryError.storeUnavailable }
#endif
            return result
        }
    }

    private func observeA17Context(
        expectedRevision: Int,
        expectedDeviceID: UUID,
        expectedConfiguration: Data,
        expectedOpenExecutionID: UUID?,
        expectedOpenKind: M3ActualKind?,
        expectedCheckpointID: UUID?,
        expectedMarkerBytes: Data?,
        now: Date
    ) throws -> A17RepositoryObservation {
        let snapshot = try snapshotOnContext()
        try Self.validateSnapshot(snapshot)
        guard let runtimeObject = try fetchOne(named: Entity.runtime, predicate: nil),
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              runtime.sessionRevision == expectedRevision,
              runtime.sessionRevision >= 0,
              runtime.deviceID == expectedDeviceID,
              runtime.configuration == expectedConfiguration,
              runtime.sessionRevision < Int.max else {
            throw M3DataRepositoryError.staleRuntimeRevision
        }
        let configuration: GentleLoopConfiguration
        do {
            configuration = try Self.decoder.decode(
                GentleLoopConfiguration.self,
                from: runtime.configuration
            )
            try configuration.validate()
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        let openActuals = snapshot.actualIntervals.filter { $0.endedAt == nil }
        let openObjects = try fetchActualObjects().filter { $0.value(forKey: "endedAt") == nil }
        guard openActuals.count <= 1,
              openObjects.count == openActuals.count else {
            throw M3DataRepositoryError.multipleOpenActualIntervals
        }
        let openActual = openActuals.first
        guard openActual?.executionID == expectedOpenExecutionID,
              openActual?.kind == expectedOpenKind,
              runtime.activeExecutionID == expectedOpenExecutionID else {
            throw M3DataRepositoryError.staleLifecycleBoundary
        }
        let events = snapshot.actionEvents
        guard try M3PendingPayload.current(in: events) == nil else {
            throw A17LifecycleRecoveryStoreError.pendingStatePresent
        }
        let a17Events = events.filter { $0.kind.hasPrefix("a17.lifecycle.") }
        let originEvents = a17Events.filter { $0.kind == A17LifecycleEventKind.labOrigin }
        guard originEvents.count == 1,
              let originData = originEvents.first?.payload,
              let origin = try? Self.decoder.decode(A17LifecycleLabOrigin.self, from: originData),
              origin.version == A17LifecycleLabOrigin.currentVersion,
              origin.originID == originEvents.first?.eventID,
              origin.deviceID == runtime.deviceID,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }) else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        let checkpointRecord = try A17LifecycleJournal.latestCheckpoint(in: events)
        let checkpoint = checkpointRecord?.checkpoint
        guard checkpoint?.id == expectedCheckpointID else {
            if checkpoint == nil { throw A17LifecycleRecoveryStoreError.missingCheckpoint }
            throw A17LifecycleRecoveryStoreError.staleCheckpoint
        }
        let markerBytes = try A17LifecycleJournal.latestMarkerBytes(in: events)
        guard markerBytes == expectedMarkerBytes else {
            throw A17LifecycleRecoveryStoreError.markerChanged
        }
        if let lastEvidenceTime = a17Events
            .filter({ $0.kind != A17LifecycleEventKind.labOrigin })
            .map(\.occurredAt).max(),
           now < lastEvidenceTime {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        try Self.validateRetention(snapshot.retentionState)
        if let retention = snapshot.retentionState,
           now < retention.historyClearedBefore {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        return A17RepositoryObservation(
            runtimeObject: runtimeObject,
            runtime: runtime,
            snapshot: snapshot,
            openActualObject: openObjects.first,
            openActual: openActual,
            configuration: configuration,
            origin: origin,
            checkpoint: checkpoint,
            markerBytes: markerBytes
        )
    }

    private func closeA17ActualAndAway(
        at now: Date,
        observed: A17RepositoryObservation
    ) throws {
        let openLifecycles = observed.snapshot.lifecycleIntervals.filter { $0.endedAt == nil }
        let openLifecycleObjects = try fetchObjects(named: Entity.lifecycle, predicate: nil)
            .filter { $0.value(forKey: "endedAt") == nil }
        guard openLifecycles.count <= 1,
              openLifecycleObjects.count == openLifecycles.count else {
            throw M3DataRepositoryError.invalidLifecycleInterval
        }
        if let actual = observed.openActual {
            guard let object = observed.openActualObject,
                  now > actual.startedAt else {
                throw M3DataRepositoryError.invalidActualInterval
            }
            if actual.kind == .away {
                guard let lifecycle = openLifecycles.first,
                      let lifecycleObject = openLifecycleObjects.first,
                      lifecycle.kind == .away,
                      let data = lifecycle.evidencePayload,
                      let evidence = try? Self.decoder.decode(M3AwayLifecycleEvidence.self, from: data),
                      evidence.version == M3AwayLifecycleEvidence.currentVersion,
                      let actualData = actual.evidencePayload,
                      let actualEvidence = try? Self.decoder.decode(M3AwayActualEvidence.self, from: actualData),
                      actualEvidence.lifecycleIntervalID == lifecycle.intervalID else {
                    throw M3DataRepositoryError.invalidLifecycleInterval
                }
                lifecycleObject.setValue(now, forKey: "endedAt")
            } else if !openLifecycles.isEmpty {
                throw M3DataRepositoryError.invalidLifecycleInterval
            }
            object.setValue(now, forKey: "endedAt")
        } else if !openLifecycles.isEmpty {
            throw M3DataRepositoryError.invalidLifecycleInterval
        }
    }

    private func a17CurrentSchedule(
        from snapshot: M3DataSnapshot,
        configuration: GentleLoopConfiguration,
        at now: Date
    ) throws -> A17CurrentScheduleSelection? {
        let fallbackIdentifier = snapshot.plannedOccurrences.first?.anchorTimeZoneIdentifier ?? "GMT"
        let zoneIdentifier = configuration.workdayCalendar?.anchorTimeZoneIdentifier
            ?? fallbackIdentifier
        guard let zone = TimeZone(identifier: zoneIdentifier) else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        let day = WorkdayCalendar.date(at: now, in: zone)
        guard let window = try configuration.workWindow(on: day, fallbackTimeZone: zone) else {
            return nil
        }
        return A17CurrentScheduleSelection(
            workday: M3WorkdaySnapshot(
                ruleID: window.ruleID,
                ruleRevision: window.ruleRevision,
                localDayKey: window.localDayKey,
                startsAt: window.startAt,
                endsAt: window.endAt,
                timeZoneIdentifier: window.timeZoneIdentifier
            ),
            plannedOccurrences: snapshot.plannedOccurrences.filter { $0.dateKey == day.storageKey }
        )
    }

    private func makeA17CurrentActual(
        for target: A17CurrentTarget,
        at now: Date,
        configuration: GentleLoopConfiguration,
        existingOccurrences: [M3PlannedOccurrence]
    ) throws -> M3ActualInterval? {
        let kind: M3ActualKind
        let occurrenceID: UUID?
        let workday: M3WorkdaySnapshot
        let reasonCode: String
        switch target {
        case let .focus(id, day):
            kind = .focus; occurrenceID = id; workday = day; reasonCode = "a17.recovered.focus"
        case let .rest(id, day):
            kind = .rest; occurrenceID = id; workday = day; reasonCode = "a17.recovered.rest.onScreen"
        case let .idle(day):
            kind = .idle; occurrenceID = nil; workday = day; reasonCode = "a17.recovered.idle"
        case .none:
            return nil
        }
        try Self.validateLifecycleWorkday(workday, at: now, configuration: configuration)
        if let occurrenceID {
            guard let occurrence = existingOccurrences.first(where: {
                $0.occurrenceID == occurrenceID
            }), occurrence.dateKey == workday.localDayKey,
            (kind == .focus && occurrence.kind == .focus)
                || (kind == .rest && occurrence.kind == .rest),
            occurrence.startsAt <= now, now < occurrence.endsAt else {
                throw A17LifecycleRecoveryStoreError.recoveryBlocked
            }
        } else if kind != .idle {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        return M3ActualInterval(
            executionID: UUID(),
            kind: kind,
            startedAt: now,
            endedAt: nil,
            plannedOccurrenceID: occurrenceID,
            reasonCode: reasonCode,
            workdaySnapshot: workday
        )
    }

    private func validateA17CurrentAway(
        actual: M3ActualInterval?,
        lifecycleIntervals: [M3LifecycleInterval],
        at now: Date
    ) throws {
        let openLifecycle = lifecycleIntervals.first { $0.endedAt == nil }
        if let actual, actual.kind == .away {
            guard let openLifecycle,
                  openLifecycle.kind == .away,
                  let data = openLifecycle.evidencePayload,
                  let evidence = try? Self.decoder.decode(M3AwayLifecycleEvidence.self, from: data),
                  evidence.version == M3AwayLifecycleEvidence.currentVersion,
                  let actualData = actual.evidencePayload,
                  let actualEvidence = try? Self.decoder.decode(M3AwayActualEvidence.self, from: actualData),
                  actualEvidence.lifecycleIntervalID == openLifecycle.intervalID,
                  actual.startedAt <= now else {
                throw A17LifecycleRecoveryStoreError.recoveryBlocked
            }
        } else if openLifecycle != nil {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
    }

    private func validateA17Retention(
        _ retention: M3RetentionState?,
        checkpoint: A17LastValidCheckpoint?,
        plan: A17RecoveryPlan,
        now: Date
    ) throws {
        try Self.validateRetention(retention)
        guard let retention else { return }
        guard now >= retention.historyClearedBefore,
              (checkpoint?.at ?? now) >= retention.historyClearedBefore,
              plan.gapSegments.allSatisfy({ $0.startAt >= retention.historyClearedBefore }) else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        if let checkpoint, let executionID = checkpoint.openExecutionID,
           checkpoint.at == retention.historyClearedBefore,
           let actual = try fetchActual().first(where: { $0.executionID == executionID }),
           actual.startedAt < retention.historyClearedBefore {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
    }
}
#endif
