import Foundation
import GentleLoopCore

/// Minted only from a real protocol participant and its durable creation record.
/// No Debug marker, secret token, arbitrary URL or observed-file adoption exists.
final class M3ProductionHistoryOwnership: M3HistoryOwnership, @unchecked Sendable {
    let root: URL
    let managedRootID: UUID?
    let managedEpoch: Int?
    let manifestVersion = 4
    private let birthAdmission: StorageRootAdmission
    private let catalogIdentity: StorageHistoryCatalogIdentity

    init(admission: StorageRootAdmission) throws {
        guard let identity = try admission.historyCatalogIdentity() else {
            throw M3HistoryRetentionError.ownershipUnavailable
        }
        root = admission.rootURL
        managedRootID = admission.stamp.rootID
        managedEpoch = admission.stamp.epoch
        birthAdmission = admission
        catalogIdentity = identity
        try validate()
    }

    func validate() throws {
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        guard names.isDisjoint(with: [".history-example-owner", M3HistoryRetention.contextFilename,
                                     "session-v1.corrupt-example.json"]) else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        guard try birthAdmission.historyCatalogIdentity() == catalogIdentity,
              let registry = try M3RetentionCopyRegistry.load(at: root),
              registry.version == catalogIdentity.registryVersion,
              registry.activeLayoutVersion == catalogIdentity.activeLayoutVersion,
              registry.catalogID == catalogIdentity.catalogID,
              registry.rootID == managedRootID, registry.epoch == managedEpoch,
              try registry.initialRegistryDigest() == catalogIdentity.initialRegistryDigest else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
    }
}
