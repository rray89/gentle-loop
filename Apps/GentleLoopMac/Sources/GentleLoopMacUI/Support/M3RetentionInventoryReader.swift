import Darwin
import Foundation

enum M3RetentionReaderError: Error, Equatable {
    case repositoryUnavailable, nestedAuthorityLease, unsafePath, identityChanged
    case unsafeFile, differentDevice, unreadable, oversized
    case leaseUnavailable(String), leaseBusy(String)
    case unsavedContextChanges
}

struct M3RetentionFileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64

    fileprivate init(_ info: stat) {
        device = UInt64(bitPattern: Int64(info.st_dev)); inode = info.st_ino
    }

    init(device: UInt64, inode: UInt64) { self.device = device; self.inode = inode }

    func requireDevice(_ expected: UInt64) throws {
        guard device == expected else { throw M3RetentionReaderError.differentDevice }
    }
}

struct M3RetentionLeasedInventory: Equatable, Sendable {
    let inventory: M3RetentionCopySample
    let boundRoot: M3RetentionFileIdentity
    let boundStore: M3RetentionFileIdentity
    /// Evidence of the actual existing flock inodes held during sampling, in
    /// legacy -> authority order. It is not full-directory serialization proof.
    let lockedFiles: [M3RetentionFileIdentity]
}

/// One cooperating read interval, not ownership or permission to clear history.
/// The typed view does not reinterpret opaque file entries or remove proofs.
struct M3RetentionAuthoritySample: Equatable, Sendable {
    let snapshot: M3DataSnapshot
    let copies: M3RetentionLeasedInventory
}

/// Minted only after both reader flocks are held on an admitted context. It
/// carries no descriptor/callback and cannot outlive that synchronous scope.
final class M3RetentionInventoryLease {
    private let context: M3RetentionInventoryContext
    private let thread = Thread.current
    private var active = true

    fileprivate init(context: M3RetentionInventoryContext) { self.context = context }
    fileprivate func invalidate() { active = false }
    func admits(_ repository: CoreDataM3DataRepository) -> Bool {
        Thread.current === thread && active && context.belongs(to: repository)
    }
}

/// An opt-in, read-only prerequisite. No live caller is connected. Binding uses
/// an already-open repository's canonical path, never an arbitrary root input.
/// It proves identity from binding onward, NOT that Core Data originally
/// attached that inode or that every directory writer cooperates with flock.
final class M3RetentionInventoryReader: @unchecked Sendable {
    private let repository: CoreDataM3DataRepository
    private let root: PinnedInventoryRoot

    init(repository: CoreDataM3DataRepository) throws {
        self.repository = repository
        try repository.validateRetentionInventorySource()
        guard repository.storeURL.lastPathComponent == "gentle-loop-v1.sqlite" else {
            throw M3RetentionReaderError.unsafePath
        }
        root = try PinnedInventoryRoot(url: repository.storeURL.deletingLastPathComponent())
    }

    func sample() throws -> M3RetentionLeasedInventory {
        try repository.sampleRetentionInventory(self)
    }

    func sampleAuthority() throws -> M3RetentionAuthoritySample {
        try repository.sampleRetentionAuthority(self)
    }

    /// No live caller. Capture releases both flocks before pure planning starts.
    /// The supplied cutoff is not widened or promoted to operation admission.
    func previewSessionCopies(cutoff: Date,
                              limits: M3RetentionPreviewLimits = .init()) throws -> M3RetentionContentPreview {
        guard cutoff.timeIntervalSinceReferenceDate.isFinite else { throw M3RetentionPreviewError.invalidCutoff }
        let captured = try repository.captureRetentionSessionSources(self, limits: limits)
        return try M3RetentionContentPreview.compose(captured, cutoff: cutoff)
    }

    func revalidate(_ prior: M3RetentionLeasedInventory) throws {
        let current = try sample()
        guard prior.inventory.issues.isEmpty, current.inventory.issues.isEmpty,
              prior == current else { throw M3RetentionInventoryError.staleSample }
    }

        /// Only the minted example capability admits Foundation's /var spelling of
    /// the system temporary directory. Ordinary readers still reject aliases.
    init(repository: CoreDataM3DataRepository, ownership: any M3HistoryOwnership) throws {
        try ownership.validate()
        try repository.validateRetentionInventorySource()
        guard repository.storeURL.deletingLastPathComponent().path == ownership.root.path,
              repository.storeURL.lastPathComponent == M3DataBootstrap.storeFilename else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        self.repository = repository
        root = try PinnedInventoryRoot(url: Self.physicalOwnedRoot(ownership))
    }

    private static func physicalOwnedRoot(_ ownership: any M3HistoryOwnership) throws -> URL {
        try ownership.validate()
        guard let path = realpath(ownership.root.path, nil) else { throw M3RetentionReaderError.unsafePath }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    static func preflightOwnedHistory(_ ownership: any M3HistoryOwnership,
                                      manifest: M3HistoryRecoveryManifest, coordination: [String: Data] = [:]) throws {
        try ownership.validate()
        guard [2, 3, 4].contains(manifest.version), let journal = manifest.execution else { throw M3HistoryRetentionError.invalidManifest }
        let root = try PinnedInventoryRoot(url: physicalOwnedRoot(ownership))
        let value = try M3RetentionCopyInventory.sampleSessionSources(using: root, limits: .init(),
            retainedRoles: M3RetentionCopyCatalog.contentRoles)
        try root.validate()
        try journal.check(value.sample, sources: value.sources, snapshot: nil,
                          cutoff: manifest.retention.historyClearedBefore, completed: manifest.completed,
                          coordination: coordination)
    }

    /// The owned executor already holds tracked legacy -> M3 on this instance's
    /// context. Do not reacquire the reader's independent raw flock descriptors.
    func captureOwnedHistory(snapshot: M3DataSnapshot, under lease: M3HistoryMaintenanceLease) throws -> M3RetentionSessionSourceCapture {
        guard lease.admits(repository) else { throw M3RetentionReaderError.repositoryUnavailable }
        try root.validate()
        let value = try M3RetentionCopyInventory.sampleSessionSources(using: root, limits: .init(),
            retainedRoles: M3RetentionCopyCatalog.contentRoles)
        try root.validate()
        return .init(authority: .init(snapshot: snapshot,
            copies: .init(inventory: value.sample, boundRoot: root.identity,
                          boundStore: root.storeIdentity, lockedFiles: root.lockIdentities)), sources: value.sources)
    }

    func revalidate(_ prior: M3RetentionAuthoritySample) throws {
        let current = try sampleAuthority()
        guard prior.copies.inventory.issues.isEmpty, current.copies.inventory.issues.isEmpty,
              prior == current else { throw M3RetentionInventoryError.staleSample }
    }

    func capture(in context: M3RetentionInventoryContext) throws -> M3RetentionLeasedInventory {
        try capture(in: context, includingAuthority: false).copies
    }

    func captureAuthority(in context: M3RetentionInventoryContext) throws -> M3RetentionAuthoritySample {
        let value = try capture(in: context, includingAuthority: true)
        guard let snapshot = value.snapshot else { throw M3RetentionReaderError.repositoryUnavailable }
        return .init(snapshot: snapshot, copies: value.copies)
    }

    func captureSessionSources(in context: M3RetentionInventoryContext,
                               limits: M3RetentionPreviewLimits) throws -> M3RetentionSessionSourceCapture {
        let value = try capture(in: context, includingAuthority: true, sourceLimits: limits)
        guard let snapshot = value.snapshot else { throw M3RetentionReaderError.repositoryUnavailable }
        return .init(authority: .init(snapshot: snapshot, copies: value.copies), sources: value.sources)
    }

    private func capture(in context: M3RetentionInventoryContext, includingAuthority: Bool,
                         sourceLimits: M3RetentionPreviewLimits? = nil) throws
        -> (copies: M3RetentionLeasedInventory, snapshot: M3DataSnapshot?, sources: [String: Data]) {
        guard context.belongs(to: repository) else { throw M3RetentionReaderError.repositoryUnavailable }
        try root.validate()
        var leases: [Int32] = []
        defer { for fd in leases.reversed() { flock(fd, LOCK_UN); close(fd) } }
        // Match bootstrap's order. Nonblocking admission also avoids self-lock
        // deadlocks with a legacy caller and refuses a competing writer promptly.
        for (index, name) in PinnedInventoryRoot.lockNames.enumerated() {
            let fd = try root.openBoundFile(name, identity: root.lockIdentities[index])
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let busy = errno == EWOULDBLOCK || errno == EAGAIN
                close(fd)
                if busy { throw M3RetentionReaderError.leaseBusy(name) }
                throw M3RetentionReaderError.leaseUnavailable(name)
            }
            leases.append(fd)
        }
        try root.validate()
        let lease = M3RetentionInventoryLease(context: context)
        defer { lease.invalidate() }
        let snapshot = includingAuthority ? try repository.retentionSnapshot(under: lease) : nil
        let inventory: M3RetentionCopySample, sources: [String: Data]
        if let sourceLimits {
            let value = try M3RetentionCopyInventory.sampleSessionSources(using: root, limits: sourceLimits)
            inventory = value.sample; sources = value.sources
        } else {
            inventory = try M3RetentionCopyInventory.sample(using: root); sources = [:]
        }
        try root.validate()
        // Do not remove rootAuthorityOwnership/serializedAuthoritySnapshot or
        // any entry proof. Cooperative writer coverage does not establish root
        // ownership, original attachment identity or all lifecycle behavior.
        // Opaque SQLite/nested payload is still unknown even with a typed view.
        return (.init(inventory: inventory, boundRoot: root.identity,
                      boundStore: root.storeIdentity, lockedFiles: root.lockIdentities), snapshot, sources)
    }
}

/// Keeps every path component pinned so replacing any ancestor is detected.
/// All inspection is descriptor relative; no Foundation file loads or Core Data
/// open/migrate paths occur. Descriptor ownership lasts until deinit.
private final class PinnedInventoryRoot: M3RetentionSessionSourceReading, @unchecked Sendable {
    static let lockNames = [".selected-day-plans-v1.lock", ".gentle-loop-v1.lock"]
    private struct Pin { let name: String; let fd: Int32; let identity: M3RetentionFileIdentity }
    private let pins: [Pin]
    let identity: M3RetentionFileIdentity
    let storeIdentity: M3RetentionFileIdentity
    let lockIdentities: [M3RetentionFileIdentity]
    private var fd: Int32 { pins.last!.fd }

    init(url: URL) throws {
        // Foundation may standardize a physical /private/var path back to its
        // /var alias. Keep the supplied spelling and prove every component via
        // O_NOFOLLOW instead of resolving or rewriting that namespace.
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw M3RetentionReaderError.unsafePath
        }
        let components = url.path.split(separator: "/").map(String.init)
        guard !components.isEmpty, components.allSatisfy(Self.validComponent) else {
            throw M3RetentionReaderError.unsafePath
        }
        var opened: [Pin] = []
        do {
            let first = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard first >= 0 else { throw M3RetentionReaderError.unreadable }
            var info = stat()
            guard fstat(first, &info) == 0 else { close(first); throw M3RetentionReaderError.unreadable }
            opened.append(Pin(name: "/", fd: first, identity: .init(info)))
            for name in components {
                let child = openat(opened.last!.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw M3RetentionReaderError.unsafePath }
                guard fstat(child, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                    close(child); throw M3RetentionReaderError.unsafePath
                }
                opened.append(Pin(name: name, fd: child, identity: .init(info)))
            }
            let root = opened.last!
            let store = try Self.regularIdentity(at: root.fd, name: "gentle-loop-v1.sqlite", device: root.identity.device)
            let locks = try Self.lockNames.map { name in
                do { return try Self.regularIdentity(at: root.fd, name: name, device: root.identity.device) }
                catch { throw M3RetentionReaderError.leaseUnavailable(name) }
            }
            pins = opened; identity = root.identity; storeIdentity = store; lockIdentities = locks
        } catch {
            for pin in opened.reversed() { close(pin.fd) }
            throw error
        }
        // Validate the complete namespace chain after opening all descriptors.
        try validate()
    }

    deinit { for pin in pins.reversed() { close(pin.fd) } }

    func validate() throws {
        for (index, pin) in pins.enumerated() {
            var info = stat()
            guard fstat(pin.fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  M3RetentionFileIdentity(info) == pin.identity else { throw M3RetentionReaderError.identityChanged }
            if index > 0 {
                guard fstatat(pins[index - 1].fd, pin.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFDIR,
                      M3RetentionFileIdentity(info) == pin.identity else { throw M3RetentionReaderError.identityChanged }
            }
        }
        guard try Self.regularIdentity(at: fd, name: "gentle-loop-v1.sqlite", device: identity.device) == storeIdentity else {
            throw M3RetentionReaderError.identityChanged
        }
        for (index, name) in Self.lockNames.enumerated() {
            guard try Self.regularIdentity(at: fd, name: name, device: identity.device) == lockIdentities[index] else {
                throw M3RetentionReaderError.identityChanged
            }
        }
    }

    func openBoundFile(_ name: String, identity expected: M3RetentionFileIdentity) throws -> Int32 {
        let descriptor = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw M3RetentionReaderError.unreadable }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw M3RetentionReaderError.unreadable }
            try Self.requireRegular(info, device: identity.device)
            guard M3RetentionFileIdentity(info) == expected else { throw M3RetentionReaderError.identityChanged }
            try validate()
            return descriptor
        } catch { close(descriptor); throw error }
    }

    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata {
        if path.isEmpty {
            try validate(); var info = stat()
            guard fstat(fd, &info) == 0 else { throw M3RetentionReaderError.unreadable }
            return Self.metadata(info)
        }
        return try withDirectory(Array(path.dropLast())) { parent in
            guard let name = path.last, Self.validComponent(name) else { throw M3RetentionReaderError.unsafePath }
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw M3RetentionReaderError.unreadable }
            return Self.metadata(info) // Links/nonregular entries are reported, never followed.
        }
    }

    func children(_ path: [String]) throws -> [String] { try children(path, budget: nil) }

    func children(_ path: [String], budget: M3RetentionPreviewBudget) throws -> [String] {
        try children(path, budget: Optional(budget))
    }

    private func children(_ path: [String], budget: M3RetentionPreviewBudget?) throws -> [String] {
        try withDirectory(path) { parent in
            // A separate open description avoids sharing readdir's offset even
            // with this operation's temporary parent descriptor.
            let copy = openat(parent, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard copy >= 0 else { throw M3RetentionReaderError.unreadable }
            guard let stream = fdopendir(copy) else { close(copy); throw M3RetentionReaderError.unreadable }
            defer { closedir(stream) }
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw M3RetentionReaderError.unreadable }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingCString: $0)
                    }
                }
                guard let name else { throw M3RetentionReaderError.unsafePath }
                if name != "." && name != ".." {
                    try budget?.entry() // Refuse before appending an unbounded directory listing.
                    names.append(name)
                }
            }
            return names
        }
    }

    func contents(_ path: [String], maximumBytes: Int) throws -> Data {
        try contents(path, maximumBytes: maximumBytes, expectedSize: nil)
    }

    func contents(_ path: [String], expectedSize: Int) throws -> Data {
        try contents(path, maximumBytes: expectedSize, expectedSize: expectedSize)
    }

    private func contents(_ path: [String], maximumBytes: Int, expectedSize: Int?) throws -> Data {
        try withDirectory(Array(path.dropLast())) { parent in
            guard let name = path.last, Self.validComponent(name) else { throw M3RetentionReaderError.unsafePath }
            var named = stat(), before = stat(), after = stat()
            guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { throw M3RetentionReaderError.unreadable }
            try Self.requireRegular(named, device: identity.device)
            let child = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard child >= 0 else { throw M3RetentionReaderError.unreadable }
            defer { close(child) }
            guard fstat(child, &before) == 0, Self.metadata(before) == Self.metadata(named) else {
                throw M3RetentionReaderError.identityChanged
            }
            try Self.requireRegular(before, device: identity.device)
            guard before.st_size >= 0, before.st_size <= maximumBytes else { throw M3RetentionReaderError.oversized }
            if let expectedSize, before.st_size != expectedSize { throw M3RetentionPreviewError.sourceMismatch }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                // Preview reserves the exact observed size. Do not probe beyond
                // it; final fstat/named checks below still detect growth/shrink.
                if let expectedSize, data.count == expectedSize { break }
                let allowed = expectedSize.map { min(buffer.count, $0 - data.count) } ?? buffer.count
                let count = Darwin.read(child, &buffer, allowed)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw M3RetentionReaderError.unreadable }
                if count == 0 { break }
                guard data.count + count <= maximumBytes else { throw M3RetentionReaderError.oversized }
                data.append(contentsOf: buffer.prefix(count))
            }
            guard fstat(child, &after) == 0, Self.metadata(before) == Self.metadata(after),
                  fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.metadata(after) == Self.metadata(named), data.count == before.st_size else {
                throw M3RetentionReaderError.identityChanged
            }
            return data
        }
    }

    private func withDirectory<T>(_ path: [String], _ body: (Int32) throws -> T) throws -> T {
        try validate()
        guard path.allSatisfy(Self.validComponent) else { throw M3RetentionReaderError.unsafePath }
        // New description, not dup(root): each enumeration starts at offset 0.
        let start = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard start >= 0 else { throw M3RetentionReaderError.unreadable }
        var opened = [Pin(name: ".", fd: start, identity: identity)]
        defer { for pin in opened.reversed() { close(pin.fd) } }
        for name in path {
            let next = openat(opened.last!.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw M3RetentionReaderError.unsafePath }
            var info = stat()
            guard fstat(next, &info) == 0 else { close(next); throw M3RetentionReaderError.unreadable }
            do { try M3RetentionFileIdentity(info).requireDevice(identity.device) }
            catch { close(next); throw error }
            opened.append(.init(name: name, fd: next, identity: .init(info)))
        }
        func check() throws {
            try validate()
            for (index, pin) in opened.enumerated() {
                var info = stat()
                let parent = index == 0 ? fd : opened[index - 1].fd
                guard fstatat(parent, pin.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFDIR,
                      M3RetentionFileIdentity(info) == pin.identity else { throw M3RetentionReaderError.identityChanged }
            }
        }
        try check(); let value = try body(opened.last!.fd); try check(); return value
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private static func regularIdentity(at parent: Int32, name: String, device: UInt64) throws -> M3RetentionFileIdentity {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw M3RetentionReaderError.unreadable }
        try requireRegular(info, device: device)
        return .init(info)
    }

    private static func requireRegular(_ info: stat, device: UInt64) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw M3RetentionReaderError.unsafeFile }
        try M3RetentionFileIdentity(info).requireDevice(device)
    }

    private static func metadata(_ value: stat) -> M3RetentionFileMetadata {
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
