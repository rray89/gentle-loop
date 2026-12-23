#if DEBUG
import Foundation

/// A versioned Lab-only envelope, leaving the production repository contract
/// untouched. Scenarios capture every field currently offered by that contract.
struct TemporalLabSnapshot: Codable {
    let plannedOccurrences: [M3PlannedOccurrence]
    let actualIntervals: [M3ActualInterval]
    let runtime: M3RuntimeState?
    let quarantine: [M3QuarantineRecord]
    let planDocuments: [M3PlanDocument]
    let reminderDocuments: [M3ReminderDocument]
    let actionReceipts: [M3ActionReceipt]
    let lifecycleIntervals: [M3LifecycleInterval]
    let actionEvents: [M3ActionEvent]
    let deviceIdentities: [M3DeviceIdentity]
    let retentionState: M3RetentionState?
    let planProposals: [M3PlanProposalDocument]

    init(_ snapshot: M3DataSnapshot) {
        plannedOccurrences = snapshot.plannedOccurrences
        actualIntervals = snapshot.actualIntervals
        runtime = snapshot.runtime
        quarantine = snapshot.quarantine
        planDocuments = snapshot.planDocuments
        reminderDocuments = snapshot.reminderDocuments
        actionReceipts = snapshot.actionReceipts
        lifecycleIntervals = snapshot.lifecycleIntervals
        actionEvents = snapshot.actionEvents
        deviceIdentities = snapshot.deviceIdentities
        retentionState = snapshot.retentionState
        planProposals = snapshot.planProposals
    }

    var value: M3DataSnapshot {
        M3DataSnapshot(
            plannedOccurrences: plannedOccurrences, actualIntervals: actualIntervals,
            runtime: runtime, quarantine: quarantine, planDocuments: planDocuments,
            reminderDocuments: reminderDocuments, actionReceipts: actionReceipts,
            lifecycleIntervals: lifecycleIntervals, actionEvents: actionEvents,
            deviceIdentities: deviceIdentities, retentionState: retentionState,
            planProposals: planProposals
        )
    }
}

public struct TemporalLabScenario: Identifiable, Codable {
    public let id: UUID
    public let name: String
    let clock: TemporalLabClock.State
    let snapshot: TemporalLabSnapshot
}

struct TemporalLabArchive: Codable {
    var version = 1
    let identity: UUID
    var scenarios: [TemporalLabScenario] = []
}

enum TemporalLabStorageError: Error {
    case unsafeRoot, unsupportedArchive, invalidScenarioName, missingScenario
}

/// Normal Debug launch uses a sibling Application Support directory, never
/// LiveDataStoreRoot. Test injection is limited to the existing safe temp seam.
struct TemporalLabStorage {
    let root: URL

    static func defaultRoot() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory,
                                    in: .userDomainMask,
                                    appropriateFor: nil, create: false)
            .appending(path: GentleLoopDataEdition.current.labFolderName("GentleLoopTemporalLab"),
                       directoryHint: .isDirectory)
    }

    init(root: URL) throws {
        let normalized = root.standardizedFileURL
        guard normalized == (try Self.defaultRoot()).standardizedFileURL
                || FixtureStoreRoot.isSafe(normalized) else {
            throw TemporalLabStorageError.unsafeRoot
        }
        // Reject symlinks in the entire Lab subtree, including files that a
        // repository or atomic scenario write would otherwise follow.
        guard normalized.resolvingSymlinksInPath().path
                == normalized.path else {
            throw TemporalLabStorageError.unsafeRoot
        }
        self.root = normalized
        try FileManager.default.createDirectory(at: normalized,
                                               withIntermediateDirectories: true)
        try validateFiles()
    }

    var repositoryURL: URL { root.appending(path: "lab-v1.sqlite") }
    private var archiveURL: URL { root.appending(path: "scenarios-v1.json") }

    func validateFiles() throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]
        )
        guard try files.allSatisfy({
            try $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
        }) else { throw TemporalLabStorageError.unsafeRoot }
    }

    func loadArchive() throws -> TemporalLabArchive? {
        try validateFiles()
        guard FileManager.default.fileExists(atPath: archiveURL.path) else { return nil }
        let archive = try JSONDecoder().decode(
            TemporalLabArchive.self, from: Data(contentsOf: archiveURL)
        )
        guard archive.version == 1 else { throw TemporalLabStorageError.unsupportedArchive }
        return archive
    }

    func saveArchive(_ archive: TemporalLabArchive) throws {
        try validateFiles()
        try JSONEncoder().encode(archive).write(to: archiveURL, options: .atomic)
    }
}
#endif
