import AppKit
import CryptoKit
import Darwin
import Foundation
import GentleLoopCore
import Security

public enum M3ExecutorAdmissionError: Error, Equatable {
    case unavailable, unsafeScope, unverifiedOwner, activationUnavailable
}

public enum ScheduledRestPlanningError: Error { case busy }

/// Launch-only scope. No store authority or product state lives here.
public struct M3ExecutorLaunchScope: Sendable {
    let directory: URL
    let identity: String
    public let isolatedDataRoot: URL?
    /// The calendar scheduled breaks execute, and the private folder that keeps
    /// their selection, planning gate and per-day successors. An isolated scope
    /// keeps both inside its own directory; production uses the live store and a
    /// per-user folder beside it, never the launch directory.
    public let calendarDataRoot: URL
    let calendarDirectory: URL

    public static func resolve(arguments: [String]) throws -> Self {
        #if DEBUG
        if let index = arguments.firstIndex(of: "--gl-launch-check-scope") {
            guard arguments.filter({ $0 == "--gl-launch-check-scope" }).count == 1,
                  index + 1 < arguments.count else { throw M3ExecutorAdmissionError.unsafeScope }
            let url = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            let prefix = "gentle-loop-launch-check-"
            guard url.deletingLastPathComponent().path == "/private/tmp",
                  url.lastPathComponent.hasPrefix(prefix),
                  let nonce = UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))),
                  url.path == arguments[index + 1] else { throw M3ExecutorAdmissionError.unsafeScope }
            let scope = Self(directory: url, identity: "test:\(nonce.uuidString)",
                             isolatedDataRoot: url.appending(path: "data"),
                             calendarDataRoot: url.appending(path: "data"), calendarDirectory: url)
            // Only a pre-created, private scope from the test factory is accepted.
            let pin = try ControlDirectory(url: url, create: false)
            let marker = try pin.openFile("scope", create: false)
            defer { Darwin.close(marker) }
            var bytes = [UInt8](repeating: 0, count: 64)
            let count = read(marker, &bytes, bytes.count)
            guard count == nonce.uuidString.utf8.count,
                  String(bytes: bytes.prefix(count), encoding: .utf8) == nonce.uuidString else {
                throw M3ExecutorAdmissionError.unsafeScope
            }
            return scope
        }
        #endif
        let live = try LiveDataStoreRoot.defaultURL()
        let edition = GentleLoopDataEdition.current
        // A Debug acceptance root owns its own scheduled-breaks folder, so two
        // checks never read, bind to or clean up each other's day records.
        let breaks = LiveDataStoreRoot.isProductionHistoryCheck(arguments: CommandLine.arguments)
            ? live.lastPathComponent + " Scheduled Breaks" : edition.scheduledBreaksFolderName
        guard let userDirectory = GentleLoopDataEdition.userDirectory() else { throw M3ExecutorAdmissionError.unavailable }
        return Self(directory: URL(fileURLWithPath: edition.executorDirectoryPath(userDirectory: userDirectory), isDirectory: true),
                    identity: "production:\(geteuid())", isolatedDataRoot: nil, calendarDataRoot: live,
                    calendarDirectory: live.deletingLastPathComponent()
                        .appending(path: breaks, directoryHint: .isDirectory))
    }

    /// The scope whose calendar is this data root, when scheduled breaks can
    /// execute it: the live store, or in Debug an owned test scope's calendar.
    /// Any other root is never executed.
    public static func executing(dataRoot: URL) throws -> Self? {
        func path(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        let production = try resolve(arguments: [])
        if path(production.calendarDataRoot) == path(dataRoot) { return production }
        #if DEBUG
        // Test scopes are named by their exact /private/tmp path; Foundation
        // may spell an existing one through the /tmp link.
        var parent = dataRoot.deletingLastPathComponent().path
        if parent.hasPrefix("/tmp/") { parent = "/private" + parent }
        if dataRoot.lastPathComponent == "data", parent.hasPrefix("/private/tmp/gentle-loop-launch-check-") {
            return try resolve(arguments: ["--gl-launch-check-scope", parent])
        }
        #endif
        return nil
    }

    /// The executor a scheduled-breaks day is bound to. A test scope is bound to
    /// its exact directory. The production executor's directory can be a new one
    /// after a restart, so production days are bound to the per-user identity,
    /// and a day can resume and be followed after a restart.
    func calendarExecutor() throws -> String {
        guard isolatedDataRoot != nil else { return identity }
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { throw M3ExecutorAdmissionError.unsafeScope }
        return "\(identity):\(info.st_dev):\(info.st_ino)"
    }

    /// Whether a day recorded by `recorded` belongs to the executor `expected`.
    /// Production days recorded before the stable binding carried the then
    /// directory's device and inode after the per-user identity.
    static func sameCalendarExecutor(_ recorded: String, _ expected: String) -> Bool {
        if recorded == expected { return true }
        let parts = recorded.split(separator: ":", omittingEmptySubsequences: false)
        return expected.hasPrefix("production:") && expected.split(separator: ":").count == 2
            && parts.count == 4 && parts.prefix(2).joined(separator: ":") == expected
            && parts.suffix(2).allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// Left by the two-process build while scheduled breaks owned this
    /// calendar. The planner app's executor honours it once and removes it.
    public var scheduledRestSelectionURL: URL { calendarDirectory.appending(path: "scheduled-rest-selection.json") }

    /// Serializes CLI plan writes and Clear History's removal of executed
    /// days. Execution never refuses a plan edit here: the planner app's
    /// executor applies changed blocks that have not started.
    public func withPlanningGate<T>(_ operation: () throws -> T) throws -> T {
        let lock = try acquirePlanningGate()
        defer { try? lock.close() }
        return try operation()
    }

    /// Opening the handle reserves the same calendar gate for the whole handoff,
    /// including the store's asynchronous orderly shutdown.
    func acquirePlanningGate() throws -> FileHandle {
        let pin = try ControlDirectory(url: calendarDirectory, create: isolatedDataRoot == nil)
        let name = "scheduled-planning.lock"
        let fd = try pin.openFile(name, create: true)
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ScheduledRestPlanningError.busy }
        try pin.validateFile(fd, name: name)
        return lock
    }

    #if DEBUG
    /// Creates a fresh exclusively owned live-test scope. Never reuses a profile.
    public static func makeOwnedTestScope() throws -> Self {
        let nonce = UUID()
        let url = URL(fileURLWithPath: "/private/tmp/gentle-loop-launch-check-\(nonce.uuidString)", isDirectory: true)
        guard mkdir(url.path, S_IRWXU) == 0 else { throw M3ExecutorAdmissionError.unsafeScope }
        let pin = try ControlDirectory(url: url, create: false)
        let marker = try pin.openFile("scope", create: true)
        defer { Darwin.close(marker) }
        let bytes = Array(nonce.uuidString.utf8)
        guard write(marker, bytes, bytes.count) == bytes.count else { throw M3ExecutorAdmissionError.unavailable }
        return try resolve(arguments: ["--gl-launch-check-scope", url.path])
    }
    #endif
}

public enum M3ExecutorLaunchResult {
    case owner(M3ProductionExecutorAdmission)
    case activationQueued
}

/// Per-user process-lifetime admission, independent of the data-root protocol.
/// The owner intentionally has no release API: even a failed checkpoint or the
/// lifecycle watchdog cannot let another App enter while this process can write.
public final class M3ProductionExecutorAdmission: @unchecked Sendable {
    private let directory: ControlDirectory
    private let lockFD: Int32
    private let listener: Int32
    private let endpoint: String
    private let process: ProcessIdentity
    private let scope: String
    private let nativeDataRoot: URL?
    private var admitted = false
    private let requirement: SecRequirement
    private let state = NSLock()
    private var source: (any DispatchSourceRead)?
    private var activation: (@MainActor @Sendable () -> Void)?
    private var pendingActivation = false
    private var calendarReservation: UUID?

    func isolatedCalendarScope(for source: CoreDataM3DataRepository) throws -> String {
        try requireNativeOwner()
        guard source.rootAdmission?.rootURL.path == calendarDataRoot.path,
              source.storeURL.path == calendarDataRoot.appending(path: M3DataBootstrap.storeFilename).path else {
            throw M3NativeSessionError.invalidAuthority
        }
        // A fresh production calendar has no scheduled-breaks folder until its
        // first run; create it (owner-only, verified) before anything lists it.
        // An isolated test calendar must already exist.
        _ = try ControlDirectory(url: calendarDirectory, create: nativeDataRoot == nil)
        return calendarExecutor
    }

    func reserveIsolatedCalendar(source: CoreDataM3DataRepository) throws -> UUID {
        _ = try isolatedCalendarScope(for: source)
        return try state.withLock {
            guard calendarReservation == nil else { throw M3IsolatedHandoverError.alreadyOpen }
            let id = UUID()
            calendarReservation = id
            return id
        }
    }

    func releaseCalendar(_ id: UUID) {
        state.withLock {
            if calendarReservation == id { calendarReservation = nil }
        }
    }

    func bindCalendarSuccessor(_ calendar: M3IsolatedCalendarPin, repository: CoreDataM3DataRepository) throws -> M3NativeExecutorBinding {
        try requireNativeOwner()
        guard state.withLock({ calendarReservation == calendar.reservation }),
              calendar.source.rootAdmission?.rootURL.path == calendarDataRoot.path,
              let admission = repository.rootAdmission,
              admission.rootURL.path == calendar.successorURL.path,
              admission.rootURL.deletingLastPathComponent().path == calendarDirectory.path else {
            throw M3NativeSessionError.invalidAuthority
        }
        let binding = M3NativeExecutorBinding(owner: self, repository: repository,
            root: .init(admission.stamp), domain: "isolated", executorScope: try successorExecutor(repository),
            process: "\(process.pid):\(process.seconds):\(process.microseconds)")
        binding.calendar = calendar
        return binding
    }

    /// New days are bound to the stable calendar executor. A day recorded
    /// before that binding carries the same per-user production identity
    /// followed by its then directory's device and inode; it keeps the label
    /// it was recorded with so the same day can still resume.
    private func successorExecutor(_ repository: CoreDataM3DataRepository) throws -> String {
        #if DEBUG
        if state.withLock({ legacyCalendarBinding }) { return scope }
        #endif
        guard let recorded = try M3NativeReceiptAuthority.audit(repository.loadSnapshot())?.origin.executorScope,
              recorded != calendarExecutor,
              M3ExecutorLaunchScope.sameCalendarExecutor(recorded, calendarExecutor) else { return calendarExecutor }
        return recorded
    }

    #if DEBUG
    private var legacyCalendarBinding = false
    /// Binds new days as builds before the stable binding did.
    func bindCalendarDaysAsLegacyForTesting() { state.withLock { legacyCalendarBinding = true } }
    #endif

    #if DEBUG
    private var malformedAcknowledgment = false
    func sendMalformedAcknowledgmentForTesting() { state.withLock { malformedAcknowledgment = true } }
    #endif
    // Retain admitted owners until OS process teardown. No durable-drain callback
    // releases this guard. CLOEXEC prevents a launched child from inheriting it.
    private static let retained = OSAllocatedOwners()

    public static func enter(scope: M3ExecutorLaunchScope) throws -> M3ExecutorLaunchResult {
        try retained.begin(scope.directory.path)
        let candidate = try Self(scope: scope)
        if try candidate.acquire() {
            retained.append(candidate)
            candidate.startListening()
            return .owner(candidate)
        }
        try candidate.requestActivation()
        return .activationQueued
    }

    /// Runs construction only for an admitted owner. A nil result must exit
    /// before any further product construction. The app and process tests share
    /// this boundary; the owner is retained even if construction throws.
    public static func start<T>(scope: M3ExecutorLaunchScope,
                                construct: (M3ProductionExecutorAdmission) throws -> T) throws -> T? {
        switch try enter(scope: scope) {
        case .owner(let owner): return try construct(owner)
        case .activationQueued: return nil
        }
    }

    @MainActor public func readyToActivate(_ action: @escaping @MainActor @Sendable () -> Void) {
        let pending = state.withLock {
            activation = action
            let pending = pendingActivation
            pendingActivation = false
            return pending
        }
        if pending { action() }
    }

    /// Scheduled breaks execute this calendar; its successors live in `calendarDirectory`.
    private let calendarExecutor: String
    let calendarDataRoot: URL
    let calendarDirectory: URL

    private init(scope: M3ExecutorLaunchScope) throws {
        nativeDataRoot = scope.isolatedDataRoot
        calendarDataRoot = scope.calendarDataRoot
        calendarDirectory = scope.calendarDirectory
        directory = try ControlDirectory(url: scope.directory, create: scope.isolatedDataRoot == nil)
        // Do not reopen this inode in an admitted process: POSIX record locks are
        // released by closing ANY descriptor for that inode in the same process.
        lockFD = try directory.openFile("executor.lock", create: true)
        do {
            process = try ProcessIdentity.read(getpid())
            self.scope = "\(scope.identity):\(directory.device):\(directory.inode)"
            calendarExecutor = scope.isolatedDataRoot == nil ? scope.identity : self.scope
            requirement = try Self.selfRequirement()
            endpoint = Self.endpoint(process)
            listener = try Self.listen(at: directory.url.appending(path: endpoint).path)
        } catch {
            Darwin.close(lockFD)
            throw error
        }
    }

    private func acquire() throws -> Bool {
        try directory.validateFile(lockFD, name: "executor.lock")
        var lock = Self.recordLock()
        if fcntl(lockFD, F_SETLK, &lock) == 0 {
            try directory.validateFile(lockFD, name: "executor.lock")
            admitted = true
            return true
        }
        guard errno == EACCES || errno == EAGAIN else { throw M3ExecutorAdmissionError.unavailable }
        return false
    }

    /// A retained, genuinely admitted owner binds one managed attachment. No
    /// second descriptor is opened for the POSIX record-lock inode.
    func bindNativeSession(repository: CoreDataM3DataRepository) throws -> M3NativeExecutorBinding {
        try requireNativeOwner()
        guard let admission = repository.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        let expected: URL
        if let nativeDataRoot { expected = nativeDataRoot }
        else {
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: false)
            expected = LiveDataStoreRoot.resolve(applicationSupportDirectory: support)
        }
        guard admission.rootURL.path == expected.path,
              repository.storeURL.deletingLastPathComponent().path == expected.path else {
            throw M3NativeSessionError.invalidAuthority
        }
        _ = try repository.sampleNativeRecoveryAuthority()
        return M3NativeExecutorBinding(owner: self, repository: repository,
            root: .init(admission.stamp), domain: nativeDataRoot == nil ? "production" : "isolated",
            executorScope: scope, process: "\(process.pid):\(process.seconds):\(process.microseconds)")
    }

    fileprivate func requireNativeOwner() throws {
        guard admitted, try ProcessIdentity.read(getpid()) == process else { throw M3NativeSessionError.invalidAuthority }
        try directory.validateFile(lockFD, name: "executor.lock")
    }

    private func ownerIdentity() throws -> ProcessIdentity {
        try directory.validateFile(lockFD, name: "executor.lock")
        var lock = Self.recordLock()
        guard fcntl(lockFD, F_GETLK, &lock) == 0,
              lock.l_type == Int16(F_WRLCK), lock.l_pid > 0,
              lock.l_pid != getpid() else { throw M3ExecutorAdmissionError.unverifiedOwner }
        return try ProcessIdentity.read(lock.l_pid)
    }

    private static func recordLock() -> flock {
        var lock = flock()
        lock.l_type = Int16(F_WRLCK); lock.l_whence = Int16(SEEK_SET)
        lock.l_start = 0; lock.l_len = 1
        return lock
    }

    private static func endpoint(_ identity: ProcessIdentity) -> String {
        let key = "\(identity.pid):\(identity.seconds):\(identity.microseconds)"
        return SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() + ".s"
    }

    private func requestActivation() throws {
        let owner = try ownerIdentity()
        let socket = try Self.socket()
        defer { Darwin.close(socket) }
        try Self.address(directory.url.appending(path: Self.endpoint(owner)).path) { address, size in
            guard Darwin.connect(socket, address, size) == 0 else {
                throw M3ExecutorAdmissionError.activationUnavailable
            }
        }
        try verifyPeer(socket, expected: owner)
        guard try ownerIdentity() == owner else { throw M3ExecutorAdmissionError.unverifiedOwner }
        let nonce = UUID().uuidString
        try Self.send(Message(scope: scope, nonce: nonce, process: process), on: socket)
        let response = try Self.receive(on: socket)
        // The peer may close immediately after its ACK. Credentials were bound
        // to this connected socket before sending; recheck the live kernel owner
        // below, rather than querying a now-disconnected socket.
        guard response.scope == scope, response.nonce == nonce, response.process == owner,
              try ownerIdentity() == owner else { throw M3ExecutorAdmissionError.unverifiedOwner }
    }

    private func startListening() {
        let queue = DispatchQueue(label: "com.gentleloop.launch-activation")
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in self?.acceptRequest() }
        source.resume()
    }

    private func acceptRequest() {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { Darwin.close(client) }
        do {
            try Self.configure(client)
            let request = try Self.receive(on: client)
            guard request.scope == scope, UUID(uuidString: request.nonce) != nil else {
                throw M3ExecutorAdmissionError.unverifiedOwner
            }
            try verifyPeer(client, expected: request.process)
            try directory.validateFile(lockFD, name: "executor.lock")
            // Only this admitted object's handler can acknowledge a request.
            let action: (@MainActor @Sendable () -> Void)? = state.withLock {
                if let activation { return activation }
                pendingActivation = true
                return nil
            }
            if let action { Task { @MainActor in action() } }
            #if DEBUG
            if state.withLock({ malformedAcknowledgment }) {
                let bytes = Array("invalid-json\n".utf8)
                _ = Darwin.send(client, bytes, bytes.count, 0)
                return
            }
            #endif
            try Self.send(Message(scope: scope, nonce: request.nonce, process: process), on: client)
        } catch {
            // One bounded refusal; no data alert, takeover, or background retry.
        }
    }

    private func verifyPeer(_ socket: Int32, expected: ProcessIdentity) throws {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout.size(ofValue: token) else { throw M3ExecutorAdmissionError.unverifiedOwner }
        let words = withUnsafeBytes(of: token) { Array($0.bindMemory(to: UInt32.self)) }
        guard expected.pid > 0, words[1] == geteuid(), words[5] == UInt32(expected.pid),
              try ProcessIdentity.read(expected.pid) == expected else { throw M3ExecutorAdmissionError.unverifiedOwner }
        let data = withUnsafeBytes(of: token) { Data($0) }
        var peer: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &peer) == errSecSuccess,
              let peer, SecCodeCheckValidity(peer, [], requirement) == errSecSuccess else {
            throw M3ExecutorAdmissionError.unverifiedOwner
        }
    }

    private static func selfRequirement() throws -> SecRequirement {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement else { throw M3ExecutorAdmissionError.unverifiedOwner }
        return requirement
    }

    private struct Message: Codable { let scope: String; let nonce: String; let process: ProcessIdentity }
    private static func send(_ message: Message, on fd: Int32) throws {
        var bytes = try JSONEncoder().encode(message)
        bytes.append(10)
        let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        guard count == bytes.count else {
            throw M3ExecutorAdmissionError.activationUnavailable
        }
    }
    private static func receive(on fd: Int32) throws -> Message {
        var bytes = Data()
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        // Bounded single request/response, maximum 1 KiB; not a liveness poll.
        while bytes.count < 1024 {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw M3ExecutorAdmissionError.activationUnavailable }
            var readiness = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32((deadline - now + 999_999) / 1_000_000)
            let ready = poll(&readiness, 1, milliseconds)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { throw M3ExecutorAdmissionError.activationUnavailable }
            var byte: UInt8 = 0
            let received = recv(fd, &byte, 1, MSG_DONTWAIT)
            guard received == 1 else {
                throw M3ExecutorAdmissionError.activationUnavailable
            }
            if byte == 10 {
                guard let message = try? JSONDecoder().decode(Message.self, from: bytes) else {
                    throw M3ExecutorAdmissionError.activationUnavailable
                }
                return message
            }
            bytes.append(byte)
        }
        throw M3ExecutorAdmissionError.activationUnavailable
    }
    private static func socket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw M3ExecutorAdmissionError.unavailable }
        do { try configure(fd); return fd } catch { Darwin.close(fd); throw error }
    }
    private static func configure(_ fd: Int32) throws {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var one: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            throw M3ExecutorAdmissionError.unavailable
        }
    }
    private static func listen(at path: String) throws -> Int32 {
        let fd = try socket()
        do {
            try address(path) { address, size in
                guard Darwin.bind(fd, address, size) == 0, Darwin.listen(fd, 8) == 0 else {
                    throw M3ExecutorAdmissionError.unavailable
                }
            }
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw M3ExecutorAdmissionError.unavailable }
            return fd
        } catch { Darwin.close(fd); throw error }
    }
    private static func address<T>(_ path: String, body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw M3ExecutorAdmissionError.unsafeScope }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let size = socklen_t(address.sun_len)
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, size) }
        }
    }
    deinit {
        source?.cancel()
        Darwin.close(listener)
        unlinkat(directory.fd, endpoint, 0)
        Darwin.close(lockFD)
    }
}

private struct ProcessIdentity: Codable, Equatable {
    let pid: Int32
    let seconds: UInt64
    let microseconds: UInt64
    static func read(_ pid: Int32) throws -> Self {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), info.pbi_ruid == getuid() else {
            throw M3ExecutorAdmissionError.unverifiedOwner
        }
        return Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

private final class OSAllocatedOwners: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [M3ProductionExecutorAdmission] = []
    private var attempted: Set<String> = []
    func begin(_ path: String) throws {
        try lock.withLock {
            guard attempted.insert(path).inserted else { throw M3ExecutorAdmissionError.unavailable }
        }
    }
    func append(_ owner: M3ProductionExecutorAdmission) { lock.withLock { owners.append(owner) } }
}

private final class ControlDirectory {
    let url: URL
    let fd: Int32
    let device: dev_t
    let inode: ino_t
    init(url: URL, create: Bool) throws {
        self.url = url
        if create, mkdir(url.path, S_IRWXU) != 0, errno != EEXIST { throw M3ExecutorAdmissionError.unsafeScope }
        fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw M3ExecutorAdmissionError.unsafeScope
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            Darwin.close(fd); throw M3ExecutorAdmissionError.unsafeScope
        }
        device = info.st_dev; inode = info.st_ino
        try validate()
    }
    func validate() throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_ino == inode,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw M3ExecutorAdmissionError.unsafeScope
        }
    }
    func validateFile(_ file: Int32, name: String) throws {
        try validate()
        var opened = stat(), named = stat()
        guard fstat(file, &opened) == 0, fstatat(fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              named.st_uid == geteuid(), named.st_mode & S_IFMT == S_IFREG,
              named.st_mode & 0o777 == 0o600, named.st_nlink == 1 else { throw M3ExecutorAdmissionError.unsafeScope }
    }
    func openFile(_ name: String, create: Bool) throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC
        var file: Int32
        if create {
            file = openat(fd, name, flags | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
            if file < 0, errno == EEXIST { file = openat(fd, name, flags) }
        } else { file = openat(fd, name, flags) }
        guard file >= 0 else {
            throw M3ExecutorAdmissionError.unsafeScope
        }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o777 == 0o600, info.st_nlink == 1 else {
            Darwin.close(file); throw M3ExecutorAdmissionError.unsafeScope
        }
        return file
    }
    deinit { Darwin.close(fd) }
}

/// Constructible only by the genuine A19 issuer above. Persistent values alone
/// cannot manufacture this live process/attachment authority.
final class M3NativeExecutorBinding: @unchecked Sendable {
    private let owner: M3ProductionExecutorAdmission
    fileprivate let repository: CoreDataM3DataRepository
    let root: M3NativeRootIdentity
    let domain: String
    let executorScope: String
    let process: String
    fileprivate init(owner: M3ProductionExecutorAdmission, repository: CoreDataM3DataRepository,
                     root: M3NativeRootIdentity, domain: String, executorScope: String, process: String) {
        self.owner = owner; self.repository = repository; self.root = root
        self.domain = domain; self.executorScope = executorScope; self.process = process
    }
    fileprivate(set) var calendar: M3IsolatedCalendarPin?
    func withCurrentCalendar<T>(_ body: () throws -> T) throws -> T {
        if let calendar { return try calendar.withCurrentSource(body) }
        return try body()
    }
    /// Within `body`, which records a clean exit, a calendar whose execution
    /// projection changed is still admitted: closing a stale run is what lets
    /// the day's next run follow the changed calendar.
    func closingCalendar<T>(_ body: () throws -> T) throws -> T {
        if let calendar { return try calendar.closing(body) }
        return try body()
    }
    func require(_ candidate: CoreDataM3DataRepository) throws {
        try owner.requireNativeOwner()
        guard candidate === repository, let admission = candidate.rootAdmission,
              M3NativeRootIdentity(admission.stamp) == root else { throw M3NativeSessionError.invalidAuthority }
    }
}
