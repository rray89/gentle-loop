import Foundation
import GentleLoopCore

/// Confined to one checked repository/context lease. No execution object or
/// mutation capability escapes the service's synchronous maintenance interval.
final class M3HistoryCopyExecution: @unchecked Sendable {
    let repository: CoreDataM3DataRepository
    let reader: M3RetentionInventoryReader
    let lease: M3HistoryMaintenanceLease
    let files: M3HistoryFiles
    let ownership: any M3HistoryOwnership
    private var manifest: M3HistoryRecoveryManifest

    init(repository: CoreDataM3DataRepository, reader: M3RetentionInventoryReader,
         lease: M3HistoryMaintenanceLease, files: M3HistoryFiles,
         ownership: any M3HistoryOwnership, manifest: M3HistoryRecoveryManifest) {
        self.repository = repository; self.reader = reader; self.lease = lease
        self.files = files; self.ownership = ownership; self.manifest = manifest
    }

    func run(fault: M3HistoryRetention.Fault) throws -> M3HistoryClearResult {
        guard lease.admits(repository), [2, 3, 4].contains(manifest.version), !manifest.completed else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        if manifest.version >= 3 {
            guard let admission = repository.rootAdmission, let permit = try admission.borrowedPermit() else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            let binding = try admission.historyBinding(using: permit)
            guard binding.operationID == manifest.operationID,
                  manifest.rootBinding == M3HistoryRecoveryManifest.RootBinding(admission.stamp) else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            try admission.requireExecutingHistory(using: permit)
        }
        return try repository.clearHistoryAtomically(ownership: ownership,
            interruptBeforeSave: fault == .duringAuthority, prepare: { snapshot in
                let capture = try self.checkedCapture(snapshot)
                if let staging = self.manifest.execution?.staging {
                    try self.files.removeDeclaredStaging(staging, observed: capture.authority.copies.inventory)
                }
                return self.manifest.retention
            }, willSave: { snapshot in
                guard var journal = self.manifest.execution else { throw M3HistoryRetentionError.invalidManifest }
                let result = try M3HistoryCopyJournal.snapshotDigest(snapshot)
                let backup = try M3HistoryFiles.digest(self.files.verifiedBackupData(snapshot, strict: self.manifest.version >= 3))
                guard journal.authorityResultDigest.map({ $0 == result }) ?? true,
                      journal.backupResultDigest.map({ $0 == backup }) ?? true else {
                    throw M3HistoryRetentionError.verificationFailed
                }
                journal.authorityResultDigest = result; journal.backupResultDigest = backup
                self.manifest.execution = journal
                // Persist both acceptable authority outcomes before SQLite save.
                try self.files.writeManifest(self.manifest, failBeforeRename: fault == .resultJournalWriteFailure)
            }, complete: { snapshot, removed in
                try self.files.executionHooks?.emit(.authoritySaved)
                if fault == .afterAuthority || fault == .beforeBackup { throw M3HistoryRetentionError.interrupted }
                _ = try self.checkedCapture(snapshot)
                let digest = try self.files.writeVerifiedBackup(snapshot, strict: self.manifest.version >= 3,
                                                               staging: self.manifest.execution?.staging?.backup)
                guard digest == self.manifest.execution?.backupResultDigest else { throw M3HistoryRetentionError.verificationFailed }
                if fault == .afterBackup || fault == .beforeSanitization { throw M3HistoryRetentionError.interrupted }
                try self.finishCopies(snapshot, fault: fault)
                if fault == .beforeCompleted { throw M3HistoryRetentionError.interrupted }
                let completedCapture = try self.checkedCapture(snapshot, completed: true)
                try self.files.synchronizeVerifiedDirectories(completedCapture.authority.copies.inventory)
                self.manifest.completed = true; self.manifest.backupDigest = digest
                try self.files.writeManifest(self.manifest)
                guard try self.files.verifiedBackup() == snapshot else { throw M3HistoryRetentionError.verificationFailed }
                _ = try self.checkedCapture(snapshot, completed: true)
                try self.files.executionHooks?.emit(.completed)
                return .init(removedCount: removed, retainedCount: snapshot.actualIntervals.count,
                             cutoff: self.manifest.retention.historyClearedBefore)
            })
    }

    private func checkedCapture(_ snapshot: M3DataSnapshot, completed: Bool = false) throws -> M3RetentionSessionSourceCapture {
        guard lease.admits(repository), let journal = manifest.execution else { throw M3HistoryRetentionError.unsafeEvidence }
        let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
        try journal.check(capture.authority.copies.inventory, sources: capture.sources, snapshot: snapshot,
                          cutoff: manifest.retention.historyClearedBefore, completed: completed,
                          coordination: M3HistoryRetention.coordinationFiles(repository))
        return capture
    }

    private func finishCopies(_ snapshot: M3DataSnapshot, fault: M3HistoryRetention.Fault) throws {
        guard let journal = manifest.execution else { throw M3HistoryRetentionError.invalidManifest }
        let actions = journal.entries.filter { $0.action == .session || $0.action == .remove }.sorted {
            // Files first, then deepest directories. SQLite's main member is
            // last among its companions, so interruption never creates a new
            // unrecognized orphan companion merely through removal order.
            if ($0.metadata.kind == .directory) != ($1.metadata.kind == .directory) {
                return $0.metadata.kind != .directory
            }
            if $0.path.count != $1.path.count { return $0.path.count > $1.path.count }
            return $0.path < $1.path
        }
        for entry in actions {
            let capture = try checkedCapture(snapshot)
            if entry.action == .remove {
                if let observed = capture.authority.copies.inventory.entries.first(where: { $0.relativePath == entry.path }) {
                    if let id = entry.copyID, let unit = journal.catalog?.units.first(where: { $0.id == id }) {
                        if unit.producer.isStore {
                            guard let admission = repository.rootAdmission,
                                  let permit = try admission.borrowedPermit() else { throw M3HistoryRetentionError.unsafeEvidence }
                            try admission.requireHistoryAttachmentsDrained(using: permit)
                        }
                        try files.removeJournaledMember(entry, unit: unit, observed: observed)
                    } else {
                        guard journal.catalog == nil, entry.path == "session-v1.corrupt-example.json",
                              entry.reason == "explicit-owned-retired-corrupt-example" else { throw M3HistoryRetentionError.unsafeEvidence }
                        try files.removeJournaledCorruptExample()
                    }
                    if fault == .afterRemove { throw M3HistoryRetentionError.interrupted }
                }
            } else if entry.action == .session {
                guard let source = capture.sources[entry.path],
                      let observed = capture.authority.copies.inventory.entries.first(where: { $0.relativePath == entry.path }) else {
                    throw M3HistoryRetentionError.verificationFailed
                }
                if observed.digest == entry.resultDigest { continue }
                let observation = M3RetentionSessionCopyPlanner.Observation(sample: capture.authority.copies.inventory, entry: observed)
                let cutoff = manifest.retention.historyClearedBefore
                let plan = M3RetentionSessionCopyPlanner.plan(observation: observation, source: source, cutoff: cutoff)
                let evidence = try M3RetentionSessionCopyPlanner.verify(plan, observation: observation, source: source, cutoff: cutoff)
                guard evidence.sourceDigest == entry.sourceDigest, evidence.resultDigest == entry.resultDigest,
                      M3HistoryCopyJournal.counts(evidence.removed) == entry.removed,
                      M3HistoryCopyJournal.counts(evidence.retained) == entry.retained,
                      case let .candidate(candidate, _) = plan.disposition else { throw M3HistoryRetentionError.verificationFailed }
                try files.durableWrite(candidate, to: ownership.root.appending(path: entry.path),
                                       staging: journal.staging?.actions.first(where: { $0.target == entry.path })?.slot,
                                       failBeforeRename: fault == .copyWriteFailure)
                if fault == .afterCopyRename { throw M3HistoryRetentionError.interrupted }
                let written = try checkedCapture(snapshot)
                guard let bytes = written.sources[entry.path] else { throw M3HistoryRetentionError.verificationFailed }
                // Independently verify the actual re-read result against the
                // still-live ORIGINAL source, not merely a sanitized fixed point.
                let actual = M3RetentionSessionCopyPlanner.Plan(observation: observation, cutoff: cutoff,
                                                               disposition: .candidate(bytes, evidence))
                try M3RetentionSessionCopyPlanner.verify(actual, observation: observation, source: source, cutoff: cutoff)
            }
        }
    }
}
