import CryptoKit
import Darwin
import Foundation
import GentleLoopCore

extension SHA256.Digest {
    /// Same text as `String(format: "%02x", byte)` for each byte, without
    /// parsing a format string 32 times for every digest.
    var lowercaseHex: String {
        let digits = Array("0123456789abcdef".utf8)
        var text: [UInt8] = []
        text.reserveCapacity(2 * Self.byteCount)
        for byte in self {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: text, as: UTF8.self)
    }
}

/// Closed file inventory. Writes and removal require established ownership;
/// production admission and Debug example capabilities have separate origins.
struct M3HistoryFiles: Sendable {
    let root: URL
    var ownership: (any M3HistoryOwnership)? = nil
    var coordination: [String: Data] = [:]
    var executionHooks: M3HistoryExecutionHooks? = nil
    private static let ordinaryFiles: Set<String> = [
        M3DataBootstrap.storeFilename, M3DataBootstrap.authorityMarkerFilename,
        ".gentle-loop-v1.lock", ".selected-day-plans-v1.lock", ".history-example-owner",
        M3HistoryRetention.contextFilename, M3HistoryRetention.manifestFilename,
        M3HistoryRetention.backupFilename,
        M3RetentionCopyRegistry.filename,
        "configuration-v1.json", "configuration-v1.backup.json",
        "onboarding-v1.json", "onboarding-v1.backup.json",
        "entitlement-v1.json", "entitlement-v1.backup.json", "diagnostics-v1.json"
    ]

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).lowercaseHex
    }

    /// Foundation can present a directory URL under /tmp while presenting the
    /// same file URL under /private/tmp. Use the filesystem, permitting only
    /// macOS's two standard aliases; arbitrary ancestor links still refuse.
    static func hasPhysicalPath(_ url: URL) -> Bool {
        guard let resolved = realpath(url.path, nil) else { return false }
        defer { free(resolved) }
        let path = url.standardizedFileURL.path
        let expected = ["/tmp", "/var"].contains(where: { path == $0 || path.hasPrefix($0 + "/") })
            ? "/private" + path : path
        return String(cString: resolved) == expected
    }

    func context(configuration: Data?) throws -> M3HistoryTrackingContext {
        if ownership?.manifestVersion == 4 {
            return try M3HistoryTrackingContext(persistedConfiguration: configuration)
        }
        guard let configuration else { throw M3HistoryRetentionError.contextUnavailable }
        do {
            let context = try JSONDecoder().decode(M3HistoryTrackingContext.self,
                from: regularData(root.appending(path: M3HistoryRetention.contextFilename)))
            try context.validate(configuration: configuration)
            return context
        } catch { throw M3HistoryRetentionError.contextUnavailable }
    }

    func manifest() throws -> M3HistoryRecoveryManifest? {
        let url = root.appending(path: M3HistoryRetention.manifestFilename)
        guard try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains(M3HistoryRetention.manifestFilename) else { return nil }
        do {
            let bytes = try regularData(url)
            let value = try JSONDecoder().decode(M3HistoryRecoveryManifest.self, from: bytes)
            try value.validate()
            if value.version >= 2 {
                // The v2 writer emits one exact representation. Unknown/duplicate
                // fields cannot be discarded and then mistaken for signed metadata.
                guard bytes == (try Self.encode(value)), value.seal == (try manifestSeal(value)) else {
                    throw M3HistoryRetentionError.invalidManifest
                }
            }
            return value
        } catch { throw M3HistoryRetentionError.invalidManifest }
    }

    func manifestBytes() throws -> Data? {
        guard try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains(M3HistoryRetention.manifestFilename) else { return nil }
        return try regularData(root.appending(path: M3HistoryRetention.manifestFilename))
    }

    /// Read-only admission check shared by preview, confirm and owned reopen.
    /// A completed request promised a supported backup with this exact digest;
    /// never overwrite damaged or unknown proof while starting another clear.
    /// Before opening the store, its watermark is not yet available. Callers
    /// repeat this check with the loaded watermark under the authority lease.
    func validatedRetentionEvidence(
        storeRetention: M3RetentionState? = nil,
        allowsPendingRequest: Bool = false
    ) throws -> M3HistoryRecoveryManifest? {
        try validateTree()
        guard let manifest = try manifest() else {
            let hasBackup = try FileManager.default.contentsOfDirectory(atPath: root.path)
                .contains(M3HistoryRetention.backupFilename)
            guard storeRetention == nil, !hasBackup else {
                throw M3HistoryRetentionError.invalidManifest
            }
            return nil
        }
        if manifest.completed {
            _ = try verifiedBackup()
        } else {
            guard allowsPendingRequest else { throw M3HistoryRetentionError.interrupted }
            // A crash can leave no backup, the prior supported backup, or the
            // newly written supported backup. Atomic writes cannot produce an
            // unknown envelope; preserve that evidence instead of replacing it.
            if try FileManager.default.contentsOfDirectory(atPath: root.path)
                .contains(M3HistoryRetention.backupFilename) {
                _ = try supportedBackup(from: regularData(root.appending(path: M3HistoryRetention.backupFilename)), strict: manifest.version >= 3)
            }
        }
        return manifest
    }

    func encodedManifest(_ value: M3HistoryRecoveryManifest) throws -> Data {
        var value = value
        if value.version >= 2 { value.seal = try manifestSeal(value) }
        try value.validate()
        return try Self.encode(value)
    }

    func writeManifest(_ value: M3HistoryRecoveryManifest, initial: Bool = false, failBeforeRename: Bool = false) throws {
        try durableWrite(encodedManifest(value), to: root.appending(path: M3HistoryRetention.manifestFilename),
                         staging: value.version >= 3 ? (initial ? value.execution?.staging?.initial : value.execution?.staging?.journal) : nil,
                         failBeforeRename: failBeforeRename)
    }

    func writeVerifiedBackup(_ snapshot: M3DataSnapshot, strict: Bool = false, staging: String? = nil) throws -> String {
        let data = try verifiedBackupData(snapshot, strict: strict)
        let url = root.appending(path: M3HistoryRetention.backupFilename)
        try durableWrite(data, to: url, staging: staging)
        let written = try regularData(url)
        let decoded = try supportedBackup(from: written, strict: strict)
        guard written == data, decoded.version == 1, decoded.snapshot == snapshot else {
            throw M3HistoryRetentionError.verificationFailed
        }
        try Self.validateKnownBackupHistory(decoded.snapshot)
        return Self.digest(data)
    }

    func verifiedBackupData(_ snapshot: M3DataSnapshot, strict: Bool = false) throws -> Data {
        try Self.validateKnownBackupHistory(snapshot)
        if strict {
            guard let cutoff = snapshot.retentionState?.historyClearedBefore else { throw M3HistoryRetentionError.verificationFailed }
            _ = try M3RetentionSupportedAuthority.inspect(snapshot, cutoff: cutoff, phase: .completed)
        }
        let data = try Self.encode(Backup(version: 1, snapshot: snapshot))
        guard !strict || data.count <= M3RetentionPayloadInspection.maximumBytes else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        return data
    }

    private func manifestSeal(_ manifest: M3HistoryRecoveryManifest) throws -> String {
        var unsigned = manifest; unsigned.seal = nil
        if manifest.version == 4 {
            // A checksum is not production authority. Core independently binds
            // the exact initial/completed bytes to its actual admitted operation.
            return try Self.digest(Self.encode(unsigned))
        }
        // This binds metadata to the existing synthetic owner marker. It detects
        // journal/copy substitution, not a malicious same-UID actor who rewrites
        // both trusted owner material and evidence. Production has no mint here.
        let key = SymmetricKey(data: try regularData(root.appending(path: ".history-example-owner")))
        return try HMAC<SHA256>.authenticationCode(for: Self.encode(unsigned), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    func verifiedBackup() throws -> M3DataSnapshot {
        guard let manifest = try manifest(), manifest.completed,
              let expected = manifest.backupDigest else { throw M3HistoryRetentionError.invalidManifest }
        let bytes = try regularData(root.appending(path: M3HistoryRetention.backupFilename))
        guard Self.digest(bytes) == expected else { throw M3HistoryRetentionError.verificationFailed }
        let backup = try supportedBackup(from: bytes, strict: manifest.version >= 3)
        guard let retention = backup.snapshot.retentionState,
              retention.historyClearedBefore >= manifest.retention.historyClearedBefore,
              !backup.snapshot.actualIntervals.contains(where: {
                  M3HistoryRetention.eligible($0, cutoff: manifest.retention.historyClearedBefore)
              }) else { throw M3HistoryRetentionError.verificationFailed }
        return backup.snapshot
    }

    private func supportedBackup(from bytes: Data, strict: Bool = false) throws -> Backup {
        let backup = try strict ? M3RetentionPayloadInspection.strictDecode(Backup.self, from: bytes)
            : JSONDecoder().decode(Backup.self, from: bytes)
        guard backup.version == 1 else { throw M3HistoryRetentionError.verificationFailed }
        try Self.validateKnownBackupHistory(backup.snapshot)
        if strict {
            guard let cutoff = backup.snapshot.retentionState?.historyClearedBefore else { throw M3HistoryRetentionError.verificationFailed }
            _ = try M3RetentionSupportedAuthority.inspect(backup.snapshot, cutoff: cutoff, phase: .completed)
        }
        return backup
    }

    /// Only known decoded history is checked here; opaque/ignored payloads,
    /// ownership and restoration permission remain independent requirements.
    /// A pending request may retain a prior backup, so use this backup's own
    /// finite cutoff, not the newer pending manifest's cutoff.
    private static func validateKnownBackupHistory(_ snapshot: M3DataSnapshot) throws {
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        guard let retention = snapshot.retentionState,
              !snapshot.actualIntervals.contains(where: {
                  M3HistoryRetention.eligible($0, cutoff: retention.historyClearedBefore)
              }),
              !snapshot.lifecycleIntervals.contains(where: {
                  $0.endedAt.map { $0 <= retention.historyClearedBefore } ?? false
              }) else { throw M3HistoryRetentionError.verificationFailed }
        if let data = snapshot.runtime?.session {
            // Repository payloads use default Date encoding, not the legacy
            // file store's milliseconds codec. General validation above has
            // already validated this session without rewriting its bytes.
            let session = try JSONDecoder().decode(SessionSnapshot.self, from: data)
            guard !M3HistoryRetention.containsEligibleSessionHistory(session.state,
                    cutoff: retention.historyClearedBefore) else {
                throw M3HistoryRetentionError.verificationFailed
            }
        }
    }

    private struct Backup: Codable { let version: Int; let snapshot: M3DataSnapshot }

    func validateTree() throws {
        guard Self.hasPhysicalPath(root) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw M3HistoryRetentionError.unsafeEvidence }
        let slots = try manifest()?.execution?.staging?.paths ?? []
        let retiredStoreMembers = Set(try M3RetentionCopyRegistry.load(at: root)?.units
            .filter { $0.producer.isStore && $0.state == .retired }.flatMap { $0.members.map(\.path) } ?? [])
        for url in try children(root) {
            let name = url.lastPathComponent
            if name == StorageRootAdmission.namespace {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true, !coordination.isEmpty else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                let members = try children(url)
                guard Set(members.map { name + "/" + $0.lastPathComponent }) == Set(coordination.keys) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                for member in members {
                    guard try regularData(member) == coordination[name + "/" + member.lastPathComponent] else {
                        throw M3HistoryRetentionError.unsafeEvidence
                    }
                }
            } else if ["legacy-json-backups", "selected-day-plans-v1", "selected-day-reminder-occurrences-v1"].contains(name) {
                try validateLegacyDirectory(url, slots: slots)
            } else {
                guard Self.ordinaryFiles.contains(name) || Self.isSessionCopy(name) || Self.isRetiredStore(name)
                    || slots.contains(name) || retiredStoreMembers.contains(name) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                try requireRegular(url)
            }
        }
    }

    private func validateLegacyDirectory(_ directory: URL, slots: Set<String>) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw M3HistoryRetentionError.unsafeEvidence }
        for url in try children(directory) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw M3HistoryRetentionError.unsafeEvidence }
            if values.isDirectory == true { try validateLegacyDirectory(url, slots: slots) }
            else {
                let name = url.lastPathComponent
                guard Self.isSessionCopy(name) || ["configuration-v1.json", "configuration-v1.backup.json",
                    "onboarding-v1.json", "onboarding-v1.backup.json"].contains(name)
                    || (name.hasPrefix("selected-day-") && name.hasSuffix(".json"))
                    || (name.hasPrefix("reminder-occurrences-") && name.hasSuffix(".json"))
                    || (name.hasPrefix("proposal-") && name.hasSuffix(".json"))
                    || slots.contains(String(url.path.dropFirst(root.path.count + 1))) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                try requireRegular(url)
            }
        }
    }

    private static func isSessionCopy(_ name: String) -> Bool {
        name == "session-v1.json" || name == "session-v1.backup.json"
            || (name.hasPrefix("session-v1.") && name.contains("corrupt") && name.hasSuffix(".json"))
    }

    private static func isRetiredStore(_ name: String) -> Bool {
        (name.hasPrefix("gentle-loop-v1.failed-") || name.hasPrefix("gentle-loop-v1.sqlite.pre-v2-"))
            && name.hasSuffix(".sqlite")
    }

    #if DEBUG
    func sanitizeRetiredCopies(cutoff: Date) throws {
        try requireOwnedExample(); try validateTree()
        for url in try allFiles(root) {
            if Self.isSessionCopy(url.lastPathComponent) {
                // Legacy dates are milliseconds since 1970. Decoding errors
                // retire only this owned synthetic copy; write errors propagate.
                let sanitized: Data?
                do {
                    let source = try FileSessionSnapshotStore.decodeSnapshot(from: regularData(url))
                    let data = try M3HistoryRetention.sanitizedSession(Self.encode(source), cutoff: cutoff)
                    let value = try JSONDecoder().decode(SessionSnapshot.self, from: data)
                    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
                    encoder.outputFormatting = [.sortedKeys]; sanitized = try encoder.encode(value)
                } catch { sanitized = nil }
                if let sanitized { try durableWrite(sanitized, to: url) }
                else { try removeOwnedCopy(url) }
            } else if Self.isRetiredStore(url.lastPathComponent) { try removeOwnedCopy(url) }
        }
    }
    #endif

    func verifyRetiredCopies(cutoff: Date) throws {
        try validateTree()
        for url in try allFiles(root) {
            if Self.isSessionCopy(url.lastPathComponent) {
                let source = try FileSessionSnapshotStore.decodeSnapshot(from: regularData(url))
                let data = try Self.encode(source)
                guard try M3HistoryRetention.sanitizedSession(data, cutoff: cutoff) == data else {
                    throw M3HistoryRetentionError.verificationFailed
                }
            } else if Self.isRetiredStore(url.lastPathComponent) { throw M3HistoryRetentionError.verificationFailed }
        }
    }

    func requireOwnedExample() throws {
        guard let ownership, ownership.root.standardizedFileURL.path == root.standardizedFileURL.path else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        try ownership.validate()
    }

    private func removeOwnedCopy(_ url: URL) throws {
        try requireOwnedExample(); try requireRegular(url)
        guard url.path.hasPrefix(root.path + "/"),
              Self.isSessionCopy(url.lastPathComponent) || Self.isRetiredStore(url.lastPathComponent) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        try FileManager.default.removeItem(at: url)
        try syncDirectory(url.deletingLastPathComponent())
    }

    func removeJournaledCorruptExample() throws {
        try removeOwnedCopy(root.appending(path: "session-v1.corrupt-example.json"))
    }

    /// Exact journal member only. Directories must already be empty: no
    /// recursive removal can hide a newly appeared or unlisted descendant.
    func removeJournaledMember(_ entry: M3HistoryCopyJournal.Entry,
                               unit: M3RetentionCopyCatalog.FrozenRegistry.Unit,
                               observed: M3RetentionCopyEntry) throws {
        try requireOwnedExample()
        guard entry.action == .remove, unit.action == .remove, entry.copyID == unit.id,
              unit.members.contains(entry.path), entry.reason == unit.reason,
              observed.relativePath == entry.path, let metadata = observed.metadata else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        let url = root.appending(path: entry.path)
        guard url.standardizedFileURL.path == url.path, url.path.hasPrefix(root.path + "/"),
              Self.hasPhysicalPath(url.deletingLastPathComponent()) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, UInt64(bitPattern: Int64(info.st_dev)) == metadata.device,
              info.st_ino == metadata.inode else { throw M3HistoryRetentionError.unsafeEvidence }
        if metadata.kind == .directory {
            guard info.st_mode & S_IFMT == S_IFDIR,
                  try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            guard Darwin.rmdir(url.path) == 0 else { throw M3HistoryRetentionError.interrupted }
        } else {
            try requireRegular(url)
            guard metadata == entry.metadata, info.st_size == metadata.size,
                  Self.digest(try regularData(url)) == entry.sourceDigest else { throw M3HistoryRetentionError.unsafeEvidence }
            guard Darwin.unlink(url.path) == 0 else { throw M3HistoryRetentionError.interrupted }
        }
        try executionHooks?.emit(.removed(path: entry.path))
        try syncDirectory(url.deletingLastPathComponent())
    }

    func durableWrite(_ data: Data, to url: URL, staging: String? = nil, failBeforeRename: Bool = false) throws {
        try requireOwnedExample()
        guard url.path.hasPrefix(root.path + "/"),
              Self.hasPhysicalPath(url.deletingLastPathComponent()) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        if FileManager.default.fileExists(atPath: url.path) { try requireRegular(url) }
        let temporary: URL
        if let staging {
            temporary = root.appending(path: staging)
            guard !staging.hasPrefix("/"), staging.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
                  temporary.deletingLastPathComponent().path == url.deletingLastPathComponent().path,
                  M3HistoryStaging.recognizes(temporary.lastPathComponent) else { throw M3HistoryRetentionError.unsafeEvidence }
            // Replay must explicitly validate and clear a declared partial slot
            // first. A writer never silently adopts or overwrites an existing one.
            guard !FileManager.default.fileExists(atPath: temporary.path) else { throw M3HistoryRetentionError.unsafeEvidence }
        } else {
            temporary = url.deletingLastPathComponent().appending(path: ".history-write-\(UUID().uuidString)")
        }
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw M3HistoryRetentionError.interrupted }
        defer { Darwin.close(fd); try? FileManager.default.removeItem(at: temporary) }
        let path = String(url.path.dropFirst(root.path.count + 1))
        try executionHooks?.emit(.write(path: path, point: .opened))
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw M3HistoryRetentionError.interrupted }
                offset += count
            }
        }
        try executionHooks?.emit(.write(path: path, point: .written))
        guard fsync(fd) == 0 else { throw M3HistoryRetentionError.interrupted }
        try executionHooks?.emit(.write(path: path, point: .synced))
        if failBeforeRename { throw CocoaError(.fileWriteOutOfSpace) }
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw M3HistoryRetentionError.interrupted }
        try executionHooks?.emit(.write(path: path, point: .renamed))
        try syncDirectory(url.deletingLastPathComponent())
        try executionHooks?.emit(.write(path: path, point: .durable))
    }

    /// Called by the executor only after its whole journal/source/result check
    /// under maintenance admission. No arbitrary orphan or path is accepted.
    func removeDeclaredStaging(_ staging: M3HistoryStaging, observed sample: M3RetentionCopySample) throws {
        try requireOwnedExample()
        try staging.validate(operationID: staging.operationID, targets: staging.actions.map(\.target))
        for entry in sample.entries where staging.paths.contains(entry.relativePath) {
            guard entry.role == .retentionStage, let metadata = entry.metadata, let digest = entry.digest else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            let url = root.appending(path: entry.relativePath)
            try requireRegular(url)
            var info = stat()
            guard lstat(url.path, &info) == 0, UInt64(bitPattern: Int64(info.st_dev)) == metadata.device,
                  info.st_ino == metadata.inode, info.st_size == metadata.size,
                  Self.digest(try regularData(url)) == digest else { throw M3HistoryRetentionError.unsafeEvidence }
            try FileManager.default.removeItem(at: url)
            try syncDirectory(url.deletingLastPathComponent())
        }
    }

    /// A replay may observe a previous rename/unlink before that attempt synced
    /// its parent. Synchronize the entire bounded, verified surviving directory
    /// set before acknowledging completion, even when every action was already
    /// at its result. Removed containers are covered by their surviving parent.
    func synchronizeVerifiedDirectories(_ sample: M3RetentionCopySample) throws {
        try requireOwnedExample()
        let directories = sample.entries.filter { $0.metadata?.kind == .directory }
            .sorted { $0.relativePath.count > $1.relativePath.count }
        let values = directories.map { ($0.relativePath, $0.metadata!) } + [("", sample.root)]
        for (path, metadata) in values {
            let url = path.isEmpty ? root : root.appending(path: path)
            let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw M3HistoryRetentionError.interrupted }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, UInt64(bitPattern: Int64(info.st_dev)) == metadata.device,
                  info.st_ino == metadata.inode else { throw M3HistoryRetentionError.unsafeEvidence }
            try executionHooks?.emit(.directorySync(path: path))
            guard fsync(fd) == 0 else { throw M3HistoryRetentionError.interrupted }
        }
    }

    private func syncDirectory(_ directory: URL) throws {
        let fd = Darwin.open(directory.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw M3HistoryRetentionError.interrupted }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw M3HistoryRetentionError.interrupted }
    }

    private func children(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            // Foundation can expand /var to /private/var while enumerating.
            // Derive each child from the already verified parent spelling;
            // resource checks still reject links before any read/write.
            .map { directory.appending(path: $0.lastPathComponent) }
    }

    private func allFiles(_ directory: URL) throws -> [URL] {
        try children(directory).flatMap { url in
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { return try allFiles(url) }
            return [url]
        }
    }

    private func requireRegular(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .linkCountKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true, values.linkCount == 1 else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
    }

    private func regularData(_ url: URL) throws -> Data {
        try requireRegular(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: M3RetentionPayloadInspection.maximumBytes + 1) ?? Data()
        guard bytes.count <= M3RetentionPayloadInspection.maximumBytes else { throw M3HistoryRetentionError.unsafeEvidence }
        return bytes
    }
}
