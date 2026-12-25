import Foundation
import GentleLoopCore

extension M3HistoryRetention {
    private struct Frozen: Sendable {
        let manifest: M3HistoryRecoveryManifest
        let binding: StorageHistoryBinding
    }

    func commitManaged(_ preview: M3HistoryClearPreview, fault: Fault,
                       hooks: M3HistoryExecutionHooks?) throws -> M3HistoryClearResult {
        let source = repository, ownership = self.ownership
        guard let admission = source.rootAdmission, let expected = preview.rootStamp else {
            throw M3HistoryRetentionError.stalePreview
        }
        // A repeated confirmation never starts a second operation/generation.
        if admission.completedHistory?.binding.operationID == preview.id {
            return try StorageRootAdmission.withCall(at: ownership.root, admission: admission) { _ in
                try Self.verifyManagedCompleted(source, ownership: ownership, completion: admission.completedHistory!)
                let snapshot = try source.loadSnapshot()
                return .init(removedCount: 0, retainedCount: snapshot.actualIntervals.count,
                             cutoff: preview.retention.historyClearedBefore)
            }
        }
        var frozen: Frozen?
        let outcome = try admission.withNewHistoryClear(expectedStamp: expected, freeze: { permit in
            let reader = try M3RetentionInventoryReader(repository: source, ownership: ownership)
            let value = try source.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
                guard try !Self.requiresFreshRecoveryObservation(snapshot,
                    cutoff: preview.retention.historyClearedBefore) else {
                    throw M3HistoryRetentionError.stalePreview
                }
                let coordination = try admission.historyCoordinationFiles(using: permit)
                let files = M3HistoryFiles(root: ownership.root, ownership: ownership, coordination: coordination)
                let prior = try files.validatedRetentionEvidence(storeRetention: snapshot.retentionState)
                try Self.requireManagedPriorReceipt(prior, admission: admission, files: files)
                let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
                let resolved = try Self.mondayCutoff(at: preview.sampledAt, zoneIdentifier: preview.context.anchorTimeZoneIdentifier)
                let sampled = M3RetentionState(historyClearedBefore: resolved.cutoff,
                    sampledTimeZoneIdentifier: preview.context.anchorTimeZoneIdentifier,
                    configurationRevision: preview.context.configurationRevision, resolutionCode: resolved.code)
                guard preview.sampledCutoff == resolved.cutoff,
                      Self.maximum(sampled, snapshot.retentionState, prior?.retention) == preview.retention,
                      (try? files.context(configuration: snapshot.runtime?.configuration)) == preview.context,
                      capture.authority == preview.observation, preview.rootStamp == admission.stamp,
                      let registry = try self.registry(source) else { throw M3HistoryRetentionError.stalePreview }
                let journal = try M3HistoryCopyJournal.freeze(capture, context: preview.context,
                    cutoff: preview.retention.historyClearedBefore, priorBackupDigest: prior?.backupDigest,
                    supportedContent: true, operationID: preview.id, registry: registry,
                    prior: prior?.execution, coordination: coordination)
                var manifest = M3HistoryRecoveryManifest(version: ownership.manifestVersion, operationID: preview.id,
                    retention: preview.retention, completed: false, backupDigest: nil, execution: journal)
                manifest.rootBinding = .init(admission.stamp)
                manifest = try JSONDecoder().decode(M3HistoryRecoveryManifest.self, from: files.encodedManifest(manifest))
                let binding = try StorageHistoryBinding(stamp: admission.stamp, operationID: preview.id,
                    catalogID: registry.catalogID, initialOperationDigest: M3HistoryFiles.digest(files.encodedManifest(manifest)),
                    catalogDigest: M3HistoryFiles.digest(M3HistoryFiles.encode(journal.catalog)),
                    registryDigest: journal.catalog!.registryDigest,
                    sourceObservationDigest: M3HistoryCopyJournal.sourceObservationDigest(capture,
                        staging: journal.staging!.paths, coordination: coordination),
                    authoritySourceDigest: journal.authoritySourceDigest,
                    priorJournalDigest: capture.authority.copies.inventory.entries.first {
                        $0.relativePath == Self.manifestFilename
                    }?.digest, journalVersion: ownership.manifestVersion)
                return Frozen(manifest: manifest, binding: binding)
            }
            frozen = value
            return value.binding
        }, run: { permit, binding in
            guard let frozen, frozen.binding == binding else { throw M3HistoryRetentionError.invalidManifest }
            #if DEBUG
            if let hooks {
                try hooks.emit(.bound(operationID: binding.operationID,
                    childReceipt: try (ownership as? M3HistoryExampleOwnership).map { try $0.childReceipt(admission: admission, permit: permit) } ?? Data()))
            }
            #endif
            if fault == .afterPending { throw M3HistoryRetentionError.interrupted }
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership, executionHooks: hooks)
            try files.writeManifest(frozen.manifest, initial: true, failBeforeRename: fault == .manifestWriteFailure)
            if fault == .afterManifest { throw M3HistoryRetentionError.interrupted }
            try admission.markHistoryExecuting(using: permit)
            return try Self.executeManaged(source, ownership: ownership, admission: admission, permit: permit,
                binding: binding, manifest: frozen.manifest, fault: fault, hooks: hooks)
        })
        replaceRepository(outcome.repository)
        try hooks?.emit(.ready)
        return outcome.result
    }

    private static func requireBinding(_ manifest: M3HistoryRecoveryManifest, binding: StorageHistoryBinding,
                                       files: M3HistoryFiles) throws {
        try manifest.validate(); try binding.validate()
        guard [3, 4].contains(manifest.version), manifest.version == binding.journalVersion,
              manifest.version == files.ownership?.manifestVersion, manifest.operationID == binding.operationID,
              manifest.rootBinding?.rootID == binding.rootID, manifest.rootBinding?.epoch == binding.epoch,
              manifest.rootBinding?.sourceGeneration == binding.sourceGeneration,
              let journal = manifest.execution, let catalog = journal.catalog,
              catalog.catalogID == binding.catalogID, catalog.registryDigest == binding.registryDigest,
              journal.authoritySourceDigest == binding.authoritySourceDigest,
              try M3HistoryFiles.digest(M3HistoryFiles.encode(catalog)) == binding.catalogDigest else {
            throw M3HistoryRetentionError.invalidManifest
        }
        // Update/completed journals preserve the entire initial action set.
        // Reconstructing only its metadata shape checks the original sealed
        // digest; no source/candidate payload is reconstructed or journaled.
        var initial = manifest
        initial.completed = false; initial.backupDigest = nil; initial.seal = nil
        initial.execution?.authorityResultDigest = nil; initial.execution?.backupResultDigest = nil
        guard try M3HistoryFiles.digest(files.encodedManifest(initial)) == binding.initialOperationDigest else {
            throw M3HistoryRetentionError.invalidManifest
        }
    }

    private static func executeManaged(_ source: CoreDataM3DataRepository,
        ownership: any M3HistoryOwnership, admission: StorageRootAdmission, permit: StorageCallPermit,
        binding: StorageHistoryBinding, manifest: M3HistoryRecoveryManifest, fault: Fault,
        hooks: M3HistoryExecutionHooks? = nil)
        throws -> (repository: CoreDataM3DataRepository, result: M3HistoryClearResult) {
        let files = M3HistoryFiles(root: ownership.root, ownership: ownership, executionHooks: hooks)
        try requireBinding(manifest, binding: binding, files: files)
        var active = source
        do {
            if !manifest.completed {
                try admission.requireExecutingHistory(using: permit)
                if manifest.execution?.catalog?.requiresAttachmentDrain == true {
                    try source.shutdown()
                    try admission.drainHistoryAttachments(using: permit)
                    active = try CoreDataM3DataRepository.reopenManagedHistory(ownership: ownership,
                        admission: admission, permit: permit)
                }
                let current = active
                let reader = try M3RetentionInventoryReader(repository: current, ownership: ownership)
                let result = try current.withOwnedHistoryMaintenance(ownership: ownership) { _, lease in
                    return try M3HistoryCopyExecution(repository: current, reader: reader, lease: lease,
                        files: files, ownership: ownership, manifest: manifest).run(fault: fault)
                }
                if fault == .beforeReady { throw M3HistoryRetentionError.interrupted }
                let completion = try completionEvidence(current, ownership: ownership, binding: binding)
                return (try current.completeManagedHistory(ownership: ownership, permit: permit, completion: completion), result)
            }
            // Completion is distinct from mutation admission. An identical
            // pending→ready transition may still need its durability handoff.
            let completion = try completionEvidence(active, ownership: ownership, binding: binding)
            let snapshot = try active.loadSnapshot()
            let next = try active.completeManagedHistory(ownership: ownership, permit: permit, completion: completion)
            return (next, .init(removedCount: 0, retainedCount: snapshot.actualIntervals.count,
                               cutoff: manifest.retention.historyClearedBefore))
        } catch {
            if active !== source { try? active.shutdown() }
            throw error
        }
    }

    private static func completionEvidence(_ repository: CoreDataM3DataRepository,
        ownership: any M3HistoryOwnership, binding: StorageHistoryBinding) throws -> StorageHistoryCompletion {
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        return try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            let coordination = try coordinationFiles(repository)
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership, coordination: coordination)
            guard let manifest = try files.validatedRetentionEvidence(storeRetention: snapshot.retentionState),
                  manifest.completed, let journal = manifest.execution,
                  try files.verifiedBackup() == snapshot else { throw M3HistoryRetentionError.verificationFailed }
            try requireBinding(manifest, binding: binding, files: files)
            let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
            try journal.check(capture.authority.copies.inventory, sources: capture.sources, snapshot: snapshot,
                cutoff: manifest.retention.historyClearedBefore, completed: true, coordination: coordination)
            guard let manifestDigest = capture.authority.copies.inventory.entries.first(where: {
                $0.relativePath == Self.manifestFilename
            })?.digest, let backupDigest = journal.backupResultDigest else { throw M3HistoryRetentionError.verificationFailed }
            return try .init(binding: binding, completedJournalDigest: manifestDigest,
                authorityResultDigest: M3HistoryCopyJournal.snapshotDigest(snapshot), backupResultDigest: backupDigest)
        }
    }

    private static func verifyManagedCompleted(_ repository: CoreDataM3DataRepository,
        ownership: any M3HistoryOwnership, completion: StorageHistoryCompletion) throws {
        guard try completionEvidence(repository, ownership: ownership, binding: completion.binding) == completion else {
            throw M3HistoryRetentionError.verificationFailed
        }
    }

    /// A ready generation may contain legitimate later writes. Its previous
    /// operation's immutable journal/backup must still match Core's completion,
    /// but those old result bytes are not a snapshot of all future generations.
    static func requireManagedPriorReceipt(_ manifest: M3HistoryRecoveryManifest?,
        admission: StorageRootAdmission, files: M3HistoryFiles) throws {
        guard let completion = admission.completedHistory else {
            guard manifest == nil else { throw M3HistoryRetentionError.invalidManifest }
            return
        }
        guard let manifest, manifest.completed, let journal = manifest.execution,
              let bytes = try files.manifestBytes(),
              M3HistoryFiles.digest(bytes) == completion.completedJournalDigest,
              journal.authorityResultDigest == completion.authorityResultDigest,
              journal.backupResultDigest == completion.backupResultDigest,
              manifest.backupDigest == completion.backupResultDigest else {
            throw M3HistoryRetentionError.invalidManifest
        }
        try requireBinding(manifest, binding: completion.binding, files: files)
        guard try M3HistoryCopyJournal.snapshotDigest(files.verifiedBackup()) == completion.authorityResultDigest,
              journal.staging?.paths.allSatisfy({ !FileManager.default.fileExists(atPath: files.root.appending(path: $0).path) }) == true else {
            throw M3HistoryRetentionError.verificationFailed
        }
    }

    /// Ordinary bootstrap and the managed Debug owner share this recovery
    /// protocol. Each supplies its own provenance; old roots are never adopted.
    static func openManaged(ownership: any M3HistoryOwnership,
                            admission: StorageRootAdmission) throws -> CoreDataM3DataRepository {
        try ownership.validate()
        guard ownership.root.path == admission.rootURL.path,
              ownership.managedRootID == admission.stamp.rootID, ownership.managedEpoch == admission.stamp.epoch else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        if let binding = admission.pendingHistory {
            return try admission.withPendingHistoryClear(binding: binding) { permit in
                try CoreDataM3DataRepository.recoverInterruptedWrite(admission: admission, permit: permit)
                let files = M3HistoryFiles(root: ownership.root, ownership: ownership,
                    coordination: try admission.historyCoordinationFiles(using: permit))
                let bytes = try files.manifestBytes()
                if try admission.historyPhase(using: permit) == .preparing,
                   bytes.map(M3HistoryFiles.digest) != binding.initialOperationDigest {
                    // The only legal alternative is explicit unchanged-source
                    // abort. Missing journal after executing can never arrive here.
                    guard bytes.map(M3HistoryFiles.digest) == binding.priorJournalDigest else {
                        throw M3HistoryRetentionError.invalidManifest
                    }
                    let repository = try CoreDataM3DataRepository.reopenManagedHistory(ownership: ownership,
                        admission: admission, permit: permit)
                    do {
                        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
                        let request = try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
                            let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
                            let staging = M3HistoryStaging(operationID: binding.operationID, targets: [])
                            let digest = try M3HistoryCopyJournal.sourceObservationDigest(capture, staging: staging.paths,
                                coordination: admission.historyCoordinationFiles(using: permit))
                            guard digest == binding.sourceObservationDigest,
                                  try M3HistoryCopyJournal.snapshotDigest(snapshot) == binding.authoritySourceDigest else {
                                throw M3HistoryRetentionError.unsafeEvidence
                            }
                            try files.removeDeclaredStaging(staging, observed: capture.authority.copies.inventory)
                            return StorageHistoryPreActionAbort(binding: binding, observedSourceDigest: digest)
                        }
                        return try repository.abortManagedHistoryBeforeActions(ownership: ownership, permit: permit, request: request)
                    } catch { try? repository.shutdown(); throw error }
                }
                guard let manifest = try files.manifest() else { throw M3HistoryRetentionError.invalidManifest }
                try requireBinding(manifest, binding: binding, files: files)
                try M3RetentionInventoryReader.preflightOwnedHistory(ownership, manifest: manifest,
                    coordination: admission.historyCoordinationFiles(using: permit))
                if !manifest.completed {
                    if try admission.historyPhase(using: permit) == .preparing {
                        try admission.markHistoryExecuting(using: permit)
                    } else {
                        do { try admission.requireExecutingHistory(using: permit) }
                        catch StorageRootAdmissionError.pending { try admission.finishHistoryFrontier(using: permit) }
                    }
                }
                let repository = try CoreDataM3DataRepository.reopenManagedHistory(ownership: ownership,
                    admission: admission, permit: permit)
                do {
                    return try executeManaged(repository, ownership: ownership, admission: admission, permit: permit,
                        binding: binding, manifest: manifest, fault: .none).repository
                } catch { try? repository.shutdown(); throw error }
            }
        }
        return try StorageRootAdmission.withCall(at: ownership.root, admission: admission) { permit in
            guard let permit else { throw StorageRootAdmissionError.invalidPermit }
            try CoreDataM3DataRepository.recoverInterruptedWrite(admission: admission, permit: permit)
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership,
                coordination: try admission.historyCoordinationFiles(using: permit))
            let manifest = try files.validatedRetentionEvidence()
            try requireManagedPriorReceipt(manifest, admission: admission, files: files)
            let repository = try CoreDataM3DataRepository.open(storeURL: ownership.root.appending(path: M3DataBootstrap.storeFilename),
                admission: admission)
            do {
                let current = try repository.loadSnapshot()
                if let manifest {
                    guard let retention = current.retentionState,
                          retention.historyClearedBefore.timeIntervalSinceReferenceDate.isFinite,
                          retention.historyClearedBefore >= manifest.retention.historyClearedBefore else {
                        throw M3HistoryRetentionError.verificationFailed
                    }
                } else if current.retentionState != nil {
                    throw M3HistoryRetentionError.invalidManifest
                }
                return repository
            } catch { try? repository.shutdown(); throw error }
        }
    }
}
