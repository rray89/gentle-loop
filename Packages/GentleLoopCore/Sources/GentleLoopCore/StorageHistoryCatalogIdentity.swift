import Foundation

/// Birth record for the finite producer layout of a newly created root.
/// Later producer receipts are registered in that catalog, not adopted by URL.
package struct StorageHistoryCatalogIdentity: Codable, Equatable, Sendable {
    package let catalogID: UUID
    package let initialRegistryDigest: String
    package let registryVersion: Int
    package let activeLayoutVersion: Int

    package init(catalogID: UUID, initialRegistryDigest: String) {
        self.catalogID = catalogID
        self.initialRegistryDigest = initialRegistryDigest
        registryVersion = 2
        activeLayoutVersion = 1
    }

    package func validate() throws {
        guard registryVersion == 2, activeLayoutVersion == 1,
              StorageHistoryBinding.isDigest(initialRegistryDigest) else {
            throw StorageRootAdmissionError.invalidPair
        }
    }
}
