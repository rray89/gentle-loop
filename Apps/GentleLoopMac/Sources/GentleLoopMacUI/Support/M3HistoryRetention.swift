import CryptoKit
import Darwin
import Foundation
import GentleLoopCore

enum M3HistoryRetentionError: Error, Equatable {
    case contextUnavailable, stalePreview, invalidManifest, unsafeEvidence
    case verificationFailed, interrupted, ownershipUnavailable
}

/// A persisted named-zone context bound to the exact saved configuration. The
/// owned Debug clear example uses a fixture sidecar. The separate read-only
/// adapter derives it from saved Workday configuration. Mac zone is no default.
struct M3HistoryTrackingContext: Codable, Equatable, Sendable {
    let version: Int
    let configurationRevision: Int
    let anchorTimeZoneIdentifier: String
    let configurationDigest: String

    init(configuration: Data, anchorTimeZoneIdentifier: String) throws {
        let value = try JSONDecoder().decode(GentleLoopConfiguration.self, from: configuration)
        try value.validate()
        version = 1
        configurationRevision = value.revision
        self.anchorTimeZoneIdentifier = anchorTimeZoneIdentifier
        configurationDigest = M3HistoryFiles.digest(configuration)
        try validate(configuration: configuration)
    }

    func validate(configuration: Data) throws {
        guard version == 1, configurationRevision >= 0,
              TimeZone.knownTimeZoneIdentifiers.contains(anchorTimeZoneIdentifier),
              configurationDigest == M3HistoryFiles.digest(configuration),
              try JSONDecoder().decode(GentleLoopConfiguration.self, from: configuration).revision
                == configurationRevision else {
            throw M3HistoryRetentionError.contextUnavailable
        }
    }
}

struct M3HistoryClearPreview: Equatable, Identifiable, Sendable {
    let id: UUID
    let sampledAt: Date
    let context: M3HistoryTrackingContext
    let sampledCutoff: Date
    let retention: M3RetentionState
    let eligibleCount: Int
    let retainedCount: Int
    let observation: M3RetentionAuthoritySample
    var rootStamp: StorageRootStamp? = nil
    /// Records of the days scheduled breaks ran from this calendar. Clear
    /// History removes those days too, so the confirmation counts them.
    var scheduledBreaksEligibleCount = 0
    var scheduledBreaksRetainedCount = 0

    /// Every record the confirmation says will be removed, or kept.
    var totalEligibleCount: Int { eligibleCount + scheduledBreaksEligibleCount }
    var totalRetainedCount: Int { retainedCount + scheduledBreaksRetainedCount }
}

struct M3HistoryClearResult: Equatable, Sendable {
    let removedCount: Int
    let retainedCount: Int
    let cutoff: Date
}

struct M3HistoryRecoveryManifest: Codable, Equatable, Sendable {
    struct RootBinding: Codable, Equatable, Sendable {
        let rootID: UUID
        let epoch: Int
        let sourceGeneration: UInt64
        init(_ stamp: StorageRootStamp) {
            rootID = stamp.rootID; epoch = stamp.epoch; sourceGeneration = stamp.generation
        }
    }
    let version: Int
    let operationID: UUID
    let retention: M3RetentionState
    var completed: Bool
    var backupDigest: String?
    var execution: M3HistoryCopyJournal?
    var seal: String?
    var rootBinding: RootBinding? = nil

    init(version: Int, operationID: UUID, retention: M3RetentionState, completed: Bool,
         backupDigest: String?, execution: M3HistoryCopyJournal? = nil, seal: String? = nil) {
        self.version = version; self.operationID = operationID; self.retention = retention
        self.completed = completed; self.backupDigest = backupDigest; self.execution = execution; self.seal = seal
    }

    func validate() throws {
        guard [1, 2, 3, 4].contains(version),
              retention.historyClearedBefore.timeIntervalSinceReferenceDate.isFinite,
              retention.configurationRevision >= 0,
              TimeZone.knownTimeZoneIdentifiers.contains(retention.sampledTimeZoneIdentifier),
              ["iso-monday-first", "iso-monday-gap-first-valid"].contains(retention.resolutionCode),
              completed == (backupDigest != nil),
              backupDigest.map({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) ?? true else {
            throw M3HistoryRetentionError.invalidManifest
        }
        if version == 1 {
            guard execution == nil, seal == nil, rootBinding == nil else { throw M3HistoryRetentionError.invalidManifest }
        } else {
            guard let execution, seal.map(M3HistoryCopyJournal.digest) == true,
                  !completed || (execution.authorityResultDigest != nil && backupDigest == execution.backupResultDigest) else {
                throw M3HistoryRetentionError.invalidManifest
            }
            guard (version >= 3) == (execution.content != nil) else { throw M3HistoryRetentionError.invalidManifest }
            if version >= 3 {
                guard let staging = execution.staging else { throw M3HistoryRetentionError.invalidManifest }
                try staging.validate(operationID: operationID, targets: execution.entries.filter { $0.action == .session }.map(\.path))
                guard let rootBinding, rootBinding.epoch == StorageRootAdmission.protocolEpoch,
                      rootBinding.sourceGeneration > 0, rootBinding.sourceGeneration < UInt64.max,
                      execution.catalog != nil else { throw M3HistoryRetentionError.invalidManifest }
            } else if execution.staging != nil || execution.catalog != nil
                || rootBinding != nil || execution.entries.contains(where: { $0.copyID != nil }) { throw M3HistoryRetentionError.invalidManifest }
            try execution.validate()
        }
    }
}

/// All mutations occur under the repository's serialized authority lease.
/// Manifest first, one idempotent authority transaction, verified backup,
/// retired-copy sanitization, then the completed manifest. Any interruption
/// leaves a pending durable request and never reports success.
final class M3HistoryRetention: @unchecked Sendable {
    static let contextFilename = "history-tracking-context-v1.json"
    static let manifestFilename = "history-recovery-manifest-v1.json"
    static let backupFilename = "history-sanitized-backup-v1.json"
    private let repositoryLock = NSLock()
    private var currentRepository: CoreDataM3DataRepository
    var repository: CoreDataM3DataRepository { repositoryLock.withLock { currentRepository } }
    let ownership: any M3HistoryOwnership

    init(repository: CoreDataM3DataRepository, ownership: any M3HistoryOwnership) {
        currentRepository = repository; self.ownership = ownership
    }

    func replaceRepository(_ repository: CoreDataM3DataRepository) {
        repositoryLock.withLock { currentRepository = repository }
    }

    enum Fault: Sendable {
        case none, afterManifest, duringAuthority, afterAuthority, beforeBackup, beforeSanitization
        case afterCopyRename, afterBackup, beforeCompleted, copyWriteFailure, manifestWriteFailure, resultJournalWriteFailure
        case afterPending, beforeReady, afterRemove
    }

    func preview(at now: Date) throws -> M3HistoryClearPreview {
        let repository = self.repository, ownership = self.ownership
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        return try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            let coordination = try Self.coordinationFiles(repository)
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership, coordination: coordination)
            let existing = try files.validatedRetentionEvidence(storeRetention: snapshot.retentionState)
            if let admission = repository.rootAdmission {
                try Self.requireManagedPriorReceipt(existing, admission: admission, files: files)
            }
            guard existing.map({ $0.version == (ownership.manifestVersion) }) ?? true else {
                throw M3HistoryRetentionError.invalidManifest
            }
            let context = try files.context(configuration: snapshot.runtime?.configuration)
            let resolved = try Self.mondayCutoff(at: now, zoneIdentifier: context.anchorTimeZoneIdentifier)
            let proposed = M3RetentionState(historyClearedBefore: resolved.cutoff,
                sampledTimeZoneIdentifier: context.anchorTimeZoneIdentifier,
                configurationRevision: context.configurationRevision, resolutionCode: resolved.code)
            let retention = Self.maximum(proposed, snapshot.retentionState, existing?.retention)
            let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
            let operationID = UUID()
            _ = try M3HistoryCopyJournal.freeze(capture, context: context,
                cutoff: retention.historyClearedBefore, priorBackupDigest: existing?.backupDigest,
                supportedContent: repository.rootAdmission != nil, operationID: operationID,
                registry: self.registry(repository), prior: existing?.execution, coordination: coordination)
            let eligible = snapshot.actualIntervals.filter { Self.eligible($0, cutoff: retention.historyClearedBefore) }.count
            return M3HistoryClearPreview(id: operationID, sampledAt: now, context: context,
                sampledCutoff: resolved.cutoff, retention: retention, eligibleCount: eligible,
                retainedCount: snapshot.actualIntervals.count - eligible, observation: capture.authority,
                rootStamp: repository.rootAdmission?.stamp)
        }
    }

    func commit(_ preview: M3HistoryClearPreview) throws -> M3HistoryClearResult {
        try commit(preview, fault: .none)
    }

    func commit(_ preview: M3HistoryClearPreview, fault injectedFault: Fault, hooks: M3HistoryExecutionHooks? = nil) throws -> M3HistoryClearResult {
        #if DEBUG
        let fault = injectedFault
        #else
        let fault = Fault.none
        #endif
        if repository.rootAdmission != nil { return try commitManaged(preview, fault: fault, hooks: hooks) }
        guard hooks == nil else { throw M3HistoryRetentionError.unsafeEvidence }
        let repository = self.repository, ownership = self.ownership
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        return try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership)
            let prior = try files.validatedRetentionEvidence(storeRetention: snapshot.retentionState)
            guard prior.map({ $0.version == 2 }) ?? true else { throw M3HistoryRetentionError.invalidManifest }
            let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
            if let prior, prior.operationID == preview.id, prior.completed, let journal = prior.execution {
                try journal.check(capture.authority.copies.inventory, sources: capture.sources, snapshot: snapshot,
                                  cutoff: prior.retention.historyClearedBefore, completed: true)
                return .init(removedCount: 0, retainedCount: snapshot.actualIntervals.count,
                             cutoff: prior.retention.historyClearedBefore)
            }
            let resolved = try Self.mondayCutoff(at: preview.sampledAt, zoneIdentifier: preview.context.anchorTimeZoneIdentifier)
            let sampled = M3RetentionState(historyClearedBefore: resolved.cutoff,
                sampledTimeZoneIdentifier: preview.context.anchorTimeZoneIdentifier,
                configurationRevision: preview.context.configurationRevision, resolutionCode: resolved.code)
            guard preview.sampledCutoff == resolved.cutoff,
                  Self.maximum(sampled, snapshot.retentionState, prior?.retention) == preview.retention,
                  (try? files.context(configuration: snapshot.runtime?.configuration)) == preview.context,
                  Self.maximum(preview.retention, snapshot.retentionState, prior?.retention) == preview.retention,
                  capture.authority == preview.observation else { throw M3HistoryRetentionError.stalePreview }
            let journal = try M3HistoryCopyJournal.freeze(capture, context: preview.context,
                cutoff: preview.retention.historyClearedBefore, priorBackupDigest: prior?.backupDigest,
                supportedContent: false, operationID: preview.id,
                registry: M3RetentionCopyRegistry.load(at: ownership.root), prior: prior?.execution)
            // The real managed attachment-drain bridge is required before a
            // store-removal operation can publish or mutate anything.
            guard journal.catalog?.requiresAttachmentDrain != true else { throw M3HistoryRetentionError.unsafeEvidence }
            let manifest = M3HistoryRecoveryManifest(version: 2, operationID: preview.id,
                retention: preview.retention, completed: false, backupDigest: nil, execution: journal)
            try files.writeManifest(manifest, initial: true, failBeforeRename: fault == .manifestWriteFailure)
            if fault == .afterManifest { throw M3HistoryRetentionError.interrupted }
            return try M3HistoryCopyExecution(repository: repository, reader: reader, lease: lease,
                files: files, ownership: ownership, manifest: manifest).run(fault: fault)
        }
    }

    func registry(_ repository: CoreDataM3DataRepository) throws -> M3RetentionCopyRegistry? {
        let value = try M3RetentionCopyRegistry.load(at: ownership.root)
        if let admission = repository.rootAdmission {
            guard let value else { throw M3HistoryRetentionError.unsafeEvidence }
            try value.requireRoot(ownership: ownership, admission: admission)
        } else if value != nil { throw M3HistoryRetentionError.unsafeEvidence }
        return value
    }

    static func coordinationFiles(_ repository: CoreDataM3DataRepository) throws -> [String: Data] {
        guard let admission = repository.rootAdmission else { return [:] }
        guard let permit = try admission.borrowedPermit() else { throw StorageRootAdmissionError.invalidPermit }
        return try admission.historyCoordinationFiles(using: permit)
    }

    /// Bootstrap calls this only after its outer legacy lease has unwound and
    /// before returning the instance to a caller. Unknown/v1 execution refuses.
    static func replayIfNeeded(repository: CoreDataM3DataRepository, ownership: any M3HistoryOwnership) throws {
        let reader = try M3RetentionInventoryReader(repository: repository, ownership: ownership)
        try repository.withOwnedHistoryMaintenance(ownership: ownership) { snapshot, lease in
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership)
            guard let manifest = try files.validatedRetentionEvidence(storeRetention: snapshot.retentionState,
                allowsPendingRequest: true) else { return }
            // V3 is admitted only by openManaged's real history binding. This
            // legacy bootstrap path preserves the original V2 replay contract.
            guard manifest.version == 2, let journal = manifest.execution else { throw M3HistoryRetentionError.invalidManifest }
            let capture = try reader.captureOwnedHistory(snapshot: snapshot, under: lease)
            try journal.check(capture.authority.copies.inventory, sources: capture.sources, snapshot: snapshot,
                              cutoff: manifest.retention.historyClearedBefore, completed: manifest.completed)
            if !manifest.completed {
                _ = try M3HistoryCopyExecution(repository: repository, reader: reader, lease: lease,
                    files: files, ownership: ownership, manifest: manifest).run(fault: .none)
            }
        }
    }

    static func eligible(_ interval: M3ActualInterval, cutoff: Date) -> Bool {
        interval.endedAt.map { $0 <= cutoff } ?? false
    }

    /// Relaunch closes recoverable activity at the last real observation.
    /// Before installing a cutoff, that observation must be newer than it;
    /// otherwise a later unclean launch could recreate cleared history.
    static func requiresFreshRecoveryObservation(_ snapshot: M3DataSnapshot, cutoff: Date) throws -> Bool {
        guard let bytes = snapshot.runtime?.session else { return false }
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        try FileSessionSnapshotStore.validate(session)
        guard session.lastDurableObservation.wallTime <= cutoff else { return false }
        let state = session.state
        let hasOpenPresence = state.presenceTransitions.last.map { latest in
            latest.bucket != .unknown && state.workdayInstances.contains { $0.id == latest.workdayInstanceID }
        } ?? false
        return state.activeIntent != nil || state.pendingRoutineRest != nil
            || state.pendingScheduleOccurrence != nil || hasOpenPresence
    }

    static func maximum(_ proposed: M3RetentionState, _ store: M3RetentionState?,
                        _ manifest: M3RetentionState?) -> M3RetentionState {
        [proposed, store, manifest].compactMap { $0 }.max {
            $0.historyClearedBefore < $1.historyClearedBefore
        }!
    }

    static func mondayCutoff(at now: Date, zoneIdentifier: String) throws -> (cutoff: Date, code: String) {
        guard now.timeIntervalSinceReferenceDate.isFinite,
              TimeZone.knownTimeZoneIdentifiers.contains(zoneIdentifier),
              let zone = TimeZone(identifier: zoneIdentifier) else {
            throw M3HistoryRetentionError.contextUnavailable
        }
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        // Derive the civil Monday in a UTC calendar, independent of missing or
        // repeated local midnights and 23/25-hour days.
        let local = calendar.dateComponents([.year, .month, .day, .weekday], from: now)
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let day = civil.date(from: DateComponents(year: local.year, month: local.month, day: local.day)),
              let monday = civil.date(byAdding: .day, value: -((local.weekday! + 5) % 7), to: day) else {
            throw M3HistoryRetentionError.contextUnavailable
        }
        var components = civil.dateComponents([.year, .month, .day], from: monday)
        components.hour = 0; components.minute = 0; components.second = 0
        guard let cutoff = calendar.nextDate(after: monday.addingTimeInterval(-172_800),
                matching: components, matchingPolicy: .nextTime, repeatedTimePolicy: .first,
                direction: .forward), cutoff <= now else {
            throw M3HistoryRetentionError.contextUnavailable
        }
        let matched = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: cutoff)
        guard matched.year == components.year, matched.month == components.month,
              matched.day == components.day else { throw M3HistoryRetentionError.contextUnavailable }
        return (cutoff, matched.hour == 0 && matched.minute == 0
                ? "iso-monday-first" : "iso-monday-gap-first-valid")
    }

    /// Known typed history only. Callers validate the snapshot first; accepting
    /// it does not classify unknown JSON fields or authorize sanitization.
    static func containsEligibleSessionHistory(_ state: SessionState, cutoff: Date) -> Bool {
        state.completedIntents.contains { $0.endedAt <= cutoff }
            || state.completedRoutineOccurrences.contains { $0.endedAt <= cutoff }
            || state.completedScheduleOccurrences.contains { $0.endedAt <= cutoff }
            || state.presenceTransitions.contains {
                eligiblePresence($0, transitions: state.presenceTransitions,
                                 workdays: state.workdayInstances, cutoff: cutoff)
            }
    }

    private static func eligiblePresence(_ item: PresenceTransition, transitions: [PresenceTransition],
                                         workdays: [WorkdayInstance], cutoff: Date) -> Bool {
        // Each transition ends at the next transition in its Workday, or that
        // Workday's end. An old start alone does not make a crossing eligible.
        let next = transitions.filter { $0.workdayInstanceID == item.workdayInstanceID && $0.at > item.at }.map(\.at).min()
        let end = next ?? workdays.first { $0.id == item.workdayInstanceID }?.endAt
        return end.map { $0 <= cutoff } ?? false
    }

    static func sanitizedSession(_ data: Data, cutoff: Date) throws -> Data {
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        var state = snapshot.state
        state.completedIntents.removeAll { $0.endedAt <= cutoff }
        state.completedRoutineOccurrences.removeAll { $0.endedAt <= cutoff }
        state.completedScheduleOccurrences.removeAll { $0.endedAt <= cutoff }
        let transitions = state.presenceTransitions
        let workdays = state.workdayInstances
        state.presenceTransitions.removeAll { item in
            eligiblePresence(item, transitions: transitions, workdays: workdays, cutoff: cutoff)
        }
        let sanitized = SessionSnapshot(state: state, lastDurableObservation: snapshot.lastDurableObservation,
            greatestTrustedWallTime: snapshot.greatestTrustedWallTime, processLifecycle: snapshot.processLifecycle,
            timeZoneIdentifier: snapshot.timeZoneIdentifier)
        try FileSessionSnapshotStore.validate(sanitized)
        if sanitized == snapshot { return data }
        return try M3HistoryFiles.encode(sanitized)
    }
}
