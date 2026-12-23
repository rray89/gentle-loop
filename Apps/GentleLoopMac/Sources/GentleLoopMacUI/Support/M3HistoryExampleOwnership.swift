import Darwin
import Foundation
import GentleLoopCore

/// Deletion authority for one freshly created, synthetic Debug example. No
/// initializer accepts a path and Release has no factory. This is intentionally
/// narrower than future production retention activation.
final class M3HistoryExampleOwnership: M3HistoryOwnership, @unchecked Sendable {
    let root: URL
    private let token: String
    let managedRootID: UUID?
    let managedEpoch: Int?
    var manifestVersion: Int { managedRootID == nil ? 2 : 3 }
    private let managedDevice: dev_t?
    private let managedInode: ino_t?
    private init(root: URL, token: String, stamp: StorageRootStamp? = nil, identity: stat? = nil,
                 rootID: UUID? = nil, epoch: Int? = nil) {
        self.root = root; self.token = token
        managedRootID = stamp?.rootID ?? rootID; managedEpoch = stamp?.epoch ?? epoch
        managedDevice = identity?.st_dev; managedInode = identity?.st_ino
    }

    #if DEBUG
    static func create() throws -> M3HistoryExampleOwnership {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "GentleLoopHistoryExample-\(UUID().uuidString)")
        guard Darwin.mkdir(root.path, S_IRWXU) == 0 else { throw M3HistoryRetentionError.unsafeEvidence }
        let token = UUID().uuidString
        try Data(token.utf8).write(to: root.appending(path: ".history-example-owner"), options: .atomic)
        return M3HistoryExampleOwnership(root: root, token: token)
    }
    /// The protocol is born first. This factory cannot adopt an existing path,
    /// and it retains the same freshly minted synthetic capability boundary.
    static func createManaged() throws -> (ownership: M3HistoryExampleOwnership, admission: StorageRootAdmission) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "GentleLoopHistoryExample-\(UUID().uuidString)")
        guard let admission = try StorageRootAdmission.join(at: root, role: .application), admission.isCreating else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        do {
            return try StorageRootAdmission.withCall(at: root, admission: admission) { permit in
                guard let permit else { throw StorageRootAdmissionError.invalidPermit }
                try admission.requireInitialCreation(using: permit)
                var identity = stat()
                guard lstat(root.path, &identity) == 0, identity.st_mode & S_IFMT == S_IFDIR else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                let token = UUID().uuidString
                try Data(token.utf8).write(to: root.appending(path: ".history-example-owner"), options: .atomic)
                let ownership = M3HistoryExampleOwnership(root: root, token: token, stamp: admission.stamp, identity: identity)
                try ownership.validate()
                return (ownership, admission)
            }
        } catch {
            try? admission.close()
            // Failed creation is evidence. Never remove/recreate to turn an
            // existing path into another supposedly fresh protocol root.
            throw error
        }
    }
    /// Serialized Debug capability for one already-minted pending example and
    /// one operation. It carries the private owner token; treat it as a test
    /// capability, not a general path adoption or production recovery format.
    private struct ChildReceipt: Codable {
        let root: URL
        let token: String
        let rootID: UUID
        let epoch: Int
        let generation: UInt64
        let device: Int32
        let inode: UInt64
        let operationID: UUID
    }

    func childReceipt(admission: StorageRootAdmission, permit: StorageCallPermit) throws -> Data {
        try validate()
        let binding = try admission.historyBinding(using: permit)
        guard root.path == admission.rootURL.path, managedRootID == binding.rootID,
              managedEpoch == binding.epoch, let device = managedDevice, let inode = managedInode else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        let value = ChildReceipt(root: root, token: token, rootID: binding.rootID, epoch: binding.epoch,
            generation: binding.sourceGeneration, device: device, inode: inode, operationID: binding.operationID)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func resumeChild(receipt: Data, operationID: UUID) throws ->
        (ownership: M3HistoryExampleOwnership, admission: StorageRootAdmission) {
        guard receipt.count <= 2048 else { throw M3HistoryRetentionError.unsafeEvidence }
        let value = try JSONDecoder().decode(ChildReceipt.self, from: receipt)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard try encoder.encode(value) == receipt, value.operationID == operationID,
              value.epoch == StorageRootAdmission.protocolEpoch, value.generation > 0, value.generation < UInt64.max,
              value.root.deletingLastPathComponent() == FileManager.default.temporaryDirectory.resolvingSymlinksInPath(),
              value.root.lastPathComponent.hasPrefix("GentleLoopHistoryExample-") else { throw M3HistoryRetentionError.unsafeEvidence }
        var identity = stat()
        guard lstat(value.root.path, &identity) == 0, identity.st_mode & S_IFMT == S_IFDIR,
              identity.st_dev == value.device, identity.st_ino == value.inode else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        // Validate the original token/physical root before joining; a copied
        // receipt/root or a filename alone cannot manufacture a new owner.
        let ownership = M3HistoryExampleOwnership(root: value.root, token: value.token, identity: identity,
            rootID: value.rootID, epoch: value.epoch)
        try ownership.validate()
        guard let admission = try StorageRootAdmission.join(at: value.root, role: .application) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        do {
            guard admission.stamp.rootID == value.rootID, admission.stamp.epoch == value.epoch else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            let pending = admission.stamp.generation == value.generation
                && admission.pendingHistory?.operationID == operationID
            let terminalGeneration = admission.stamp.generation == value.generation + 1 && admission.pendingOperationID == nil
            let completed = terminalGeneration && admission.completedHistory?.binding.operationID == operationID
                && admission.completedHistory?.binding.sourceGeneration == value.generation
            let aborted = terminalGeneration && admission.abortedHistoryOperationID == operationID
            guard pending || completed || aborted else { throw M3HistoryRetentionError.unsafeEvidence }
            // A terminal successor is inspection/admission only: no pending
            // operation can be replayed or incremented through this receipt.
            return (ownership, admission)
        } catch { try admission.close(); throw error }
    }
    #endif

    func validate() throws {
        guard root.deletingLastPathComponent() == FileManager.default.temporaryDirectory.resolvingSymlinksInPath(),
              root.lastPathComponent.hasPrefix("GentleLoopHistoryExample-"),
              root.resolvingSymlinksInPath().path == root.path else { throw M3HistoryRetentionError.unsafeEvidence }
        if let device = managedDevice, let inode = managedInode {
            var identity = stat()
            guard lstat(root.path, &identity) == 0, identity.st_mode & S_IFMT == S_IFDIR,
                  identity.st_dev == device, identity.st_ino == inode else { throw M3HistoryRetentionError.unsafeEvidence }
        }
        let marker = root.appending(path: ".history-example-owner")
        let values = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .linkCountKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.linkCount == 1,
              try Data(contentsOf: marker) == Data(token.utf8) else { throw M3HistoryRetentionError.unsafeEvidence }
    }
}
