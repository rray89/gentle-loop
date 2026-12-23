import CryptoKit
import Darwin
import Foundation

public enum StorageRootAdmissionError: Error, Equatable, Sendable {
    case unavailable, busy, unsupportedLegacyMaintenance, staleGeneration
    case pending, incompleteFirstSetup, closed, invalidPermit, lockOrder, invalidPair
}

/// A request's provenance. Keeping this immutable prevents an old Data value
/// from acquiring a newer generation merely by retrying its persistence call.
public struct StorageRootStamp: Equatable, Sendable {
    public let rootID: UUID
    public let epoch: Int
    public let generation: UInt64
}

/// Shared by Core file stores and the platform authority. All lock acquisition
/// is nonblocking: an executor needed to finish another call must never wait.
/// Old roots are represented by nil admission, never by a fabricated identity.
public final class StorageRootAdmission: @unchecked Sendable {
    package enum Role: Sendable { case application, command }
    package static let namespace = ".gentle-loop-root-v1"
    package static let protocolEpoch = 1
    private static let permitKey = "com.gentleloop.root-call-permit"
    private static let lowerKey = "com.gentleloop.root-lower-lock"

    package enum HistoryPhase: String, Codable, Sendable { case preparing, executing }

    struct Record: Codable, Equatable {
        enum State: String, Codable { case creating, ready, pending, poisoned }
        let format: Int
        let rootID: UUID
        let epoch: Int
        let rootPath: String
        let rootDevice: UInt64
        let rootInode: UInt64
        let namespaceDevice: UInt64
        let namespaceInode: UInt64
        var generation: UInt64
        var state: State
        var operationID: UUID?
        var operationKind: String?
        var history: StorageHistoryBinding?
        var historyPhase: HistoryPhase?
        var abortedHistoryOperationID: UUID?
        var completedHistory: StorageHistoryCompletion?
        var historyCatalog: StorageHistoryCatalogIdentity? = nil
    }

    package let rootURL: URL
    package let stamp: StorageRootStamp
    package let isCreating: Bool
    package let pendingOperationID: UUID?
    package let pendingHistory: StorageHistoryBinding?
    package let completedHistory: StorageHistoryCompletion?
    package let abortedHistoryOperationID: UUID?
    private let root: PinnedFile
    private let directory: PinnedFile
    private let gate: PinnedFile
    private let attachments: PinnedFile
    private let ownerFile: PinnedFile
    private var owner: PinnedFile?
    private let stateLock = NSRecursiveLock()
    private var closed = false
    private var pinCount = 0
    private var callCount = 0
    private let creator: Bool

    #if DEBUG
    package enum TransitionFault: Int, Sendable {
        case none, afterBinding, afterStaging, afterRename, afterStateSync
    }
    private var transitionFault: TransitionFault = .none
    private var faultForReady = true
    package func setTransitionFaultForTesting(_ fault: TransitionFault, ready: Bool = true) {
        stateLock.withLock { transitionFault = fault; faultForReady = ready }
    }
    #endif

    private func writeControlRecord(_ record: Record) throws {
        #if DEBUG
        let fault = stateLock.withLock { (record.state == .ready) == faultForReady ? transitionFault.rawValue : 0 }
        try Self.write(record, directory: directory, interruptAt: fault)
        #else
        try Self.write(record, directory: directory)
        #endif
    }

    /// Only an absent root can be born into this protocol. An existing empty
    /// directory is still an old root: its prior participants are not known.
    package static func join(at url: URL, role: Role) throws -> StorageRootAdmission? {
        guard url.isFileURL, url.path.hasPrefix("/"),
              url.path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw StorageRootAdmissionError.invalidPair
        }
        var created = false
        if !FileManager.default.fileExists(atPath: url.path), role == .application {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if mkdir(url.path, S_IRWXU) == 0 { created = true }
            else if errno != EEXIST { throw StorageRootAdmissionError.unavailable }
        }
        let namespace = url.appending(path: Self.namespace, directoryHint: .isDirectory)
        if !created && !FileManager.default.fileExists(atPath: namespace.path) { return nil }
        return try Self(rootURL: url, role: role, creating: created)
    }

    private init(rootURL: URL, role: Role, creating: Bool) throws {
        self.rootURL = rootURL
        creator = creating
        isCreating = creating
        root = try PinnedFile(url: rootURL, directory: true)
        let path = rootURL.appending(path: Self.namespace, directoryHint: .isDirectory)
        if creating, mkdir(path.path, S_IRWXU) != 0 { throw StorageRootAdmissionError.unavailable }
        directory = try PinnedFile(url: path, directory: true)
        gate = try PinnedFile(url: path.appending(path: "calls.lock"), create: creating)
        attachments = try PinnedFile(url: path.appending(path: "attachments.lock"), create: creating)
        ownerFile = try PinnedFile(url: path.appending(path: "owner.lock"), create: creating)
        if role == .application {
            try ownerFile.lock(LOCK_EX)
            self.owner = ownerFile
        }
        let initialGate = gate
        try initialGate.lock(creating || role == .application ? LOCK_EX : LOCK_SH)
        defer { initialGate.unlock() }
        let record: Record
        if creating {
            record = Record(format: 1, rootID: UUID(), epoch: Self.protocolEpoch, rootPath: rootURL.path,
                            rootDevice: UInt64(bitPattern: Int64(root.device)), rootInode: root.inode,
                            namespaceDevice: UInt64(bitPattern: Int64(directory.device)), namespaceInode: directory.inode,
                            generation: 1, state: .creating, operationID: nil, operationKind: nil)
            try Self.write(record, directory: directory)
        } else {
            record = try Self.read(directory: directory, recovery: role == .application)
        }
        guard record.rootPath == rootURL.path,
              record.rootDevice == UInt64(bitPattern: Int64(root.device)), record.rootInode == root.inode,
              record.namespaceDevice == UInt64(bitPattern: Int64(directory.device)), record.namespaceInode == directory.inode,
              directory.device == root.device, gate.device == root.device,
              attachments.device == root.device, ownerFile.device == root.device else { throw StorageRootAdmissionError.invalidPair }
        if !creating {
            if role == .application, record.state == .creating {
                throw StorageRootAdmissionError.incompleteFirstSetup
            }
            guard record.state == .ready || (role == .application && record.state == .pending) else {
                throw StorageRootAdmissionError.pending
            }
        }
        if role == .application, record.state == .pending,
           let transition = try Self.transition(in: directory), transition.target == record,
           transition.source?.state == .ready {
            // A bound ready->pending transition precedes all content work.
            // Finish only that exact control publication under gate EX.
            try Self.write(record, directory: directory)
        }
        pendingOperationID = record.operationID
        pendingHistory = record.history; completedHistory = record.completedHistory
        abortedHistoryOperationID = record.abortedHistoryOperationID
        stamp = StorageRootStamp(rootID: record.rootID, epoch: record.epoch, generation: record.generation)
    }

    private init(successorOf prior: StorageRootAdmission, generation: UInt64, completion: StorageHistoryCompletion? = nil, abortedOperationID: UUID? = nil) {
        rootURL = prior.rootURL
        stamp = StorageRootStamp(rootID: prior.stamp.rootID, epoch: prior.stamp.epoch, generation: generation)
        isCreating = false; pendingOperationID = nil; pendingHistory = nil
        completedHistory = completion ?? prior.completedHistory; creator = false
        abortedHistoryOperationID = abortedOperationID ?? prior.abortedHistoryOperationID
        root = prior.root; directory = prior.directory; gate = prior.gate; attachments = prior.attachments
        ownerFile = prior.ownerFile
        owner = prior.owner
        prior.owner = nil
        prior.closed = true
    }

    /// Failure-only Debug evidence. No retry, sleep, descriptor ownership or
    /// lock-order change; Release invokes the same original flock directly.
    private func diagnosticLock(_ file: PinnedFile, _ operation: Int32, site: String,
                                operationID: UUID? = nil) throws {
        #if DEBUG
        try file.lock(operation) { code in
            self.reportRefusal(site: site, operationID: operationID, code: code)
        }
        #else
        try file.lock(operation)
        #endif
    }

    #if DEBUG
    private func reportRefusal(site: String, operationID: UUID?, code: Int32?) {
        let pins = stateLock.withLock { pinCount }
        let line = "ROOT_ADMISSION_REFUSAL pid=\(getpid()) uptime=\(ProcessInfo.processInfo.systemUptime) root=\(stamp.rootID) generation=\(stamp.generation) operation=\(operationID?.uuidString ?? pendingOperationID?.uuidString ?? "none") site=\(site) errno=\(code.map(String.init) ?? "none") pins=\(pins)\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
    #endif

    /// This operation validates only the root protocol boundary. It does not
    /// certify retention content, sanitize copies, or permit history deletion.
    package func beginProtocolValidation() throws -> UUID {
        guard owner != nil, !Self.hasCallerHeldLowerLock,
              Thread.current.threadDictionary[Self.permitKey] == nil else { throw StorageRootAdmissionError.invalidPermit }
        StorageOffMainWrite.waitForWrites()
        let lock = try gate.reopen(); try diagnosticLock(lock, LOCK_EX, site: "begin-gate-ex"); defer { lock.unlock() }
        try validate(closing: false)
        try requireNoContentOperation()
        var record = try Self.read(directory: directory)
        guard record.state == .ready, record.generation < UInt64.max else { throw StorageRootAdmissionError.invalidPair }
        record.state = .pending; record.operationID = UUID(); record.operationKind = "protocolValidation"
        try writeControlRecord(record)
        return record.operationID!
    }

    /// Platform-private protocol validation supplies real metadata and SDK pin
    /// evidence. Ordinary storage calls can only borrow this active scope;
    /// no gate acquisition is permitted from inside context/L/M.
    package func withProtocolValidation<T>(operationID: UUID, drainingAttachments: Bool,
                                          _ body: (StorageCallPermit) throws -> T) throws -> T {
        guard owner != nil, !Self.hasCallerHeldLowerLock,
              Thread.current.threadDictionary[Self.permitKey] == nil else { throw StorageRootAdmissionError.invalidPermit }
        StorageOffMainWrite.waitForWrites()
        let lock = try gate.reopen(); try diagnosticLock(lock, LOCK_EX, site: "finish-gate-ex", operationID: operationID); defer { lock.unlock() }
        try validate(closing: true)
        let record = try Self.read(directory: directory, recovery: true)
        guard record.state == .pending, record.operationKind == "protocolValidation", record.operationID == operationID,
              record.generation == stamp.generation else { throw StorageRootAdmissionError.invalidPair }
        try requireNoContentOperation()
        let drain: PinnedFile?
        if drainingAttachments {
            guard stateLock.withLock({ pinCount == 0 }) else {
                #if DEBUG
                reportRefusal(site: "local-pin-count", operationID: operationID, code: nil)
                #endif
                throw StorageRootAdmissionError.busy
            }
            let descriptor = try attachments.reopen(); try diagnosticLock(descriptor, LOCK_EX, site: "attachment-ex", operationID: operationID); drain = descriptor
        } else { drain = nil }
        try stateLock.withLock {
            guard !closed else { throw StorageRootAdmissionError.closed }
            callCount += 1
        }
        let permit = StorageCallPermit(admission: self, operationID: operationID, drain: drain)
        defer { permit.invalidate(); stateLock.withLock { callCount -= 1 } }
        return try permit.withBorrowed { try body(permit) }
    }

    /// Only protocol-pair completion, not a generic completion or retention
    /// receipt. The platform calls this after validating its actual V3 metadata.
    package func completeProtocolValidation(using permit: StorageCallPermit,
                                           rootID: UUID, epoch: Int,
                                           canonicalPin: StorageAttachmentPin) throws -> StorageRootAdmission {
        try permit.check(admission: self)
        guard let operationID = permit.operationID else { throw StorageRootAdmissionError.invalidPermit }
        try validatePair(rootID: rootID, epoch: epoch)
        try root.validate(); try directory.validate(); try gate.validate(); try attachments.validate(); try ownerFile.validate()
        var record = try Self.read(directory: directory, recovery: true)
        guard record.state == .pending, record.operationKind == "protocolValidation", record.operationID == operationID,
              record.generation == stamp.generation, record.generation < UInt64.max,
              canonicalPin.admission === self, canonicalPin.lock != nil,
              stateLock.withLock({ pinCount == 1 }) else { throw StorageRootAdmissionError.invalidPair }
        if let drain = permit.drain {
            guard canonicalPin.lock === drain else { throw StorageRootAdmissionError.invalidPermit }
            // Gate EX still excludes ordinary openers throughout the conversion.
            try diagnosticLock(drain, LOCK_SH, site: "completion-ex-to-sh", operationID: operationID)
            permit.drainIsExclusive = false
        }
        record.generation += 1; record.state = .ready; record.operationID = nil; record.operationKind = nil
        try writeControlRecord(record)
        let successor = StorageRootAdmission(successorOf: self, generation: record.generation)
        stateLock.withLock { pinCount = 0 }
        successor.pinCount = 1
        canonicalPin.admission = successor
        return successor
    }

    /// The History owner freezes exact sources/catalog while this outer gate
    /// is exclusive. A failed freeze publishes nothing. Content cannot begin
    /// until its returned binding has durably become pending.
    package func withNewHistoryClear<T>(expectedStamp: StorageRootStamp,
        freeze: (StorageCallPermit) throws -> StorageHistoryBinding,
        run: (StorageCallPermit, StorageHistoryBinding) throws -> T) throws -> T {
        try requireOuterOwner(expectedStamp)
        let lock = try gate.reopen(); try diagnosticLock(lock, LOCK_EX, site: "begin-gate-ex"); defer { lock.unlock() }
        try validate(closing: false)
        try requireNoResetOperation()
        var record = try Self.read(directory: directory)
        guard record.state == .ready else { throw StorageRootAdmissionError.pending }
        let binding = try scopedPermit { try freeze($0) }
        try binding.validate()
        guard binding.rootID == stamp.rootID, binding.epoch == stamp.epoch,
              binding.sourceGeneration == stamp.generation,
              record.completedHistory?.binding.operationID != binding.operationID,
              record.abortedHistoryOperationID != binding.operationID,
              try Self.read(directory: directory) == record else { throw StorageRootAdmissionError.invalidPair }
        record.state = .pending; record.operationID = binding.operationID
        record.operationKind = "historyClear"; record.history = binding; record.historyPhase = .preparing
        try writeControlRecord(record)
        return try scopedPermit(operationID: binding.operationID) { permit in
            let result = try run(permit, binding)
            guard permit.completedHistory else { throw StorageRootAdmissionError.pending }
            return result
        }
    }

    package func withPendingHistoryClear<T>(binding: StorageHistoryBinding,
        run: (StorageCallPermit) throws -> T) throws -> T {
        try requireOuterOwner(stamp)
        try binding.validate()
        let lock = try gate.reopen(); try diagnosticLock(lock, LOCK_EX, site: "finish-gate-ex", operationID: binding.operationID); defer { lock.unlock() }
        try validate(closing: true)
        try requireNoResetOperation()
        let record = try Self.read(directory: directory, recovery: true)
        guard record.state == .pending, record.operationKind == "historyClear", record.history == binding,
              binding.sourceGeneration == stamp.generation else { throw StorageRootAdmissionError.invalidPair }
        return try scopedPermit(operationID: binding.operationID) { permit in
            let result = try run(permit)
            guard permit.completedHistory else { throw StorageRootAdmissionError.pending }
            return result
        }
    }

    /// Called outside every repository context/L/M, after explicit local close.
    /// A peer pin produces busy, never a wait on the executor needed to detach.
    package func drainHistoryAttachments(using permit: StorageCallPermit) throws {
        try requireHistoryPermit(permit)
        guard !Self.hasCallerHeldLowerLock, permit.execution == nil,
              stateLock.withLock({ pinCount == 0 }), permit.drain == nil else {
            #if DEBUG
            reportRefusal(site: "local-pin-count", operationID: permit.operationID, code: nil)
            #endif
            throw StorageRootAdmissionError.busy
        }
        let descriptor = try attachments.reopen(); try diagnosticLock(descriptor, LOCK_EX, site: "attachment-ex", operationID: permit.operationID)
        permit.drain = descriptor; permit.drainIsExclusive = true
    }

    /// Content execution may remove a registered retired store member only
    /// while the same active operation still owns actual attachment EX. This
    /// state is set by successful flock, never by a caller-supplied receipt.
    package func requireHistoryAttachmentsDrained(using permit: StorageCallPermit) throws {
        try requireExecutingHistory(using: permit)
        try root.validate(); try directory.validate(); try gate.validate(); try attachments.validate(); try ownerFile.validate()
        guard let drain = permit.drain, permit.drainIsExclusive,
              drain.device == attachments.device, drain.inode == attachments.inode else {
            throw StorageRootAdmissionError.invalidPermit
        }
        try drain.validate()
    }

    package func completeHistoryClear(using permit: StorageCallPermit, completion: StorageHistoryCompletion,
        rootID: UUID, epoch: Int, canonicalPin: StorageAttachmentPin) throws -> StorageRootAdmission {
        try requireHistoryPermit(permit)
        guard try historyPhase(using: permit) == .executing else { throw StorageRootAdmissionError.pending }
        try completion.validate(); try validatePair(rootID: rootID, epoch: epoch)
        if let transition = try Self.transition(in: directory) {
            // Completed content may retry only its exact ready publication.
            // The ordinary mutation guard still refuses every transition.
            guard transition.source?.historyPhase == .executing,
                  transition.target.state == .ready,
                  transition.target.completedHistory == completion else { throw StorageRootAdmissionError.pending }
        }
        var record = try Self.read(directory: directory, recovery: true)
        guard completion.binding == record.history,
              canonicalPin.admission === self, canonicalPin.lock != nil,
              stateLock.withLock({ pinCount == 1 }) else { throw StorageRootAdmissionError.invalidPair }
        // The content owner checks the typed journal and its full membership.
        // These independent exact-file checks bind that receipt to disk, with
        // synchronization before publishing the root's completed generation.
        try syncHistoryFile(completion.binding.journalPath, digest: completion.completedJournalDigest)
        try syncHistoryFile(completion.binding.backupPath, digest: completion.backupResultDigest)
        for slot in [completion.binding.initialStagingPath, completion.binding.journalStagingPath,
                     completion.binding.backupStagingPath] {
            var info = stat()
            guard lstat(rootURL.appending(path: slot).path, &info) != 0, errno == ENOENT else {
                throw StorageRootAdmissionError.pending
            }
        }
        if let drain = permit.drain {
            guard canonicalPin.lock === drain else { throw StorageRootAdmissionError.invalidPermit }
            try diagnosticLock(drain, LOCK_SH, site: "completion-ex-to-sh", operationID: permit.operationID) // Outer gate EX still excludes all openers.
            permit.drainIsExclusive = false
        }
        record.generation += 1; record.state = .ready; record.operationID = nil; record.operationKind = nil
        record.history = nil; record.historyPhase = nil; record.completedHistory = completion
        try writeControlRecord(record)
        let successor = StorageRootAdmission(successorOf: self, generation: record.generation, completion: completion)
        stateLock.withLock { pinCount = 0 }; successor.pinCount = 1
        canonicalPin.admission = successor; permit.completedHistory = true
        return successor
    }

    package func requireHistoryCall(using permit: StorageCallPermit) throws {
        try requireHistoryPermit(permit)
    }

    package func historyBinding(using permit: StorageCallPermit) throws -> StorageHistoryBinding {
        try requireHistoryPermit(permit)
        guard let binding = try Self.read(directory: directory, recovery: true).history else {
            throw StorageRootAdmissionError.invalidPair
        }
        return binding
    }

    package func historyPhase(using permit: StorageCallPermit) throws -> HistoryPhase {
        try requireHistoryPermit(permit)
        guard let phase = try Self.read(directory: directory, recovery: true).historyPhase else {
            throw StorageRootAdmissionError.invalidPair
        }
        return phase
    }

    /// The content owner first strictly validates the initial v3 journal. Core
    /// then checks the exact bound bytes and syncs them BEFORE recording that
    /// authority/file mutations may begin. This frontier is never inferred from
    /// a missing journal during recovery.
    package func markHistoryExecuting(using permit: StorageCallPermit) throws {
        try requireHistoryPermit(permit)
        var record = try Self.read(directory: directory, recovery: true)
        guard record.historyPhase == .preparing, let binding = record.history else {
            throw StorageRootAdmissionError.invalidPair
        }
        try syncHistoryFile(binding.journalPath, digest: binding.initialOperationDigest)
        record.historyPhase = .executing
        try writeControlRecord(record)
    }

    package func requireExecutingHistory(using permit: StorageCallPermit) throws {
        guard try historyPhase(using: permit) == .executing else { throw StorageRootAdmissionError.pending }
        // An interrupted frontier publication has not completed its durability
        // confirmation. Only the matching frontier recovery may finish it.
        guard try Self.transition(in: directory) == nil else { throw StorageRootAdmissionError.pending }
    }

    /// Resume only the exact preparing->executing transition. Its initial
    /// journal must still match: no content call was admitted before this
    /// transition finished. Missing or changed bytes stay blocked.
    package func finishHistoryFrontier(using permit: StorageCallPermit) throws {
        try requireHistoryPermit(permit)
        guard let transition = try Self.transition(in: directory),
              transition.source?.historyPhase == .preparing,
              transition.target.historyPhase == .executing,
              let binding = transition.target.history else { throw StorageRootAdmissionError.invalidPair }
        try syncHistoryFile(binding.journalPath, digest: binding.initialOperationDigest)
        try writeControlRecord(transition.target)
    }

    package func abortHistoryBeforeActions(using permit: StorageCallPermit, request: StorageHistoryPreActionAbort,
        rootID: UUID, epoch: Int, canonicalPin: StorageAttachmentPin) throws -> StorageRootAdmission {
        try requireHistoryPermit(permit); try validatePair(rootID: rootID, epoch: epoch)
        var record = try Self.read(directory: directory, recovery: true)
        guard record.historyPhase == .preparing, record.history == request.binding,
              request.observedSourceDigest == request.binding.sourceObservationDigest,
              canonicalPin.admission === self, canonicalPin.lock != nil,
              stateLock.withLock({ pinCount == 1 }) else { throw StorageRootAdmissionError.invalidPair }
        // Never abort over a published initial journal. The content owner must
        // validate and advance/resume it instead, retaining prior evidence.
        if let prior = request.binding.priorJournalDigest {
            guard prior != request.binding.initialOperationDigest else { throw StorageRootAdmissionError.invalidPair }
            try syncHistoryFile(request.binding.journalPath, digest: prior)
        } else {
            try requireAbsentHistoryFile(request.binding.journalPath)
        }
        for path in [request.binding.initialStagingPath, request.binding.journalStagingPath, request.binding.backupStagingPath] {
            try requireAbsentHistoryFile(path)
        }
        if let drain = permit.drain {
            guard canonicalPin.lock === drain else { throw StorageRootAdmissionError.invalidPermit }
            try drain.lock(LOCK_SH)
            permit.drainIsExclusive = false
        }
        record.generation += 1; record.state = .ready; record.operationID = nil; record.operationKind = nil
        record.history = nil; record.historyPhase = nil; record.abortedHistoryOperationID = request.binding.operationID
        try writeControlRecord(record)
        let successor = StorageRootAdmission(successorOf: self, generation: record.generation,
            abortedOperationID: request.binding.operationID)
        stateLock.withLock { pinCount = 0 }; successor.pinCount = 1
        canonicalPin.admission = successor; permit.completedHistory = true
        return successor
    }

    private func requireAbsentHistoryFile(_ path: String) throws {
        var info = stat()
        guard lstat(rootURL.appending(path: path).path, &info) != 0, errno == ENOENT else {
            throw StorageRootAdmissionError.pending
        }
    }

    package func requireReadyProducer(using permit: StorageCallPermit) throws {
        try permit.check(admission: self)
        let record = try Self.read(directory: directory)
        guard permit.operationID == nil, record.state == .ready, record.generation == stamp.generation else {
            throw StorageRootAdmissionError.invalidPermit
        }
    }

    /// Exactly the validated protocol namespace, for catalog coordination
    /// treatment. A filename alone never grants this exemption. No user payload
    /// or raw descriptor is returned; bytes are bounded protocol metadata only.
    package func historyCoordinationFiles(using permit: StorageCallPermit) throws -> [String: Data] {
        try permit.check(admission: self)
        try root.validate(); try directory.validate(); try gate.validate(); try attachments.validate(); try ownerFile.validate()
        let record = try Self.read(directory: directory, recovery: permit.operationID != nil)
        guard record.rootID == stamp.rootID, record.epoch == stamp.epoch, record.generation == stamp.generation else {
            throw StorageRootAdmissionError.invalidPair
        }
        let names = try Self.namespaceEntries(directory)
        var files: [String: Data] = [:]
        for name in names {
            let bytes = try Self.readBytes(name, in: directory, maximum: name == "state.transition" ? 24_576 : 8192)
            if name.hasSuffix(".lock"), !bytes.isEmpty { throw StorageRootAdmissionError.invalidPair }
            files[Self.namespace + "/" + name] = bytes
        }
        return files
    }

    /// A temporary successor consumes one consistent calendar authority. Release the
    /// borrowed source permit before entering the independent successor's store.
    package func withFrozenCalendar<Sample, Result>(
        requireDetached: Bool = false,
        sample: () throws -> Sample, consume: (Sample) throws -> Result
    ) throws -> Result {
        try requireOuterOwner(stamp)
        let lock = try gate.reopen()
        try lock.lock(LOCK_EX)
        defer { lock.unlock() }
        try validate(closing: false)
        let record = try Self.read(directory: directory)
        guard record.state == .ready else { throw StorageRootAdmissionError.pending }
        // A completed Clear History keeps its manifest as retention evidence.
        try requireNoContentOperation(completed: record.history == nil ? record.completedHistory : nil)
        let value = try scopedPermit { _ in try sample() }
        if requireDetached {
            // The sample has closed its own reader. No peer SDK attachment may
            // still refer to this directory when the consumer retires its name.
            let drain = try attachments.reopen()
            try drain.lock(LOCK_EX)
            defer { drain.unlock() }
            return try consume(value)
        }
        return try consume(value)
    }

    private func requireOuterOwner(_ expected: StorageRootStamp) throws {
        guard owner != nil, !Self.hasCallerHeldLowerLock,
              Thread.current.threadDictionary[Self.permitKey] == nil else { throw StorageRootAdmissionError.invalidPermit }
        guard expected == stamp else { throw StorageRootAdmissionError.staleGeneration }
        StorageOffMainWrite.waitForWrites()
    }

    private func scopedPermit<T>(operationID: UUID? = nil, _ body: (StorageCallPermit) throws -> T) throws -> T {
        try stateLock.withLock {
            guard !closed else { throw StorageRootAdmissionError.closed }
            callCount += 1
        }
        let permit = StorageCallPermit(admission: self, operationID: operationID)
        defer { permit.invalidate(); stateLock.withLock { callCount -= 1 } }
        return try permit.withBorrowed { try body(permit) }
    }

    private func requireHistoryPermit(_ permit: StorageCallPermit) throws {
        try permit.check(admission: self)
        guard let operation = permit.operationID else { throw StorageRootAdmissionError.invalidPermit }
        let record = try Self.read(directory: directory, recovery: true)
        guard record.state == .pending, record.operationKind == "historyClear", record.operationID == operation,
              record.generation == stamp.generation else { throw StorageRootAdmissionError.invalidPair }
    }

    private func requireNoResetOperation() throws {
        var info = stat()
        guard lstat(rootURL.appending(path: "reset-in-progress-v1.json").path, &info) != 0, errno == ENOENT else {
            throw StorageRootAdmissionError.pending
        }
    }

    private func syncHistoryFile(_ name: String, digest: String) throws {
        let bytes = try Self.readBytes(name, in: root, maximum: 8 * 1024 * 1024)
        guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw StorageRootAdmissionError.invalidPair
        }
        let file = try PinnedFile(url: rootURL.appending(path: name))
        try file.validate()
        guard fsync(file.fd) == 0, fsync(root.fd) == 0 else { throw StorageRootAdmissionError.unavailable }
    }

    /// `completed` is the ready root's completed history. Its exact manifest
    /// is the evidence of that finished operation, not a pending one; any
    /// other manifest, including a new operation's, is pending.
    private func requireNoContentOperation(completed: StorageHistoryCompletion? = nil) throws {
        for name in ["reset-in-progress-v1.json", "history-recovery-manifest-v1.json"] {
            var info = stat()
            guard lstat(rootURL.appending(path: name).path, &info) != 0, errno == ENOENT else {
                if let completed, completed.binding.journalPath == name,
                   let bytes = try? Self.readBytes(name, in: root, maximum: 8 * 1024 * 1024),
                   SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == completed.completedJournalDigest {
                    continue
                }
                throw StorageRootAdmissionError.pending
            }
        }
    }

    /// Reject a naked URL before it creates directories or touches payloads.
    /// This check does not confer ownership or authenticate an old root.
    package static func requireUnmanaged(_ root: URL) throws {
        var info = stat()
        let path = root.appending(path: namespace).path
        if lstat(path, &info) == 0 { throw StorageRootAdmissionError.invalidPermit }
        guard errno == ENOENT else { throw StorageRootAdmissionError.unavailable }
    }

    /// The permit parameter is explicit for nested file callbacks. A repository
    /// carries it synchronously onto its own context; no permit escapes a call.
    package static func withCall<T>(at root: URL, admission: StorageRootAdmission?,
                                   borrowing: StorageCallPermit? = nil,
                                   closing: Bool = false,
                                   _ body: (StorageCallPermit?) throws -> T) throws -> T {
        guard let admission else {
            guard Thread.current.threadDictionary[permitKey] == nil else { throw StorageRootAdmissionError.invalidPermit }
            try requireUnmanaged(root)
            return try body(nil)
        }
        guard root.path == admission.rootURL.path else { throw StorageRootAdmissionError.invalidPermit }
        if let borrowing {
            try borrowing.check(admission: admission)
            return try body(borrowing)
        }
        guard Thread.current.threadDictionary[lowerKey] == nil,
              Thread.current.threadDictionary[permitKey] == nil else {
            throw StorageRootAdmissionError.lockOrder
        }
        StorageOffMainWrite.waitForWrites()
        // A distinct descriptor per call is essential: flock locks open-file
        // descriptions, so sharing a descriptor would not serialize threads.
        let gate = try admission.gate.reopen()
        if closing { try admission.diagnosticLock(gate, LOCK_SH, site: "shutdown-gate-sh") }
        else { try gate.lock(LOCK_SH) }
        defer { gate.unlock() }
        try admission.validate(closing: closing)
        try admission.stateLock.withLock {
            guard !admission.closed else { throw StorageRootAdmissionError.closed }
            admission.callCount += 1
        }
        let permit = StorageCallPermit(admission: admission)
        defer { permit.invalidate(); admission.stateLock.withLock { admission.callCount -= 1 } }
        return try permit.withBorrowed { try body(permit) }
    }

    /// Explicitly retrieve a borrow for a synchronous nested implementation.
    /// It never admits an outer bare-URL call or changes a request's stamp.
    package func borrowedPermit() throws -> StorageCallPermit? {
        guard let permit = Thread.current.threadDictionary[Self.permitKey] as? StorageCallPermit else { return nil }
        try permit.check(admission: self)
        return permit
    }

    /// Register lower locks, including legacy-root calls, to reject reverse
    /// admission before any context hop. The actual flock remains its owner.
    package static func withLowerLock<T>(at root: URL, _ body: () throws -> T) throws -> T {
        let dictionary = Thread.current.threadDictionary
        let key = root.path
        if let prior = dictionary[lowerKey] as? String, prior != key { throw StorageRootAdmissionError.lockOrder }
        let old = dictionary[lowerKey]
        dictionary[lowerKey] = key
        defer { dictionary[lowerKey] = old }
        return try body()
    }

    package static func requireCall(at root: URL) throws {
        if let permit = Thread.current.threadDictionary[permitKey] as? StorageCallPermit {
            guard permit.admission.rootURL.path == root.path else { throw StorageRootAdmissionError.invalidPermit }
            try permit.check(admission: permit.admission)
        } else { try requireUnmanaged(root) }
    }

    package static var hasCallerHeldLowerLock: Bool { Thread.current.threadDictionary[lowerKey] != nil }

    package func validatePair(rootID: UUID, epoch: Int) throws {
        guard rootID == stamp.rootID, epoch == stamp.epoch else { throw StorageRootAdmissionError.invalidPair }
    }

    /// Called only after the platform authority validates the new V3 pair.
    /// This completes first creation, not retention content work.
    package func finishCreation(rootID: UUID, epoch: Int) throws {
        try validatePair(rootID: rootID, epoch: epoch)
        guard creator else { throw StorageRootAdmissionError.invalidPermit }
        let lock = try gate.reopen()
        try lock.lock(LOCK_EX)
        defer { lock.unlock() }
        try validate(closing: false)
        var record = try Self.read(directory: directory)
        guard record.state == .creating || record.state == .ready, pinCount > 0 else { throw StorageRootAdmissionError.invalidPair }
        record.state = .ready
        try writeControlRecord(record)
    }

    package func requireInitialCreation(using permit: StorageCallPermit) throws {
        try permit.check(admission: self)
        guard creator, try Self.read(directory: directory).state == .creating else { throw StorageRootAdmissionError.invalidPair }
    }

    /// Called by fresh bootstrap before the first data producer. This cannot
    /// bless an existing ready namespace or register an observed retired file.
    package func registerHistoryCatalog(_ identity: StorageHistoryCatalogIdentity,
                                       using permit: StorageCallPermit) throws {
        try requireInitialCreation(using: permit)
        try identity.validate()
        var record = try Self.read(directory: directory)
        guard record.historyCatalog == nil else { throw StorageRootAdmissionError.invalidPair }
        record.historyCatalog = identity
        try writeControlRecord(record)
    }

    /// Birth identity outlives a repository generation. Execution still needs
    /// that generation's real permit; this read never acquires a new one.
    package func historyCatalogIdentity() throws -> StorageHistoryCatalogIdentity? {
        try root.validate(); try directory.validate()
        let record = try Self.read(directory: directory, recovery: true)
        guard record.rootID == stamp.rootID, record.epoch == stamp.epoch,
              record.rootPath == rootURL.path,
              record.rootDevice == UInt64(bitPattern: Int64(root.device)), record.rootInode == root.inode,
              record.namespaceDevice == UInt64(bitPattern: Int64(directory.device)),
              record.namespaceInode == directory.inode else { throw StorageRootAdmissionError.invalidPair }
        return record.historyCatalog
    }

    package func currentHistoryOperationID() throws -> UUID? {
        _ = try historyCatalogIdentity()
        let record = try Self.read(directory: directory, recovery: true)
        guard record.state == .ready || record.operationKind == "historyClear" else {
            throw StorageRootAdmissionError.pending
        }
        return record.history?.operationID
    }

    package func attach(using permit: StorageCallPermit) throws -> StorageAttachmentPin {
        try permit.check(admission: self)
        let lock: PinnedFile
        if let drain = permit.drain { lock = drain }
        else { lock = try attachments.reopen(); try lock.lock(LOCK_SH) }
        try stateLock.withLock {
            guard !closed else { throw StorageRootAdmissionError.closed }
            pinCount += 1
        }
        return StorageAttachmentPin(admission: self, lock: lock)
    }

    /// Whether an application participant holds the root's owner lock now.
    /// A peer probes once, without waiting, with a shared lock on a
    /// descriptor of its own, released before this returns: it never takes
    /// ownership and never waits for it. A probe that cannot be made
    /// reports no owner.
    package func ownerIsPresent() -> Bool {
        if stateLock.withLock({ owner != nil }) { return true }
        guard let probe = try? ownerFile.reopen() else { return false }
        guard flock(probe.fd, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        probe.unlock()
        return false
    }

    package func close() throws {
        try stateLock.withLock {
            guard !closed else { return }
            guard pinCount == 0, callCount == 0 else { throw StorageRootAdmissionError.busy }
            closed = true
            owner?.unlock()
            owner = nil
        }
    }

    private func validate(closing: Bool) throws {
        try stateLock.withLock {
            guard !closed else { throw StorageRootAdmissionError.closed }
        }
        try root.validate(); try directory.validate(); try gate.validate(); try attachments.validate(); try ownerFile.validate()
        let record = try Self.read(directory: directory, recovery: closing || creator)
        guard record.rootID == stamp.rootID, record.epoch == stamp.epoch, record.rootPath == rootURL.path,
              record.rootDevice == UInt64(bitPattern: Int64(root.device)), record.rootInode == root.inode,
              record.namespaceDevice == UInt64(bitPattern: Int64(directory.device)), record.namespaceInode == directory.inode else { throw StorageRootAdmissionError.invalidPair }
        if closing { return }
        guard record.generation == stamp.generation else { throw StorageRootAdmissionError.staleGeneration }
        guard record.state == .ready || (creator && record.state == .creating) else { throw StorageRootAdmissionError.pending }
    }

    /// Exactly one control-record transition. This is not a payload/copy
    /// journal, and it never infers a new operation from remaining files.
    private struct RecordTransition: Codable, Equatable {
        let format: Int
        let source: Record?
        let target: Record
    }

    private static func namespaceEntries(_ directory: PinnedFile, allowsMissingState: Bool = false) throws -> Set<String> {
        try directory.validate()
        let required: Set<String> = ["owner.lock", "calls.lock", "attachments.lock"]
        let allowed = required.union(["state.json", "state.transition", "state.staged"])
        let listing = openat(directory.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard listing >= 0 else { throw StorageRootAdmissionError.unavailable }
        guard let stream = fdopendir(listing) else { Darwin.close(listing); throw StorageRootAdmissionError.unavailable }
        defer { closedir(stream) }
        var names: Set<String> = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard allowed.contains(name), names.insert(name).inserted else { throw StorageRootAdmissionError.invalidPair }
        }
        guard required.isSubset(of: names), allowsMissingState || names.contains("state.json"),
              !names.contains("state.staged") || names.contains("state.transition") else {
            throw StorageRootAdmissionError.invalidPair
        }
        return names
    }

    private static func readBytes(_ name: String, in directory: PinnedFile, maximum: Int) throws -> Data {
        let file = try PinnedFile(url: directory.url.appending(path: name))
        guard file.device == directory.device else { throw StorageRootAdmissionError.invalidPair }
        var info = stat()
        guard fstat(file.fd, &info) == 0, info.st_size >= 0, info.st_size <= maximum else {
            throw StorageRootAdmissionError.invalidPair
        }
        var data = Data(count: Int(info.st_size))
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeMutableBytes { pread(file.fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, off_t(offset)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw StorageRootAdmissionError.unavailable }
            offset += count
        }
        try file.validate()
        return data
    }

    private static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func decode<T: Codable>(_ type: T.Type, _ bytes: Data) throws -> T {
        let value = try JSONDecoder().decode(type, from: bytes)
        guard try encoded(value) == bytes else { throw StorageRootAdmissionError.invalidPair }
        return value
    }

    private static func validateRecord(_ record: Record) throws {
        try record.historyCatalog?.validate()
        guard record.format == 1, record.epoch == protocolEpoch, record.generation > 0,
              (record.state == .pending) == (record.operationID != nil) else {
            throw StorageRootAdmissionError.invalidPair
        }
        if record.state == .pending {
            guard record.operationKind == "protocolValidation" || record.operationKind == "historyClear" else {
                throw StorageRootAdmissionError.invalidPair
            }
            if record.operationKind == "historyClear" {
                guard let history = record.history, history.rootID == record.rootID, history.epoch == record.epoch,
                      history.sourceGeneration == record.generation, history.operationID == record.operationID,
                      record.historyPhase != nil else {
                    throw StorageRootAdmissionError.invalidPair
                }
                try history.validate()
                if history.journalVersion == 4 {
                    guard record.historyCatalog?.catalogID == history.catalogID else {
                        throw StorageRootAdmissionError.invalidPair
                    }
                } else if record.historyCatalog != nil { throw StorageRootAdmissionError.invalidPair }
            } else if record.history != nil || record.historyPhase != nil { throw StorageRootAdmissionError.invalidPair }
        } else if record.operationKind != nil || record.history != nil || record.historyPhase != nil { throw StorageRootAdmissionError.invalidPair }
        if let completion = record.completedHistory {
            try completion.validate()
            guard completion.binding.rootID == record.rootID, completion.binding.epoch == record.epoch,
                  completion.binding.sourceGeneration < record.generation else { throw StorageRootAdmissionError.invalidPair }
            if completion.binding.journalVersion == 4 {
                guard record.historyCatalog?.catalogID == completion.binding.catalogID else {
                    throw StorageRootAdmissionError.invalidPair
                }
            } else if record.historyCatalog != nil { throw StorageRootAdmissionError.invalidPair }
        }
    }

    private static func transition(in directory: PinnedFile) throws -> RecordTransition? {
        let names = try namespaceEntries(directory, allowsMissingState: true)
        guard names.contains("state.transition") else { return nil }
        let value = try decode(RecordTransition.self, readBytes("state.transition", in: directory, maximum: 24_576))
        guard value.format == 1 else { throw StorageRootAdmissionError.invalidPair }
        try validateRecord(value.target)
        if let source = value.source {
            try validateRecord(source)
            var sourceIdentity = source, targetIdentity = value.target
            sourceIdentity.generation = 1; targetIdentity.generation = 1
            sourceIdentity.state = .ready; targetIdentity.state = .ready
            sourceIdentity.operationID = nil; targetIdentity.operationID = nil
            sourceIdentity.operationKind = nil; targetIdentity.operationKind = nil
            sourceIdentity.history = nil; targetIdentity.history = nil
            sourceIdentity.historyPhase = nil; targetIdentity.historyPhase = nil
            sourceIdentity.abortedHistoryOperationID = nil; targetIdentity.abortedHistoryOperationID = nil
            sourceIdentity.completedHistory = nil; targetIdentity.completedHistory = nil
            let catalogCreation = source.state == .creating && value.target.state == .creating
                && source.generation == value.target.generation
                && source.historyCatalog == nil && value.target.historyCatalog != nil
            if catalogCreation {
                sourceIdentity.historyCatalog = nil; targetIdentity.historyCatalog = nil
            }
            guard sourceIdentity == targetIdentity else { throw StorageRootAdmissionError.invalidPair }
            let frontier = source.state == .pending && value.target.state == .pending
                && source.operationKind == "historyClear" && value.target.operationKind == "historyClear"
                && source.operationID == value.target.operationID && source.history == value.target.history
                && source.generation == value.target.generation
                && source.historyPhase == .preparing && value.target.historyPhase == .executing
            let valid = catalogCreation || frontier || (source.state == .creating && value.target.state == .ready && source.generation == value.target.generation)
                || (source.state == .ready && value.target.state == .pending && source.generation == value.target.generation)
                || (source.state == .pending && value.target.state == .ready && source.generation < UInt64.max && value.target.generation == source.generation + 1)
            guard valid else { throw StorageRootAdmissionError.invalidPair }
            if source.state == .pending, source.operationKind == "historyClear", !frontier {
                if source.historyPhase == .executing {
                    guard value.target.completedHistory?.binding == source.history,
                          source.abortedHistoryOperationID == value.target.abortedHistoryOperationID else {
                        throw StorageRootAdmissionError.invalidPair
                    }
                } else {
                    guard value.target.abortedHistoryOperationID == source.operationID,
                          source.completedHistory == value.target.completedHistory else { throw StorageRootAdmissionError.invalidPair }
                }
            } else {
                guard source.completedHistory == value.target.completedHistory,
                      source.abortedHistoryOperationID == value.target.abortedHistoryOperationID else { throw StorageRootAdmissionError.invalidPair }
            }
        } else {
            guard value.target.state == .creating, value.target.generation == 1 else { throw StorageRootAdmissionError.invalidPair }
        }
        return value
    }

    private static func read(directory: PinnedFile, recovery: Bool = false) throws -> Record {
        let names = try namespaceEntries(directory)
        let current = try decode(Record.self, readBytes("state.json", in: directory, maximum: 8192))
        try validateRecord(current)
        guard let transition = try transition(in: directory) else { return current }
        guard recovery, current == transition.source || current == transition.target else {
            throw StorageRootAdmissionError.pending
        }
        if names.contains("state.staged") {
            let staged = try readBytes("state.staged", in: directory, maximum: 8192)
            guard try encoded(transition.target).starts(with: staged) else { throw StorageRootAdmissionError.invalidPair }
        }
        // A ready result remains logically pending until the platform repeats
        // the same operation's concrete completion check and finishes its sync.
        return transition.target.state == .pending ? transition.target : transition.source ?? transition.target
    }

    private static func writeFile(_ bytes: Data, name: String, directory: PinnedFile, exclusive: Bool) throws {
        let fd = openat(directory.fd, name, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | (exclusive ? O_EXCL : 0), S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw StorageRootAdmissionError.unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_dev == directory.device else { throw StorageRootAdmissionError.invalidPair }
        guard ftruncate(fd, 0) == 0 else { throw StorageRootAdmissionError.unavailable }
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw StorageRootAdmissionError.unavailable }
            offset += count
        }
        guard fsync(fd) == 0 else { throw StorageRootAdmissionError.unavailable }
    }

    private static func write(_ record: Record, directory: PinnedFile, interruptAt: Int = 0) throws {
        try directory.validate()
        let names = try namespaceEntries(directory, allowsMissingState: true)
        let current = try names.contains("state.json")
            ? decode(Record.self, readBytes("state.json", in: directory, maximum: 8192)) : nil
        if let existing = try transition(in: directory) {
            guard existing.target == record, current == existing.source || current == existing.target else {
                throw StorageRootAdmissionError.invalidPair
            }
        } else {
            if current == record { return }
            let binding = RecordTransition(format: 1, source: current, target: record)
            // This exact finite binding is established before staging or
            // replacing state. A partial binding is preserved and fails closed.
            try writeFile(encoded(binding), name: "state.transition", directory: directory, exclusive: true)
            guard fsync(directory.fd) == 0 else { throw StorageRootAdmissionError.unavailable }
            _ = try transition(in: directory)
        }
        #if DEBUG
        if interruptAt == 1 { throw StorageRootAdmissionError.unavailable }
        #endif
        let target = try encoded(record)
        if names.contains("state.staged") {
            guard target.starts(with: try readBytes("state.staged", in: directory, maximum: 8192)) else {
                throw StorageRootAdmissionError.invalidPair
            }
        }
        try writeFile(target, name: "state.staged", directory: directory, exclusive: !names.contains("state.staged"))
        #if DEBUG
        if interruptAt == 2 { throw StorageRootAdmissionError.unavailable }
        #endif
        try directory.validate()
        guard renameat(directory.fd, "state.staged", directory.fd, "state.json") == 0 else {
            throw StorageRootAdmissionError.unavailable
        }
        #if DEBUG
        if interruptAt == 3 { throw StorageRootAdmissionError.unavailable }
        #endif
        // A visible ready record is not confirmation. Keep the pre-established
        // binding until the result and its name have actually synchronized.
        guard fsync(directory.fd) == 0 else { throw StorageRootAdmissionError.unavailable }
        #if DEBUG
        if interruptAt == 4 { throw StorageRootAdmissionError.unavailable }
        #endif
        try directory.validate()
        guard unlinkat(directory.fd, "state.transition", 0) == 0 else { throw StorageRootAdmissionError.unavailable }
        // If this final cleanup sync is uncertain, the result was already
        // durable. A surviving transition replays the SAME generation/result;
        // it never authorizes a new content operation or another increment.
        guard fsync(directory.fd) == 0 else { throw StorageRootAdmissionError.unavailable }
    }

    package final class StorageCallPermit: @unchecked Sendable {
        fileprivate let admission: StorageRootAdmission
        private let guardLock = NSRecursiveLock()
        private var active = true
        fileprivate var execution: ObjectIdentifier?
        fileprivate let operationID: UUID?
        fileprivate var drain: PinnedFile?
        fileprivate var drainIsExclusive = false
        fileprivate var completedHistory = false
        fileprivate init(admission: StorageRootAdmission, operationID: UUID? = nil, drain: PinnedFile? = nil) {
            self.admission = admission; self.operationID = operationID; self.drain = drain
            drainIsExclusive = drain != nil
        }
        fileprivate func invalidate() {
            guardLock.withLock {
                active = false; drainIsExclusive = false
                // An escaped invalid token must not keep an unowned EX lease.
                // Any still-attached SDK pin separately retains its own lock.
                drain = nil
            }
        }
        fileprivate func check(admission: StorageRootAdmission) throws {
            guard guardLock.withLock({ active }), self.admission === admission else { throw StorageRootAdmissionError.invalidPermit }
        }
        /// The caller synchronously transfers the scoped permit to its own
        /// context. A nested different-context entry is rejected before hopping.
        package func requireExecution(_ owner: AnyObject, allowingUnbound: Bool = true) throws {
            try guardLock.withLock {
                guard active, (allowingUnbound && execution == nil) || execution == ObjectIdentifier(owner) else { throw StorageRootAdmissionError.invalidPermit }
            }
        }
        package func withBorrowed<T>(execution owner: AnyObject? = nil, _ body: () throws -> T) throws -> T {
            try guardLock.withLock {
                guard active else { throw StorageRootAdmissionError.invalidPermit }
                if let owner {
                    guard execution == nil || execution == ObjectIdentifier(owner) else { throw StorageRootAdmissionError.invalidPermit }
                }
            }
            let priorExecution = execution
            if let owner { execution = ObjectIdentifier(owner) }
            let dictionary = Thread.current.threadDictionary
            let prior = dictionary[StorageRootAdmission.permitKey]
            if let other = prior as? StorageCallPermit, other !== self { throw StorageRootAdmissionError.invalidPermit }
            dictionary[StorageRootAdmission.permitKey] = self
            defer { dictionary[StorageRootAdmission.permitKey] = prior; execution = priorExecution }
            return try body()
        }
    }

    package final class StorageAttachmentPin {
        fileprivate var admission: StorageRootAdmission
        private let mutex = NSLock()
        fileprivate var lock: PinnedFile?
        fileprivate init(admission: StorageRootAdmission, lock: PinnedFile) { self.admission = admission; self.lock = lock }
        /// Release only after SDK detach, including failures during opening.
        package func detached() {
            mutex.withLock {
                guard lock != nil else { return }
                lock = nil
                admission.stateLock.withLock { admission.pinCount -= 1 }
            }
        }
        // No automatic pin release on forgotten detach: retaining the lock is
        // safer than advertising an SDK attachment as drained.
        deinit {
            if let lock { Self.preserveUndetached(lock) }
        }
        private static func preserveUndetached(_ lock: PinnedFile) { _ = Unmanaged.passRetained(lock) }
    }

    fileprivate final class PinnedFile {
        let url: URL
        let fd: Int32
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        private let isDirectory: Bool
        init(url: URL, directory: Bool = false, create: Bool = false) throws {
            self.url = url
            isDirectory = directory
            fd = Darwin.open(url.path, (directory ? O_RDONLY | O_DIRECTORY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT | O_EXCL : 0), S_IRUSR | S_IWUSR)
            // macOS directories require read-only descriptors.
            if fd < 0 { throw StorageRootAdmissionError.unavailable }
            var info = stat()
            guard fstat(fd, &info) == 0,
                  (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
                  directory || info.st_nlink == 1 else { Darwin.close(fd); throw StorageRootAdmissionError.unavailable }
            device = info.st_dev; inode = info.st_ino
        }
        func validate() throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  (info.st_mode & S_IFMT) == (isDirectory ? S_IFDIR : S_IFREG),
                  isDirectory || info.st_nlink == 1 else { throw StorageRootAdmissionError.invalidPair }
        }
        func reopen() throws -> PinnedFile {
            try validate()
            let file = try PinnedFile(url: url)
            guard file.device == device, file.inode == inode else { throw StorageRootAdmissionError.invalidPair }
            return file
        }
        func lock(_ operation: Int32, onRefusal: ((Int32) -> Void)? = nil) throws {
            guard flock(fd, operation | LOCK_NB) == 0 else {
                let code = errno
                onRefusal?(code)
                throw code == EWOULDBLOCK ? StorageRootAdmissionError.busy : .unavailable
            }
        }
        func unlock() { flock(fd, LOCK_UN) }
        deinit { Darwin.close(fd) }
    }
}

package typealias StorageCallPermit = StorageRootAdmission.StorageCallPermit
package typealias StorageAttachmentPin = StorageRootAdmission.StorageAttachmentPin

/// Durable writes this process runs on a thread of their own (an Ask First
/// click's record), so the main thread stays free. While one runs it holds
/// the root's locks, so a call that took them first would make the write fail
/// busy, and one that came second would fail busy itself: a manual Focus or
/// Rest, a Settings save, a Schedule or History read. Every other thread's
/// outermost root call therefore waits here for running writes, before it
/// holds any lock, and then runs as it did when the record was written on the
/// main thread. Calls nested inside a root call never reach this point.
package enum StorageOffMainWrite {
    private static let condition = NSCondition()
    nonisolated(unsafe) private static var active = 0
    private static let writerKey = "com.gentleloop.off-main-write"

    /// Counted before the write's thread starts, so no call can slip in
    /// between the decision to write and the write's first lock.
    package static func begin() { condition.withLock { active += 1 } }

    /// The write itself, on its own thread; it ends the count begun for it.
    package static func perform<T>(_ body: () throws -> T) rethrows -> T {
        let dictionary = Thread.current.threadDictionary
        dictionary[writerKey] = true
        defer {
            dictionary[writerKey] = nil
            condition.withLock { active -= 1; condition.broadcast() }
        }
        return try body()
    }

    package static var isActive: Bool { condition.withLock { active > 0 } }

    static func waitForWrites() {
        guard Thread.current.threadDictionary[writerKey] == nil else { return }
        condition.withLock { while active > 0 { condition.wait() } }
    }
}
