import Darwin
import Foundation

import GentleLoopCore

public enum M3DataBootstrapError: Error, Equatable, Sendable {
    case authorityUnavailable
    case criticalLegacyData(String)
    case injectedFailure
}

enum M3DataBootstrapFault: Sendable {
    case none
    case beforeAdoption
    case afterAdoption
    #if DEBUG
    case beforeFreshAuthorityMarker(@Sendable () throws -> Void)
    #endif
}

public struct M3DataMigrationReport: Equatable, Sendable {
    public let backupURL: URL
    public let quarantinedRecordCount: Int

    public init(backupURL: URL, quarantinedRecordCount: Int) {
        self.backupURL = backupURL
        self.quarantinedRecordCount = quarantinedRecordCount
    }
}

public struct M3DataOpenResult: Sendable {
    public let repository: CoreDataM3DataRepository
    public let migration: M3DataMigrationReport?

    public init(
        repository: CoreDataM3DataRepository,
        migration: M3DataMigrationReport?
    ) {
        self.repository = repository
        self.migration = migration
    }
}

/// Opens the V1 local authority without destructive fallback. When legacy JSON
/// exists, the source is backed up first, imported into a temporary SQLite
/// store, validated, and only then renamed into the authority path.
public enum M3DataBootstrap {
    public static let storeFilename = "gentle-loop-v1.sqlite"
    static let authorityMarkerFilename = "gentle-loop-v1-authority.json"
    static let failedAdoptionMarkerFilename =
        "gentle-loop-v1-failed-adoption.json"

    public static func open(
        dataRootURL: URL,
        now: Date,
        fallbackTimeZone: TimeZone,
        makeID: @escaping () -> UUID,
        admission: StorageRootAdmission? = nil
    ) throws -> M3DataOpenResult {
        if let admission, !admission.isCreating,
           try admission.historyCatalogIdentity() != nil {
            let ownership = try M3ProductionHistoryOwnership(admission: admission)
            return try M3DataOpenResult(repository: M3HistoryRetention.openManaged(
                ownership: ownership, admission: admission), migration: nil)
        }
        return try openAdmitted(dataRootURL: dataRootURL, now: now,
            fallbackTimeZone: fallbackTimeZone, makeID: makeID,
            fault: .none, admission: admission)
    }

    private static func openAdmitted(
        dataRootURL: URL,
        now: Date,
        fallbackTimeZone: TimeZone,
        makeID: @escaping () -> UUID,
        fault: M3DataBootstrapFault,
        admission: StorageRootAdmission?
    ) throws -> M3DataOpenResult {
        let result = try StorageRootAdmission.withCall(at: dataRootURL, admission: admission,
                                                     borrowing: try admission?.borrowedPermit()) { _ in
            try openImplementation(
                dataRootURL: dataRootURL,
                now: now,
                fallbackTimeZone: fallbackTimeZone,
                makeID: makeID,
                fault: fault, admission: admission
            )
        }
        if let admission, admission.isCreating {
            do { try admission.finishCreation(rootID: admission.stamp.rootID, epoch: admission.stamp.epoch) }
            catch { try? result.repository.shutdown(); throw error }
        }
        return result
    }

    #if DEBUG
    static func openHistoryExample(
        ownership: M3HistoryExampleOwnership,
        now: Date
    ) throws -> M3DataOpenResult {
        do {
            try ownership.validate()
            let files = M3HistoryFiles(root: ownership.root, ownership: ownership)
            try files.requireOwnedExample()
            // Preflight before opening the migration lease, writing a marker,
            // attaching SQLite or allowing old migration-artifact cleanup.
            if let manifest = try files.validatedRetentionEvidence(allowsPendingRequest: true) {
                try M3RetentionInventoryReader.preflightOwnedHistory(ownership, manifest: manifest)
            }
        } catch { throw M3DataBootstrapError.authorityUnavailable }
        let result = try openImplementation(dataRootURL: ownership.root, now: now,
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init,
            fault: .none, historyExampleOwnership: ownership)
        // The bootstrap legacy lease has ended. Replay obtains its own
        // context -> legacy -> tracked M3 interval before any instance escapes.
        do {
            try M3HistoryRetention.replayIfNeeded(repository: result.repository, ownership: ownership)
            return result
        } catch {
            try? result.repository.shutdown()
            throw M3DataBootstrapError.authorityUnavailable
        }
    }

    static func open(
        dataRootURL: URL,
        now: Date,
        fallbackTimeZone: TimeZone,
        makeID: @escaping () -> UUID,
        fault: M3DataBootstrapFault,
        admission: StorageRootAdmission? = nil
    ) throws -> M3DataOpenResult {
        try openAdmitted(
            dataRootURL: dataRootURL,
            now: now,
            fallbackTimeZone: fallbackTimeZone,
            makeID: makeID,
            fault: fault, admission: admission
        )
    }
    #endif

    private static func openImplementation(
        dataRootURL: URL,
        now: Date,
        fallbackTimeZone: TimeZone,
        makeID: @escaping () -> UUID,
        fault: M3DataBootstrapFault,
        historyExampleOwnership: M3HistoryExampleOwnership? = nil,
        admission: StorageRootAdmission? = nil
    ) throws -> M3DataOpenResult {
        try StorageRootAdmission.requireCall(at: dataRootURL)
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: dataRootURL,
            withIntermediateDirectories: true
        )
        let legacyLease: M3LegacyMigrationLease
        do {
            legacyLease = try M3LegacyMigrationLease(dataRootURL: dataRootURL)
        } catch {
            throw M3DataBootstrapError.authorityUnavailable
        }
        defer { legacyLease.unlock() }
        let storeURL = dataRootURL.appending(
            path: storeFilename,
            directoryHint: .notDirectory
        )
        let authorityMarkerURL = dataRootURL.appending(
            path: authorityMarkerFilename,
            directoryHint: .notDirectory
        )
        let failedAdoptionMarkerURL = dataRootURL.appending(
            path: failedAdoptionMarkerFilename,
            directoryHint: .notDirectory
        )
        // This slice never activates retention against a live store. Any
        // durable proof (including an unsupported/corrupt manifest) prevents
        // production legacy import or empty-store creation. Only the Debug
        // fresh-example capability may finish its own interrupted transaction.
        let historyManifest: M3HistoryRecoveryManifest?
        do {
            historyManifest = try M3HistoryFiles(root: dataRootURL).manifest()
            if historyManifest != nil {
                guard let historyExampleOwnership,
                      historyExampleOwnership.root.standardizedFileURL.path == dataRootURL.standardizedFileURL.path,
                      fileManager.fileExists(atPath: storeURL.path) else {
                    throw M3DataBootstrapError.authorityUnavailable
                }
                try historyExampleOwnership.validate()
            }
        } catch { throw M3DataBootstrapError.authorityUnavailable }
        if fileManager.fileExists(atPath: failedAdoptionMarkerURL.path) {
            throw M3DataBootstrapError.authorityUnavailable
        }
        if fileManager.fileExists(atPath: storeURL.path) {
            do {
                // The final authority path retires JSON writers even when the
                // store later proves unreadable; recovery must not create a
                // newer competing legacy truth.
                // The owned replay freezes coordination bytes/inodes. Avoid
                // replacing an already present marker before its revalidation.
                if historyExampleOwnership == nil || !fileManager.fileExists(atPath: authorityMarkerURL.path) {
                    try recordAuthorityMarker(at: authorityMarkerURL)
                }
                let repository = try CoreDataM3DataRepository.open(
                    storeURL: storeURL, admission: admission
                )
                do {
                    if try historyExampleOwnership == nil && repository.loadSnapshot().retentionState != nil {
                        throw M3DataBootstrapError.authorityUnavailable
                    }
                } catch {
                    try? repository.shutdown()
                    throw error
                }
                return M3DataOpenResult(
                    repository: repository,
                    migration: nil
                )
            } catch {
                throw M3DataBootstrapError.authorityUnavailable
            }
        }
        if fileManager.fileExists(atPath: authorityMarkerURL.path) {
            throw M3DataBootstrapError.authorityUnavailable
        }

        let legacySources = legacySourceURLs(
            in: dataRootURL,
            fileManager: fileManager
        )
        guard !legacySources.isEmpty else {
            do {
                let repository = try CoreDataM3DataRepository.open(
                    storeURL: storeURL, admission: admission
                )
                do {
                    #if DEBUG
                    if case .beforeFreshAuthorityMarker(let prepare) = fault {
                        try prepare()
                    }
                    #endif
                    try recordAuthorityMarker(at: authorityMarkerURL)
                } catch {
                    // Only actual SDK detach releases the managed attachment.
                    // If detach fails, shutdown retains its pin and fails closed.
                    try? repository.shutdown()
                    throw error
                }
                return M3DataOpenResult(
                    repository: repository,
                    migration: nil
                )
            } catch {
                throw M3DataBootstrapError.authorityUnavailable
            }
        }

        guard admission == nil else { throw StorageRootAdmissionError.invalidPair }
        let backupURL: URL
        do {
            backupURL = try M3AuthorityLock.withLock(at: dataRootURL) {
                try backUpLegacySources(
                    legacySources,
                    dataRootURL: dataRootURL,
                    now: now,
                    uniqueID: makeID(),
                    fileManager: fileManager
                )
            }
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("backup")
        }
        guard (try? currentLegacySourcesMatchBackup(
            originalSources: legacySources,
            dataRootURL: dataRootURL,
            backupURL: backupURL,
            fileManager: fileManager
        )) == true else {
            throw M3DataBootstrapError.criticalLegacyData("backup-generation")
        }

        let imported: M3DataSnapshot
        do {
            imported = try LegacyM3DataImporter(
                dataRootURL: backupURL,
                now: now,
                fallbackTimeZone: fallbackTimeZone,
                makeID: makeID
            ).load()
        } catch let error as M3DataBootstrapError {
            throw error
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("unknown")
        }

        let temporaryURL = dataRootURL.appending(
            path: "gentle-loop-v1.migration-\(makeID().uuidString).sqlite",
            directoryHint: .notDirectory
        )
        var adopted = false
        do {
            let temporary = try CoreDataM3DataRepository.open(
                storeURL: temporaryURL
            )
            try temporary.install(imported)
            try temporary.recordLegacyMigration(
                completedAt: now,
                backupURL: backupURL,
                sessionID: makeID()
            )
            try temporary.validate()
            try temporary.shutdown()
            if case .beforeAdoption = fault {
                throw M3DataBootstrapError.injectedFailure
            }
            let didAdopt = try M3AuthorityLock.withLock(at: dataRootURL) {
                guard !fileManager.fileExists(atPath: storeURL.path) else {
                    return false
                }
                guard try currentLegacySourcesMatchBackup(
                    originalSources: legacySources,
                    dataRootURL: dataRootURL,
                    backupURL: backupURL,
                    fileManager: fileManager
                ) else {
                    throw M3DataBootstrapError.criticalLegacyData(
                        "backup-generation"
                    )
                }
                try fileManager.moveItem(at: temporaryURL, to: storeURL)
                return true
            }
            if !didAdopt {
                removeTemporaryStore(at: temporaryURL, fileManager: fileManager)
                try recordAuthorityMarker(at: authorityMarkerURL)
                return M3DataOpenResult(
                    repository: try CoreDataM3DataRepository.open(storeURL: storeURL),
                    migration: nil
                )
            }
            adopted = true
            if case .afterAdoption = fault {
                throw M3DataBootstrapError.injectedFailure
            }
            let repository = try CoreDataM3DataRepository.open(
                storeURL: storeURL
            )
            try repository.validate()
            try recordAuthorityMarker(at: authorityMarkerURL)
            #if DEBUG
            if fileManager.fileExists(atPath: dataRootURL.appending(path: M3RetentionCopyRegistry.filename).path) {
                do {
                    try M3AuthorityLock.withLock(at: dataRootURL) {
                        try M3RetentionCopyRegistry.finishLegacyGeneration(at: dataRootURL, generation: backupURL, retired: true)
                    }
                } catch {
                    try? repository.shutdown()
                    throw error
                }
            }
            #endif
            return M3DataOpenResult(
                repository: repository,
                migration: M3DataMigrationReport(
                    backupURL: backupURL,
                    quarantinedRecordCount: imported.quarantine.count
                )
            )
        } catch let error as M3DataBootstrapError {
            if adopted {
                do {
                    let failureID = makeID()
                    try recordFailedAdoptionMarker(
                        at: failedAdoptionMarkerURL,
                        sessionID: failureID
                    )
                    try quarantineFailedAdoption(
                        at: storeURL,
                        sessionID: failureID,
                        fileManager: fileManager
                    )
                    try fileManager.removeItem(at: failedAdoptionMarkerURL)
                } catch {
                    removeTemporaryStore(at: temporaryURL, fileManager: fileManager)
                    throw M3DataBootstrapError.authorityUnavailable
                }
            }
            removeTemporaryStore(at: temporaryURL, fileManager: fileManager)
            throw error
        } catch {
            if adopted {
                do {
                    let failureID = makeID()
                    try recordFailedAdoptionMarker(
                        at: failedAdoptionMarkerURL,
                        sessionID: failureID
                    )
                    try quarantineFailedAdoption(
                        at: storeURL,
                        sessionID: failureID,
                        fileManager: fileManager
                    )
                    try fileManager.removeItem(at: failedAdoptionMarkerURL)
                } catch {
                    removeTemporaryStore(at: temporaryURL, fileManager: fileManager)
                    throw M3DataBootstrapError.authorityUnavailable
                }
            }
            removeTemporaryStore(at: temporaryURL, fileManager: fileManager)
            throw M3DataBootstrapError.authorityUnavailable
        }
    }

    private static func legacySourceURLs(
        in root: URL,
        fileManager: FileManager
    ) -> [URL] {
        let names = [
            "configuration-v1.json",
            "configuration-v1.backup.json",
            "session-v1.json",
            "session-v1.backup.json",
            "onboarding-v1.json",
            "onboarding-v1.backup.json",
            "selected-day-plans-v1",
            "selected-day-reminder-occurrences-v1",
        ]
        return names.map { root.appending(path: $0) }.filter {
            fileManager.fileExists(atPath: $0.path)
        }
    }

    private static func backUpLegacySources(
        _ sources: [URL],
        dataRootURL: URL,
        now: Date,
        uniqueID: UUID,
        fileManager: FileManager
    ) throws -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [
            .withInternetDateTime,
            .withDashSeparatorInDate,
            .withColonSeparatorInTime,
        ]
        let timestamp = formatter.string(from: now)
            .replacingOccurrences(of: ":", with: "-")
        let backupRoot = dataRootURL.appending(
            path: "legacy-json-backups",
            directoryHint: .isDirectory
        )
        let backupURL = backupRoot.appending(
            path: "\(timestamp)-\(uniqueID.uuidString)",
            directoryHint: .isDirectory
        )
        #if DEBUG
        try M3RetentionCopyRegistry.beginLegacyGeneration(at: dataRootURL, generation: backupURL, id: uniqueID)
        #endif
        try fileManager.createDirectory(
            at: backupURL,
            withIntermediateDirectories: true
        )
        for source in sources {
            try fileManager.copyItem(
                at: source,
                to: backupURL.appending(path: source.lastPathComponent)
            )
        }
        #if DEBUG
        try M3RetentionCopyRegistry.finishLegacyGeneration(at: dataRootURL, generation: backupURL, retired: false)
        #endif
        return backupURL
    }

    #if DEBUG
    /// The owned fixture invokes the SAME finite legacy-copy producer used by
    /// bootstrap. Registration follows actual creation; this cannot register an
    /// already observed generation or an arbitrary source/path as retired.
    static func backUpHistoryExampleSources(repository: CoreDataM3DataRepository,
                                           ownership: M3HistoryExampleOwnership, now: Date) throws -> URL {
        try ownership.validate()
        guard try M3RetentionCopyRegistry.load(at: ownership.root) != nil else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        return try repository.withOwnedHistoryMaintenance(ownership: ownership) { _, _ in
            let root = ownership.root
            let sources = legacySourceURLs(in: root, fileManager: .default)
            guard !sources.isEmpty else { throw M3HistoryRetentionError.unsafeEvidence }
            let generation = try backUpLegacySources(sources, dataRootURL: root, now: now,
                uniqueID: UUID(), fileManager: .default)
            try M3RetentionCopyRegistry.finishLegacyGeneration(at: root, generation: generation, retired: true)
            return generation
        }
    }
    #endif

    private static func recordAuthorityMarker(at url: URL) throws {
        let marker = AuthorityMarker(
            schemaVersion: 1,
            storeFilename: storeFilename
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(marker).write(to: url, options: .atomic)
    }

    private static func currentLegacySourcesMatchBackup(
        originalSources: [URL],
        dataRootURL: URL,
        backupURL: URL,
        fileManager: FileManager
    ) throws -> Bool {
        let currentSources = legacySourceURLs(
            in: dataRootURL,
            fileManager: fileManager
        )
        guard Set(currentSources.map(\.lastPathComponent))
            == Set(originalSources.map(\.lastPathComponent)) else {
            return false
        }
        for source in currentSources {
            let backup = backupURL.appending(path: source.lastPathComponent)
            guard try fileTree(at: source, fileManager: fileManager)
                == fileTree(at: backup, fileManager: fileManager) else {
                return false
            }
        }
        return true
    }

    private static func fileTree(
        at url: URL,
        fileManager: FileManager
    ) throws -> [String: Data] {
        let values = try url.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        ])
        guard values.isSymbolicLink != true else {
            throw M3DataBootstrapError.criticalLegacyData("backup-symlink")
        }
        if values.isRegularFile == true {
            return [".": try Data(contentsOf: url)]
        }
        guard values.isDirectory == true else {
            throw M3DataBootstrapError.criticalLegacyData("backup-entry")
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ]
        ) else { throw M3DataBootstrapError.criticalLegacyData("backup") }
        var result: [String: Data] = [:]
        for case let child as URL in enumerator {
            let childValues = try child.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ])
            guard childValues.isSymbolicLink != true else {
                throw M3DataBootstrapError.criticalLegacyData("backup-symlink")
            }
            guard childValues.isDirectory == true || childValues.isRegularFile == true else {
                throw M3DataBootstrapError.criticalLegacyData("backup-entry")
            }
            if childValues.isRegularFile == true {
                let relative = String(child.path.dropFirst(url.path.count + 1))
                result[relative] = try Data(contentsOf: child)
            }
        }
        return result
    }

    private static func removeTemporaryStore(
        at url: URL,
        fileManager: FileManager
    ) {
        for candidate in [
            url,
            URL(fileURLWithPath: url.path + "-wal"),
            URL(fileURLWithPath: url.path + "-shm"),
            URL(fileURLWithPath: url.path + "-journal"),
        ] where fileManager.fileExists(atPath: candidate.path) {
            try? fileManager.removeItem(at: candidate)
        }
    }

    private static func recordFailedAdoptionMarker(
        at url: URL,
        sessionID: UUID
    ) throws {
        let data = try JSONEncoder().encode(FailedAdoptionMarker(
            schemaVersion: 1,
            sessionID: sessionID
        ))
        try data.write(to: url, options: .atomic)
    }

    private static func quarantineFailedAdoption(
        at storeURL: URL,
        sessionID: UUID,
        fileManager: FileManager
    ) throws {
        guard fileManager.fileExists(atPath: storeURL.path) else { return }
        let failedURL = storeURL.deletingLastPathComponent().appending(
            path: "gentle-loop-v1.failed-adoption-\(sessionID.uuidString).sqlite"
        )
        try fileManager.moveItem(at: storeURL, to: failedURL)
    }

    private struct AuthorityMarker: Codable {
        let schemaVersion: Int
        let storeFilename: String
    }

    private struct FailedAdoptionMarker: Codable {
        let schemaVersion: Int
        let sessionID: UUID
    }
}

private final class M3LegacyMigrationLease {
    private var descriptor: Int32

    init(dataRootURL: URL) throws {
        let url = dataRootURL.appending(path: ".selected-day-plans-v1.lock")
        descriptor = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else {
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw M3DataBootstrapError.authorityUnavailable
        }
    }

    func unlock() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        descriptor = -1
    }

    deinit { unlock() }
}

private struct LegacyM3DataImporter {
    let dataRootURL: URL
    let now: Date
    let fallbackTimeZone: TimeZone
    let makeID: () -> UUID

    func load() throws -> M3DataSnapshot {
        let configuration = try loadConfiguration()
        let sessionResult = try loadSession()
        let timeZone = sessionResult.snapshot.flatMap {
            TimeZone(identifier: $0.timeZoneIdentifier)
        } ?? fallbackTimeZone
        let planned = try loadPlans(
            timeZone: timeZone,
            configuration: configuration.value
        )
        let planDocuments = try loadPlanDocuments(
            configuration: configuration.value
        )
        let reminders = try loadReminderDocuments(
            plans: planDocuments,
            timeZone: timeZone
        )
        let actual = try sessionResult.snapshot.map(classifyActualHistory)
            ?? ActualImportResult(snapshot: nil, intervals: [], quarantine: [])
        let onboarding = try loadOptionalOnboarding()
        let proposals = try loadPlanProposals()
        let deviceID = makeID()
        let runtime = M3RuntimeState(
            deviceID: deviceID,
            configuration: configuration.data,
            session: try actual.snapshot.map { try Self.encoder.encode($0) },
            onboarding: onboarding,
            activeExecutionID: actual.snapshot?.state.activeIntent?.id
        )
        return M3DataSnapshot(
            plannedOccurrences: planned,
            actualIntervals: actual.intervals,
            runtime: runtime,
            quarantine: sessionResult.quarantine
                + actual.quarantine + reminders.quarantine,
            planDocuments: planDocuments,
            reminderDocuments: reminders.documents,
            deviceIdentities: [M3DeviceIdentity(
                deviceID: deviceID,
                createdAt: now
            )],
            planProposals: proposals
        )
    }

    private func loadConfiguration() throws -> ConfigurationImportResult {
        let primary = dataRootURL.appending(path: "configuration-v1.json")
        let backup = dataRootURL.appending(
            path: "configuration-v1.backup.json"
        )
        guard
            FileManager.default.fileExists(atPath: primary.path)
                || FileManager.default.fileExists(atPath: backup.path)
        else {
            throw M3DataBootstrapError.criticalLegacyData("configuration")
        }
        do {
            let source = FileManager.default.fileExists(atPath: primary.path)
                ? primary : backup
            let value = try FileGentleLoopConfigurationStore
                .decodeConfiguration(from: Data(contentsOf: source))
            try value.validate()
            return ConfigurationImportResult(
                value: value,
                data: try Self.encoder.encode(value)
            )
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("configuration")
        }
    }

    private func loadSession() throws -> SessionImportResult {
        let primary = dataRootURL.appending(path: "session-v1.json")
        let backup = dataRootURL.appending(path: "session-v1.backup.json")
        guard
            FileManager.default.fileExists(atPath: primary.path)
                || FileManager.default.fileExists(atPath: backup.path)
        else {
            return SessionImportResult(
                snapshot: nil,
                data: nil,
                quarantine: []
            )
        }
        do {
            let source = FileManager.default.fileExists(atPath: primary.path)
                ? primary : backup
            let snapshot = try FileSessionSnapshotStore.decodeSnapshot(
                from: Data(contentsOf: source)
            )
            try validateCriticalSession(snapshot)
            return SessionImportResult(
                snapshot: snapshot,
                data: try Self.encoder.encode(snapshot),
                quarantine: []
            )
        } catch {
            let salvageSource = FileManager.default.fileExists(
                atPath: primary.path
            ) ? primary : backup
            return try salvageSessionHistory(at: salvageSource)
        }
    }

    private func salvageSessionHistory(
        at primary: URL
    ) throws -> SessionImportResult {
        guard FileManager.default.fileExists(atPath: primary.path) else {
            throw M3DataBootstrapError.criticalLegacyData("runtime")
        }
        let original = try Data(contentsOf: primary)
        do {
            guard var root = try JSONSerialization.jsonObject(
                with: original
            ) as? [String: Any],
            let schemaVersion = root["schemaVersion"] as? Int,
            (1...SessionSnapshot.currentSchemaVersion).contains(
                schemaVersion
            ),
            var state = root["state"] as? [String: Any]
            else {
                throw M3DataBootstrapError.criticalLegacyData("runtime")
            }
            state["completedIntents"] = []
            state["completedRoutineOccurrences"] = []
            state["completedScheduleOccurrences"] = []
            state["presenceTransitions"] = []
            root["state"] = state
            let sanitizedData = try JSONSerialization.data(
                withJSONObject: root,
                options: [.sortedKeys]
            )
            // These are still legacy file-store bytes; the repository's
            // default date codec is only used after the import boundary.
            let legacyDecoder = JSONDecoder()
            legacyDecoder.dateDecodingStrategy = .millisecondsSince1970
            let snapshot = try legacyDecoder.decode(
                SessionSnapshot.self,
                from: sanitizedData
            ).migratedToCurrentSchema()
            try FileSessionSnapshotStore.validate(snapshot)
            try validateCriticalSession(snapshot)
            let quarantine = M3QuarantineRecord(
                id: makeID(),
                sourceName: primary.lastPathComponent,
                reason: "Malformed noncritical completed history",
                payload: original
            )
            return SessionImportResult(
                snapshot: snapshot,
                data: try Self.encoder.encode(snapshot),
                quarantine: [quarantine]
            )
        } catch let error as M3DataBootstrapError {
            throw error
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("runtime")
        }
    }

    private func validateCriticalSession(
        _ snapshot: SessionSnapshot
    ) throws {
        guard
            snapshot.schemaVersion == SessionSnapshot.currentSchemaVersion,
            snapshot.lastDurableObservation.wallTime.timeIntervalSince1970
                .isFinite,
            snapshot.lastDurableObservation.continuousTime.seconds.isFinite,
            snapshot.greatestTrustedWallTime.timeIntervalSince1970.isFinite,
            snapshot.lastDurableObservation.wallTime
                <= snapshot.greatestTrustedWallTime,
            TimeZone(identifier: snapshot.timeZoneIdentifier) != nil
        else {
            throw M3DataBootstrapError.criticalLegacyData("runtime")
        }
        if let active = snapshot.state.activeIntent {
            guard
                active.startedAt.timeIntervalSince1970.isFinite,
                active.clockAnchor.plannedDuration.isFinite,
                active.clockAnchor.plannedDuration > 0
            else {
                throw M3DataBootstrapError.criticalLegacyData("runtime")
            }
            if let scheduleID = active.scheduleOccurrenceID {
                guard snapshot.state.activeScheduleOccurrence?.id == scheduleID
                else {
                    throw M3DataBootstrapError.criticalLegacyData(
                        "runtime-linkage"
                    )
                }
            }
            if let routineID = active.routineOccurrenceID {
                guard snapshot.state.activeRoutineRest?.id == routineID else {
                    throw M3DataBootstrapError.criticalLegacyData(
                        "runtime-linkage"
                    )
                }
            }
        }
    }

    private func loadPlans(
        timeZone: TimeZone,
        configuration: GentleLoopConfiguration
    ) throws -> [M3PlannedOccurrence] {
        let root = dataRootURL.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        guard FileManager.default.fileExists(atPath: root.path) else {
            return []
        }
        do {
            let urls = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            )
            let dates = Set(urls.compactMap(Self.planDate))
            return try dates.sorted(by: { $0.storageKey < $1.storageKey })
                .flatMap { date -> [M3PlannedOccurrence] in
                    let plan = try Self.loadEffectivePlan(for: date, at: root)
                    // Wall-time-only legacy files cannot certify the UTC rows
                    // associated with evidence from a different authority.
                    guard plan.resolutionEvidence == nil else {
                        throw M3DataBootstrapError.criticalLegacyData("plan-resolution-context")
                    }
                    try plan.validate(within: try Self.workday(
                        for: date,
                        configuration: configuration
                    ))
                    return try plan.blocks.map { block in
                        let startsAt = try Self.instant(
                            date: date,
                            minute: block.startMinute,
                            timeZone: timeZone
                        )
                        let endsAt = try Self.instant(
                            date: date,
                            minute: block.endMinute,
                            timeZone: timeZone
                        )
                        return M3PlannedOccurrence(
                            occurrenceID: block.id,
                            dateKey: date.storageKey,
                            planRevision: plan.revision,
                            kind: block.kind == .focus ? .focus : .rest,
                            startsAt: startsAt,
                            endsAt: endsAt,
                            anchorTimeZoneIdentifier: timeZone.identifier
                        )
                    }
                }
        } catch let error as M3DataBootstrapError {
            throw error
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("plan")
        }
    }

    private func loadPlanDocuments(
        configuration: GentleLoopConfiguration
    ) throws -> [M3PlanDocument] {
        let root = dataRootURL.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
        guard FileManager.default.fileExists(atPath: root.path) else {
            return []
        }
        do {
            let entries = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey]
            )
            for entry in entries where Self.planDate(from: entry) == nil {
                let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
                guard values.isDirectory == true && entry.lastPathComponent == "proposals-v1" else {
                    throw M3DataBootstrapError.criticalLegacyData("plan-manifest")
                }
            }
            let dates = Set(entries.compactMap(Self.planDate))
            return try dates.sorted { $0.storageKey < $1.storageKey }.map { date in
                let plan = try Self.loadEffectivePlan(for: date, at: root)
                try plan.validate(within: try Self.workday(
                    for: date,
                    configuration: configuration
                ))
                return M3PlanDocument(
                    dateKey: date.storageKey,
                    payload: try Self.encoder.encode(plan)
                )
            }
        } catch let error as M3DataBootstrapError {
            throw error
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("plan")
        }
    }

    private func loadReminderDocuments(
        plans: [M3PlanDocument],
        timeZone: TimeZone
    ) throws -> ReminderImportResult {
        let root = dataRootURL.appending(
            path: "selected-day-reminder-occurrences-v1",
            directoryHint: .isDirectory
        )
        guard FileManager.default.fileExists(atPath: root.path) else {
            return ReminderImportResult(documents: [], quarantine: [])
        }
        do {
            let entries = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            )
            let prefix = "reminder-occurrences-"
            let suffix = ".json"
            let plansByDate = Dictionary(uniqueKeysWithValues: try plans.map {
                ($0.dateKey, try Self.decoder.decode(
                    SelectedDayPlan.self,
                    from: $0.payload
                ))
            })
            var documents: [M3ReminderDocument] = []
            var quarantine: [M3QuarantineRecord] = []
            for entry in entries {
                let name = entry.lastPathComponent
                guard name.hasPrefix(prefix), name.hasSuffix(suffix),
                      let date = SelectedDayPlanDate(iso8601Date: String(
                        name.dropFirst(prefix.count).dropLast(suffix.count)
                      )) else {
                    throw M3DataBootstrapError.criticalLegacyData("reminder-manifest")
                }
                let values = try FileSelectedDayPlanReminderOccurrenceStore(
                    rootURL: root
                ).load(for: date)
                guard let plan = plansByDate[date.storageKey] else {
                    throw M3DataBootstrapError.criticalLegacyData(
                        "reminder-linkage"
                    )
                }
                var valid: [SelectedDayPlanReminderOccurrence] = []
                for value in values {
                    do {
                        _ = try SelectedDayPlanReminderRuntime(
                            plan: plan,
                            occurrence: value
                        )
                        valid.append(value)
                    } catch {
                        let dayEnd = try Self.instant(
                            date: date,
                            minute: 1_440,
                            timeZone: timeZone
                        )
                        guard dayEnd <= now else {
                            throw M3DataBootstrapError.criticalLegacyData(
                                "reminder-linkage"
                            )
                        }
                        quarantine.append(M3QuarantineRecord(
                            id: makeID(),
                            sourceName: name,
                            reason: "Expired reminder reference is invalid",
                            payload: try Self.encoder.encode(value)
                        ))
                    }
                }
                if !valid.isEmpty {
                    documents.append(M3ReminderDocument(
                        dateKey: date.storageKey,
                        payload: try Self.encoder.encode(valid)
                    ))
                }
            }
            return ReminderImportResult(
                documents: documents.sorted { $0.dateKey < $1.dateKey },
                quarantine: quarantine
            )
        } catch let error as M3DataBootstrapError {
            throw error
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("reminder-ledger")
        }
    }

    private func loadOptionalOnboarding() throws -> Data? {
        let primary = dataRootURL.appending(path: "onboarding-v1.json")
        let backup = dataRootURL.appending(path: "onboarding-v1.backup.json")
        guard
            FileManager.default.fileExists(atPath: primary.path)
                || FileManager.default.fileExists(atPath: backup.path)
        else {
            return nil
        }
        do {
            let source = FileManager.default.fileExists(atPath: primary.path)
                ? primary : backup
            let progress = try FileOnboardingProgressStore.decodeProgress(
                from: Data(contentsOf: source)
            )
            try progress.validate()
            return try Self.encoder.encode(progress)
        } catch {
            // Onboarding is recoverable from configuration and is not part of
            // the current-plan/active-runtime critical migration set.
            return nil
        }
    }

    private func loadPlanProposals() throws -> [M3PlanProposalDocument] {
        let root = dataRootURL.appending(
            path: "selected-day-plans-v1/proposals-v1",
            directoryHint: .isDirectory
        )
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        do {
            return try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil
            ).map { url in
                let name = url.lastPathComponent
                let prefix = "proposal-"
                let suffix = ".json"
                guard name.hasPrefix(prefix), name.hasSuffix(suffix),
                      let id = UUID(uuidString: String(
                        name.dropFirst(prefix.count).dropLast(suffix.count)
                      )) else {
                    throw M3DataBootstrapError.criticalLegacyData(
                        "proposal-manifest"
                    )
                }
                return M3PlanProposalDocument(
                    proposalID: id,
                    payload: try Data(contentsOf: url)
                )
            }.sorted { $0.proposalID.uuidString < $1.proposalID.uuidString }
        } catch let error as M3DataBootstrapError {
            throw error
        } catch {
            throw M3DataBootstrapError.criticalLegacyData("proposal")
        }
    }

    private func classifyActualHistory(
        from snapshot: SessionSnapshot
    ) throws -> ActualImportResult {
        var validCompleted: [CompletedIntent] = []
        var intervals: [M3ActualInterval] = []
        var quarantine: [M3QuarantineRecord] = []
        var ids = Set<UUID>()
        var lastEnd: Date?
        for completed in snapshot.state.completedIntents.sorted(by: {
            $0.intent.startedAt < $1.intent.startedAt
        }) {
            let interval = M3ActualInterval(
                executionID: completed.intent.id,
                kind: completed.intent.kind == .focus ? .focus : .rest,
                startedAt: completed.intent.startedAt,
                endedAt: completed.endedAt,
                plannedOccurrenceID: nil,
                provenanceKind: provenanceKind(for: completed.intent),
                provenancePayload: try provenancePayload(for: completed.intent),
                reasonCode: "compatibilitySession"
            )
            if completed.endedAt <= completed.intent.startedAt
                || ids.contains(interval.executionID)
                || (lastEnd.map { interval.startedAt < $0 } ?? false) {
                quarantine.append(M3QuarantineRecord(
                    id: makeID(),
                    sourceName: "session-v1.json",
                    reason: "Malformed noncritical completed history",
                    payload: try Self.encoder.encode(completed)
                ))
                continue
            }
            ids.insert(interval.executionID)
            lastEnd = completed.endedAt
            validCompleted.append(completed)
            intervals.append(interval)
        }
        let active = try snapshot.state.activeIntent.map { intent in
            M3ActualInterval(
                executionID: intent.id,
                kind: intent.kind == .focus ? .focus : .rest,
                startedAt: intent.startedAt,
                endedAt: nil,
                plannedOccurrenceID: nil,
                provenanceKind: provenanceKind(for: intent),
                provenancePayload: try provenancePayload(for: intent),
                reasonCode: "compatibilitySession"
            )
        }
        if let active {
            guard !ids.contains(active.executionID),
                  lastEnd.map({ active.startedAt >= $0 }) ?? true else {
                throw M3DataBootstrapError.criticalLegacyData(
                    "runtime-linkage"
                )
            }
            intervals.append(active)
        }
        var state = snapshot.state
        state.completedIntents = validCompleted
        let sanitized = SessionSnapshot(
            state: state,
            lastDurableObservation: snapshot.lastDurableObservation,
            greatestTrustedWallTime: snapshot.greatestTrustedWallTime,
            processLifecycle: snapshot.processLifecycle,
            timeZoneIdentifier: snapshot.timeZoneIdentifier
        )
        try FileSessionSnapshotStore.validate(sanitized)
        return ActualImportResult(
            snapshot: sanitized,
            intervals: intervals,
            quarantine: quarantine
        )
    }

    private func provenanceKind(for intent: Intent) -> M3ActualProvenanceKind {
        if intent.scheduleOccurrenceID != nil { return .schedule }
        if intent.routineOccurrenceID != nil { return .routine }
        return .manual
    }

    private func provenancePayload(for intent: Intent) throws -> Data? {
        if let schedule = intent.scheduleOccurrenceID {
            return try Self.encoder.encode(schedule)
        }
        if let routine = intent.routineOccurrenceID {
            return try Self.encoder.encode(routine)
        }
        return nil
    }

    private static func planDate(from url: URL) -> SelectedDayPlanDate? {
        let name = url.lastPathComponent
        let suffix: String
        if name.hasSuffix(".backup.json") {
            suffix = ".backup.json"
        } else if name.hasSuffix(".json") {
            suffix = ".json"
        } else {
            return nil
        }
        let prefix = "selected-day-"
        guard name.hasPrefix(prefix) else { return nil }
        return SelectedDayPlanDate(
            iso8601Date: String(
                name.dropFirst(prefix.count).dropLast(suffix.count)
            )
        )
    }

    private static func loadEffectivePlan(
        for date: SelectedDayPlanDate,
        at root: URL
    ) throws -> SelectedDayPlan {
        let primary = root.appending(
            path: "selected-day-\(date.storageKey).json"
        )
        let backup = root.appending(
            path: "selected-day-\(date.storageKey).backup.json"
        )
        let source = FileManager.default.fileExists(atPath: primary.path)
            ? primary : backup
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw M3DataBootstrapError.criticalLegacyData("plan")
        }
        return try FileSelectedDayPlanStore.decodePlan(
            from: Data(contentsOf: source),
            expectedDate: date
        )
    }

    private static func workday(
        for date: SelectedDayPlanDate,
        configuration: GentleLoopConfiguration
    ) throws -> SelectedDayPlanWorkday {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let concrete = calendar.date(from: DateComponents(
            timeZone: calendar.timeZone,
            year: date.year,
            month: date.month,
            day: date.day
        )), let weekday = Weekday(rawValue: calendar.component(
            .weekday,
            from: concrete
        )), let rule = configuration.workdayRules.first(where: {
            $0.weekday == weekday
        }) else {
            throw M3DataBootstrapError.criticalLegacyData("plan-boundary")
        }
        return SelectedDayPlanWorkday(rule: rule)
    }

    private static func instant(
        date: SelectedDayPlanDate,
        minute: Int,
        timeZone: TimeZone
    ) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard (0...1_440).contains(minute) else {
            throw M3DataBootstrapError.criticalLegacyData("plan-boundary")
        }
        if minute == 1_440 {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let source = utc.date(from: DateComponents(
                timeZone: utc.timeZone, year: date.year,
                month: date.month, day: date.day
            )), let next = utc.date(byAdding: .day, value: 1, to: source) else {
                throw M3DataBootstrapError.criticalLegacyData("plan-boundary")
            }
            let expected = utc.dateComponents([.year, .month, .day], from: next)
            guard let instant = calendar.date(from: DateComponents(
                timeZone: timeZone, year: expected.year,
                month: expected.month, day: expected.day,
                hour: 0, minute: 0
            )) else { throw M3DataBootstrapError.criticalLegacyData("plan-boundary") }
            let roundTrip = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute], from: instant
            )
            guard roundTrip.year == expected.year,
                  roundTrip.month == expected.month,
                  roundTrip.day == expected.day,
                  roundTrip.hour == 0, roundTrip.minute == 0 else {
                throw M3DataBootstrapError.criticalLegacyData("plan-boundary")
            }
            return instant
        }
        let requested = DateComponents(
            timeZone: timeZone, year: date.year, month: date.month,
            day: date.day, hour: minute / 60, minute: minute % 60
        )
        guard let instant = calendar.date(from: requested) else {
            throw M3DataBootstrapError.criticalLegacyData("plan-boundary")
        }
        let roundTrip = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute], from: instant
        )
        guard roundTrip.year == date.year, roundTrip.month == date.month,
              roundTrip.day == date.day, roundTrip.hour == minute / 60,
              roundTrip.minute == minute % 60 else {
            throw M3DataBootstrapError.criticalLegacyData("plan-boundary")
        }
        return instant
    }

    private struct SessionImportResult {
        let snapshot: SessionSnapshot?
        let data: Data?
        let quarantine: [M3QuarantineRecord]
    }

    private struct ConfigurationImportResult {
        let value: GentleLoopConfiguration
        let data: Data
    }

    private struct ActualImportResult {
        let snapshot: SessionSnapshot?
        let intervals: [M3ActualInterval]
        let quarantine: [M3QuarantineRecord]
    }

    private struct ReminderImportResult {
        let documents: [M3ReminderDocument]
        let quarantine: [M3QuarantineRecord]
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private static let decoder = JSONDecoder()
}
