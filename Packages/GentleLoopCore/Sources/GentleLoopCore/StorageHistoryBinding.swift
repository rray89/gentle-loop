import Foundation

/// Metadata for one frozen History operation. Neither this value nor a root
/// stamp proves copy ownership; the producer catalog and content verifier do.
package struct StorageHistoryBinding: Codable, Equatable, Sendable {
    package let rootID: UUID
    package let epoch: Int
    package let sourceGeneration: UInt64
    package let operationID: UUID
    package let journalVersion: Int
    package let journalPath: String
    package let initialStagingPath: String
    package let journalStagingPath: String
    package let backupPath: String
    package let backupStagingPath: String
    package let catalogID: UUID
    package let initialOperationDigest: String
    package let catalogDigest: String
    package let registryDigest: String
    package let sourceObservationDigest: String
    package let authoritySourceDigest: String
    package let priorJournalDigest: String?

    package init(stamp: StorageRootStamp, operationID: UUID, catalogID: UUID,
                 initialOperationDigest: String, catalogDigest: String, registryDigest: String,
                 sourceObservationDigest: String, authoritySourceDigest: String, priorJournalDigest: String?,
                 journalVersion: Int = 3) {
        rootID = stamp.rootID; epoch = stamp.epoch; sourceGeneration = stamp.generation
        self.operationID = operationID; self.journalVersion = journalVersion
        journalPath = "history-recovery-manifest-v1.json"
        initialStagingPath = ".history-\(operationID.uuidString)-initial.stage"
        journalStagingPath = ".history-\(operationID.uuidString)-journal.stage"
        backupPath = "history-sanitized-backup-v1.json"
        backupStagingPath = ".history-\(operationID.uuidString)-backup.stage"
        self.catalogID = catalogID; self.initialOperationDigest = initialOperationDigest
        self.catalogDigest = catalogDigest; self.registryDigest = registryDigest
        self.sourceObservationDigest = sourceObservationDigest; self.authoritySourceDigest = authoritySourceDigest
        self.priorJournalDigest = priorJournalDigest
    }

    package func validate() throws {
        guard epoch == StorageRootAdmission.protocolEpoch, sourceGeneration > 0,
              sourceGeneration < UInt64.max, [3, 4].contains(journalVersion),
              journalPath == "history-recovery-manifest-v1.json",
              initialStagingPath == ".history-\(operationID.uuidString)-initial.stage",
              journalStagingPath == ".history-\(operationID.uuidString)-journal.stage",
              backupPath == "history-sanitized-backup-v1.json",
              backupStagingPath == ".history-\(operationID.uuidString)-backup.stage",
              [initialOperationDigest, catalogDigest, registryDigest, sourceObservationDigest, authoritySourceDigest].allSatisfy(Self.isDigest),
              priorJournalDigest.map(Self.isDigest) ?? true else {
            throw StorageRootAdmissionError.invalidPair
        }
    }

    package static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// The content owner creates this only after strict authority/backup/action and
/// membership checks. Admission independently rereads and syncs the exact disk
/// journal/backup, and the repository compares its fresh typed authority digest.
package struct StorageHistoryCompletion: Codable, Equatable, Sendable {
    package let binding: StorageHistoryBinding
    package let completedJournalDigest: String
    package let authorityResultDigest: String
    package let backupResultDigest: String

    package init(binding: StorageHistoryBinding, completedJournalDigest: String,
                 authorityResultDigest: String, backupResultDigest: String) throws {
        self.binding = binding; self.completedJournalDigest = completedJournalDigest
        self.authorityResultDigest = authorityResultDigest; self.backupResultDigest = backupResultDigest
        try validate()
    }

    package func validate() throws {
        try binding.validate()
        guard [completedJournalDigest, authorityResultDigest, backupResultDigest].allSatisfy(StorageHistoryBinding.isDigest) else {
            throw StorageRootAdmissionError.invalidPair
        }
    }
}

/// Recomputed by the content owner while the same outer gate is held. The
/// repository separately checks its fresh typed authority, and Core checks
/// preparing plus the unchanged prior journal and absence of declared slots.
/// This is an abort request, never a content-completion or ownership receipt.
package struct StorageHistoryPreActionAbort: Equatable, Sendable {
    package let binding: StorageHistoryBinding
    package let observedSourceDigest: String
    package init(binding: StorageHistoryBinding, observedSourceDigest: String) {
        self.binding = binding; self.observedSourceDigest = observedSourceDigest
    }
}
