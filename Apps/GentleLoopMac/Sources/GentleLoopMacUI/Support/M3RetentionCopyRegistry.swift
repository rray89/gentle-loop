import CryptoKit
import Darwin
import Foundation
import GentleLoopCore

/// Producer receipts for a freshly created owned namespace. A catalog ID is
/// not a root admission stamp: the latter is bound separately by maintenance.
/// No API registers an arbitrary observed file as an owned retired copy.
struct M3RetentionCopyRegistry: Codable, Equatable, Sendable {
    static let filename = "history-copy-catalog-v1.json"
    enum Producer: String, Codable, Sendable {
        case legacyBootstrap, ownedExampleSession, ownedExampleStore, managedStore
        var isStore: Bool { self == .ownedExampleStore || self == .managedStore }
    }
    enum State: String, Codable, Sendable { case creating, created, retired }
    struct Member: Codable, Equatable, Sendable {
        let path: String
        let metadata: M3RetentionFileMetadata
        var kind: M3RetentionFileMetadata.Kind { metadata.kind }
    }
    struct Unit: Codable, Equatable, Sendable {
        let id: UUID
        let producer: Producer
        let path: String
        var state: State
        var members: [Member]
        var closedStoreDigests: [String: String]? = nil
    }
    let version: Int
    let catalogID: UUID
    let rootID: UUID
    let epoch: Int
    let creationGeneration: UInt64
    let activeLayoutVersion: Int
    var units: [Unit]
    var seal: String?

    func validate() throws {
        guard [1, 2].contains(version), epoch == StorageRootAdmission.protocolEpoch, creationGeneration == 1,
              activeLayoutVersion == 1, units.count <= 1_024,
              Set(units.map(\.id)).count == units.count,
              Set(units.map(\.path)).count == units.count,
              units.reduce(0, { $0 + $1.members.count }) <= 4_096 else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        var paths = Set<String>()
        for unit in units {
            guard version == 1 ? unit.producer != .managedStore
                : ![.ownedExampleSession, .ownedExampleStore].contains(unit.producer) else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            guard Self.validPath(unit.path), !unit.members.isEmpty || unit.state == .creating,
                  unit.members.allSatisfy({ member in
                      Self.validPath(member.path) && [.regular, .directory].contains(member.kind)
                          && (member.kind == .directory || member.metadata.links == 1)
                          && member.metadata.size >= 0
                          && (0..<1_000_000_000).contains(member.metadata.modifiedNanoseconds)
                          && (0..<1_000_000_000).contains(member.metadata.changedNanoseconds)
                          && (member.path == unit.path || member.path.hasPrefix(unit.path + "/")
                              || (unit.producer.isStore && member.path.hasPrefix(unit.path + "-")))
                          && paths.insert(member.path).inserted
                  }) else { throw M3HistoryRetentionError.unsafeEvidence }
            switch unit.producer {
            case .legacyBootstrap:
                guard unit.closedStoreDigests == nil else { throw M3HistoryRetentionError.unsafeEvidence }
                guard unit.path.hasPrefix("legacy-json-backups/"), unit.path.split(separator: "/").count == 2,
                      M3RetentionCopyInventory.validGeneration((unit.path as NSString).lastPathComponent),
                      unit.path.hasSuffix("-" + unit.id.uuidString),
                      unit.state == .creating || unit.members.contains(where: { $0.path == unit.path && $0.kind == .directory }) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
            case .ownedExampleSession:
                guard unit.closedStoreDigests == nil else { throw M3HistoryRetentionError.unsafeEvidence }
                guard unit.path == "session-v1.corrupt-example.json",
                      unit.state == .creating || (unit.members.count == 1 && unit.members.first?.path == unit.path
                          && unit.members.first?.kind == .regular) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
            case .ownedExampleStore, .managedStore:
                guard unit.path == "gentle-loop-v1.sqlite.pre-v2-\(unit.id.uuidString).sqlite",
                      unit.state == .creating || unit.members.contains(where: { $0.path == unit.path }),
                      unit.members.allSatisfy({ $0.kind == .regular &&
                          [unit.path, unit.path + "-wal", unit.path + "-shm", unit.path + "-journal"].contains($0.path) }) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                if unit.state == .retired {
                    guard let digests = unit.closedStoreDigests,
                          Set(digests.keys) == Set(unit.members.map(\.path)),
                          digests.values.allSatisfy(M3HistoryCopyJournal.digest) else { throw M3HistoryRetentionError.unsafeEvidence }
                } else if unit.closedStoreDigests != nil { throw M3HistoryRetentionError.unsafeEvidence }
            }
        }
    }

    static func load(at root: URL) throws -> Self? {
        guard try FileManager.default.contentsOfDirectory(atPath: root.path).contains(filename) else { return nil }
        let bytes = try read(root.appending(path: filename))
        let value = try M3RetentionPayloadInspection.strictDecode(Self.self, from: bytes)
        try value.validate()
        guard bytes == (try M3HistoryFiles.encode(value)), value.seal == (try value.signature(at: root)) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        return value
    }

    private func signature(at root: URL) throws -> String {
        var unsigned = self; unsigned.seal = nil
        if version == 2 {
            // Integrity checksum only. Production authority comes from the Core
            // birth binding and actual producer receipts, not a secret or MAC.
            return try M3HistoryFiles.digest(M3HistoryFiles.encode(unsigned))
        }
        // Like the existing owned manifest seal, this detects accidental/test
        // receipt edits. It is neither hostile-UID protection nor a production
        // key system; root lifetime admission is an independent requirement.
        let key = SymmetricKey(data: try Self.read(root.appending(path: ".history-example-owner")))
        return try HMAC<SHA256>.authenticationCode(for: M3HistoryFiles.encode(unsigned), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    func initialRegistryDigest() throws -> String {
        var initial = self
        initial.units = []
        initial.seal = nil
        return try M3HistoryFiles.digest(M3HistoryFiles.encode(initial))
    }

    static func createProductionFresh(admission: StorageRootAdmission) throws {
        try StorageRootAdmission.withCall(at: admission.rootURL, admission: admission,
            borrowing: try admission.borrowedPermit()) { permit in
            guard let permit else { throw StorageRootAdmissionError.invalidPermit }
            try admission.requireInitialCreation(using: permit)
            guard Set(try FileManager.default.contentsOfDirectory(atPath: admission.rootURL.path))
                == [StorageRootAdmission.namespace] else { throw M3HistoryRetentionError.unsafeEvidence }
            let registry = Self(version: 2, catalogID: UUID(), rootID: admission.stamp.rootID,
                epoch: admission.stamp.epoch, creationGeneration: 1, activeLayoutVersion: 1,
                units: [], seal: nil)
            try registry.write(at: admission.rootURL)
            try admission.registerHistoryCatalog(.init(catalogID: registry.catalogID,
                initialRegistryDigest: registry.initialRegistryDigest()), using: permit)
        }
    }

    private static func read(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .linkCountKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.linkCount == 1 else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let bytes = try handle.read(upToCount: M3RetentionPayloadInspection.maximumBytes + 1) ?? Data()
        guard bytes.count <= M3RetentionPayloadInspection.maximumBytes else { throw M3HistoryRetentionError.unsafeEvidence }
        return bytes
    }

    private static func validPath(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("/") && value.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
    }

    #if DEBUG
    /// Only the fresh ownership factory calls this before any data producer.
    static func createFresh(ownership: M3HistoryExampleOwnership, admission: StorageRootAdmission) throws {
        try ownership.validate()
        guard ownership.root.path == admission.rootURL.path,
              ownership.managedRootID == admission.stamp.rootID, ownership.managedEpoch == admission.stamp.epoch else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        try StorageRootAdmission.withCall(at: ownership.root, admission: admission) { permit in
            guard let permit else { throw StorageRootAdmissionError.invalidPermit }
            try admission.requireInitialCreation(using: permit)
            guard Set(try FileManager.default.contentsOfDirectory(atPath: ownership.root.path))
                == [".history-example-owner", StorageRootAdmission.namespace] else { throw M3HistoryRetentionError.unsafeEvidence }
            try Self(version: 1, catalogID: UUID(), rootID: admission.stamp.rootID, epoch: admission.stamp.epoch,
                     creationGeneration: admission.stamp.generation, activeLayoutVersion: 1, units: [], seal: nil)
                .write(at: ownership.root)
        }
    }

    #endif

    func requireRoot(ownership: any M3HistoryOwnership, admission: StorageRootAdmission) throws {
        try ownership.validate(); try validate()
        guard ownership.root.path == admission.rootURL.path,
              ownership.managedRootID == rootID, ownership.managedEpoch == epoch,
              admission.stamp.rootID == rootID, admission.stamp.epoch == epoch else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
    }

    /// Registration brackets the actual SDK producer. Neither this entry point
    /// nor the callback can nominate a pre-existing store or synthesize close.
    static func createRetiredStore(ownership: any M3HistoryOwnership,
        admission: StorageRootAdmission, snapshot: M3DataSnapshot) throws -> UUID {
        try StorageRootAdmission.withCall(at: ownership.root, admission: admission) { permit in
            guard let permit else { throw StorageRootAdmissionError.invalidPermit }
            try admission.requireReadyProducer(using: permit)
            let copyID = UUID()
            let receipt = try CoreDataM3DataRepository.produceManagedRetiredCopy(ownership: ownership,
                admission: admission, copyID: copyID, snapshot: snapshot) { start in
                try M3AuthorityLock.withLock(at: ownership.root) {
                guard var value = try load(at: ownership.root) else { throw M3HistoryRetentionError.unsafeEvidence }
                try value.requireRoot(ownership: ownership, admission: admission)
                guard start.stamp == admission.stamp, !value.units.contains(where: { $0.id == start.copyID }) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                value.units.append(.init(id: start.copyID, producer: ownership.manifestVersion == 4 ? .managedStore : .ownedExampleStore,
                    path: start.relativePath, state: .creating, members: []))
                try value.write(at: ownership.root)
                }
            }
            return try M3AuthorityLock.withLock(at: ownership.root) {
            guard var value = try load(at: ownership.root) else { throw M3HistoryRetentionError.unsafeEvidence }
            try value.requireRoot(ownership: ownership, admission: admission)
            guard receipt.producer.stamp == admission.stamp, receipt.producer.copyID == copyID,
                  let index = value.units.firstIndex(where: { $0.id == copyID && $0.state == .creating }) else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            var members: [Member] = []
            for member in receipt.members {
                let observed = try collectCreatedMembers(at: ownership.root, path: member.relativePath)
                guard observed.count == 1, let file = observed.first,
                      file.metadata.device == member.device, file.metadata.inode == member.inode,
                      file.metadata.size == member.byteCount,
                      M3HistoryFiles.digest(try read(ownership.root.appending(path: member.relativePath))) == member.digest else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                members += observed
            }
            value.units[index].members = members.sorted { $0.path < $1.path }
            value.units[index].closedStoreDigests = Dictionary(uniqueKeysWithValues: receipt.members.map { ($0.relativePath, $0.digest) })
            value.units[index].state = .retired
            try value.write(at: ownership.root)
            return copyID
            }
        }
    }

    /// Called only from the actual bootstrap copy producer. Existing roots
    /// without a fresh catalog retain their ordinary migration behavior.
    static func beginLegacyGeneration(at root: URL, generation: URL, id: UUID) throws {
        guard var value = try load(at: root) else { return }
        try StorageRootAdmission.requireCall(at: root)
        let path = "legacy-json-backups/" + generation.lastPathComponent
        guard generation.path == root.appending(path: path).path,
              !FileManager.default.fileExists(atPath: generation.path),
              !value.units.contains(where: { $0.id == id || $0.path == path }) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        value.units.append(.init(id: id, producer: .legacyBootstrap, path: path, state: .creating, members: []))
        try value.write(at: root)
    }

    static func finishLegacyGeneration(at root: URL, generation: URL, retired: Bool) throws {
        guard var value = try load(at: root) else { return }
        try StorageRootAdmission.requireCall(at: root)
        let path = "legacy-json-backups/" + generation.lastPathComponent
        guard generation.path == root.appending(path: path).path,
              let index = value.units.firstIndex(where: { $0.path == path && $0.producer == .legacyBootstrap }),
              value.units[index].state == .creating || value.units[index].state == .created else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        let members = try collectCreatedMembers(at: root, path: path)
        guard value.units[index].members.isEmpty || value.units[index].members == members else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        value.units[index].members = members; value.units[index].state = retired ? .retired : .created
        try value.write(at: root)
    }

    #if DEBUG
    static func createRetiredStoreExample(ownership: M3HistoryExampleOwnership,
        admission: StorageRootAdmission, snapshot: M3DataSnapshot) throws -> UUID {
        try createRetiredStore(ownership: ownership, admission: admission, snapshot: snapshot)
    }

    /// This finite Debug producer creates its own corrupt-session example;
    /// caller input can never point it at an existing user or recovery file.
    static func createRetiredSessionExample(ownership: M3HistoryExampleOwnership,
                                          admission: StorageRootAdmission, bytes: Data) throws {
        try ownership.validate()
        try StorageRootAdmission.withCall(at: ownership.root, admission: admission) { permit in
        guard let permit else { throw StorageRootAdmissionError.invalidPermit }
        try admission.requireReadyProducer(using: permit)
        try M3AuthorityLock.withLock(at: ownership.root) {
        guard var value = try load(at: ownership.root), bytes.count <= M3RetentionPayloadInspection.maximumBytes else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        try value.requireRoot(ownership: ownership, admission: admission)
        let path = "session-v1.corrupt-example.json"
        guard !FileManager.default.fileExists(atPath: ownership.root.appending(path: path).path),
              !value.units.contains(where: { $0.path == path }) else { throw M3HistoryRetentionError.unsafeEvidence }
        let index = value.units.count
        value.units.append(.init(id: UUID(), producer: .ownedExampleSession, path: path, state: .creating, members: []))
        try value.write(at: ownership.root)
        try M3HistoryFiles(root: ownership.root, ownership: ownership).durableWrite(bytes, to: ownership.root.appending(path: path))
        value.units[index].members = try collectCreatedMembers(at: ownership.root, path: path)
        value.units[index].state = .retired; try value.write(at: ownership.root)
        }
        }
    }

    #endif

    private static func collectCreatedMembers(at root: URL, path: String) throws -> [Member] {
        var result: [Member] = []
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        func visit(_ relative: String, depth: Int) throws {
            guard depth <= 32, result.count < 4_096 else { throw M3HistoryRetentionError.unsafeEvidence }
            let url = root.appending(path: relative)
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_dev == rootInfo.st_dev else { throw M3HistoryRetentionError.unsafeEvidence }
            let kind: M3RetentionFileMetadata.Kind
            if info.st_mode & S_IFMT == S_IFDIR { kind = .directory }
            else if info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 { kind = .regular }
            else { throw M3HistoryRetentionError.unsafeEvidence }
            let metadata = M3RetentionFileMetadata(kind: kind, device: UInt64(bitPattern: Int64(info.st_dev)),
                inode: info.st_ino, links: UInt64(info.st_nlink), size: info.st_size,
                modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                changedSeconds: Int64(info.st_ctimespec.tv_sec), changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
            result.append(.init(path: relative, metadata: metadata))
            if kind == .directory {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    guard !name.contains("/"), Self.validPath(name) else { throw M3HistoryRetentionError.unsafeEvidence }
                    try visit(relative + "/" + name, depth: depth + 1)
                }
            }
        }
        try visit(path, depth: 0); return result.sorted { $0.path < $1.path }
    }

    private func write(at root: URL) throws {
        var signed = self; signed.seal = try signature(at: root); try signed.validate()
        let bytes = try M3HistoryFiles.encode(signed)
        guard bytes.count <= M3RetentionPayloadInspection.maximumBytes else { throw M3HistoryRetentionError.unsafeEvidence }
        let temporary = root.appending(path: ".history-catalog-\(UUID().uuidString).tmp")
        let file = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard file >= 0 else { throw M3HistoryRetentionError.interrupted }
        defer { Darwin.close(file); try? FileManager.default.removeItem(at: temporary) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(file, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw M3HistoryRetentionError.interrupted }
                offset += written
            }
        }
        guard fsync(file) == 0,
              Darwin.rename(temporary.path, root.appending(path: Self.filename).path) == 0 else {
            throw M3HistoryRetentionError.interrupted
        }
        let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw M3HistoryRetentionError.interrupted }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw M3HistoryRetentionError.interrupted }
    }
}
