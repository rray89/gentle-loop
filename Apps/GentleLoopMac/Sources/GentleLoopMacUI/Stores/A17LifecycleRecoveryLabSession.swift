#if DEBUG
import Foundation
import Observation

import GentleLoopCore

enum A17LifecycleRecoveryLabSessionError: Error, Equatable {
    case invalidSelectionMetadata
    case selectionCommitFailedForTesting
    case priorSelectionRestoreFailed
}

private enum A17LifecycleRecoveryLabExampleLocation: Codable, Equatable {
    case legacy
    case example(UUID)
}

private struct A17LifecycleRecoveryLabSelection: Codable {
    static let currentVersion = 1

    let version: Int
    let location: A17LifecycleRecoveryLabExampleLocation
}

@MainActor @Observable
final class A17LifecycleRecoveryLabSession {
    let clock: TemporalLabClock
    private(set) var storePath: String
    private(set) var snapshot: M3DataSnapshot
    private(set) var status = "Opening the isolated A17 Core Data example."
    private(set) var lastReceipt: A17LifecycleRecoveryReceipt?
    private(set) var isBusy = false

    @ObservationIgnored private var repository: CoreDataM3DataRepository
    @ObservationIgnored private var storeURL: URL
    @ObservationIgnored private let rootURL: URL
    @ObservationIgnored private var selectedLocation: A17LifecycleRecoveryLabExampleLocation
    @ObservationIgnored private var _failNextSelectionCommitForTesting = false

    var currentTime: Date {
        get { clock.read().wallTime }
        set { clock.jump(toMinutePrecision: newValue) }
    }

    private init(
        storeURL: URL,
        rootURL: URL,
        selectedLocation: A17LifecycleRecoveryLabExampleLocation,
        repository: CoreDataM3DataRepository,
        snapshot: M3DataSnapshot,
        clock: TemporalLabClock
    ) {
        self.storeURL = storeURL
        self.rootURL = rootURL
        self.selectedLocation = selectedLocation
        self.repository = repository
        self.snapshot = snapshot
        self.clock = clock
        storePath = storeURL.path
    }

    static func open() throws -> A17LifecycleRecoveryLabSession {
        try open(in: defaultRootURL())
    }

    /// Test-only root injection; production callers always use the fixed
    /// Application Support namespace and selection metadata stores no URL.
    static func openForTesting(in rootURL: URL) throws -> A17LifecycleRecoveryLabSession {
        try open(in: rootURL)
    }

    private static func open(in rootURL: URL) throws -> A17LifecycleRecoveryLabSession {
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )

        let fileManager = FileManager.default
        let selectionURL = selectionFileURL(in: rootURL)
        if fileManager.fileExists(atPath: selectionURL.path) {
            let selection = try decodeSelection(from: selectionURL)
            return try openSelectedExample(
                selection.location,
                in: rootURL
            )
        }

        let legacyURL = storeURL(for: .legacy, in: rootURL)
        if fileManager.fileExists(atPath: legacyURL.path) {
            let repository = try CoreDataM3DataRepository.open(storeURL: legacyURL)
            do {
                let snapshot = try repository.loadSnapshot()
                if snapshot.runtime == nil,
                   snapshot.actualIntervals.isEmpty,
                   snapshot.plannedOccurrences.isEmpty,
                   snapshot.actionEvents.isEmpty,
                   snapshot.actionReceipts.isEmpty {
                    try repository.shutdown()
                    return try createAndSelectNewExample(in: rootURL)
                }
                try validateSelectedSnapshot(snapshot, location: .legacy)
                try repository.validate()
                try persistSelection(.legacy, in: rootURL)
                return makeSession(
                    storeURL: legacyURL,
                    rootURL: rootURL,
                    selectedLocation: .legacy,
                    repository: repository,
                    snapshot: snapshot,
                    startTime: nextSyntheticTime(after: snapshot),
                    status: "Reopened the existing A17-owned example. No recovery was applied yet."
                )
            } catch {
                try? repository.shutdown()
                throw error
            }
        }

        return try createAndSelectNewExample(in: rootURL)
    }

    func createNewExample() throws {
        try withBusyState {
            let oldURL = storeURL
            let oldLocation = selectedLocation
            var candidateRepository: CoreDataM3DataRepository?
            var candidateDirectory: URL?
            do {
                let candidate = try Self.prepareNewExample(in: rootURL)
                candidateRepository = candidate.repository
                candidateDirectory = candidate.directoryURL

                try repository.shutdown()
                do {
                    try Self.persistSelection(candidate.location, in: rootURL) {
                        if _failNextSelectionCommitForTesting {
                            _failNextSelectionCommitForTesting = false
                            throw A17LifecycleRecoveryLabSessionError.selectionCommitFailedForTesting
                        }
                    }
                } catch {
                    try? candidate.repository.shutdown()
                    candidateRepository = nil
                    try? FileManager.default.removeItem(at: candidate.directoryURL)
                    candidateDirectory = nil

                    do {
                        repository = try CoreDataM3DataRepository.open(storeURL: oldURL)
                        snapshot = try repository.loadSnapshot()
                        try Self.validateSelectedSnapshot(snapshot, location: oldLocation)
                    } catch {
                        throw A17LifecycleRecoveryLabSessionError.priorSelectionRestoreFailed
                    }
                    throw error
                }

                repository = candidate.repository
                candidateRepository = nil
                storeURL = candidate.storeURL
                storePath = candidate.storeURL.path
                selectedLocation = candidate.location
                snapshot = candidate.snapshot
                clock.jump(to: A17LifecycleRecoveryLabScenario.initialTime)
                lastReceipt = nil
                status = "A new synthetic Focus example is checkpointed at \(Self.timestamp(A17LifecycleRecoveryLabScenario.initialTime)). Previous examples remain saved."
            } catch {
                if let candidateRepository { try? candidateRepository.shutdown() }
                if let candidateDirectory { try? FileManager.default.removeItem(at: candidateDirectory) }
                throw error
            }
        }
    }

    func failNextSelectionCommitForTesting() {
        _failNextSelectionCommitForTesting = true
    }

    func shutdownForTesting() throws {
        try repository.shutdown()
    }

    func recordRunningCheckpoint() throws {
        try withBusyState {
            let command = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                from: snapshot,
                at: currentTime,
                state: .running
            )
            _ = try repository.recordEvidence(command)
            snapshot = try repository.loadSnapshot()
            lastReceipt = nil
            status = "Running marker and last-valid checkpoint committed at \(Self.timestamp(currentTime))."
        }
    }

    func recordCleanBoundary(_ state: A17LifecycleMarker.State) throws {
        guard state != .running else { return try recordRunningCheckpoint() }
        try withBusyState {
            let command = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                from: snapshot,
                at: currentTime,
                state: state
            )
            _ = try repository.recordEvidence(command)
            snapshot = try repository.loadSnapshot()
            lastReceipt = nil
            status = "\(state.label) marker committed at \(Self.timestamp(currentTime)); the active Actual was closed in the same transaction."
        }
    }

    func writeMalformedMarker() throws {
        try recordMarkerBytes(Data([0x7B, 0x00, 0xFF, 0x7D]))
        status = "Malformed marker bytes were committed unchanged. The last-valid checkpoint was left untouched."
    }

    func removeMarker() throws {
        try recordMarkerBytes(nil)
        status = "A missing marker was recorded without changing the last-valid checkpoint."
    }

    func reopenAndRecover() throws {
        try withBusyState {
            try repository.shutdown()
            repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
            snapshot = try repository.loadSnapshot()
            let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
                from: snapshot,
                now: currentTime
            )
            let receipt = try repository.applyRecovery(command)
            snapshot = try repository.loadSnapshot()
            lastReceipt = receipt
            let unknownCount = receipt.plan.gapSegments.filter { $0.classification == .unknown }.count
            let unavailableCount = receipt.plan.gapSegments.filter { $0.classification == .unavailable }.count
            status = "Recovery committed atomically: \(unknownCount) Unknown segment(s), \(unavailableCount) Unavailable segment(s); current state \(Self.targetLabel(receipt.plan.currentTarget)). No missed plan or notification was replayed."
        }
    }

    func reopenWithoutRecovering() throws {
        try withBusyState {
            try repository.shutdown()
            repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
            snapshot = try repository.loadSnapshot()
            lastReceipt = nil
            status = "Store reopened without recovery. Running evidence remains in the database until you choose Reopen & Recover."
        }
    }

    private func recordMarkerBytes(_ bytes: Data?) throws {
        try withBusyState {
            let command = try A17LifecycleRecoveryLabScenario.makeMarkerBytesCommand(
                from: snapshot,
                at: currentTime,
                bytes: bytes
            )
            _ = try repository.recordEvidence(command)
            snapshot = try repository.loadSnapshot()
            lastReceipt = nil
        }
    }

    private func withBusyState(_ body: () throws -> Void) throws {
        guard !isBusy else { throw A17LifecycleRecoveryStoreError.recoveryBlocked }
        isBusy = true
        defer { isBusy = false }
        try body()
    }

    private static func defaultRootURL() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        .appending(path: GentleLoopDataEdition.current.labFolderName("GentleLoopA17LifecycleLab"),
                   directoryHint: .isDirectory)
    }

    private static func selectionFileURL(in rootURL: URL) -> URL {
        rootURL.appending(path: "selected-example-v1.json")
    }

    private static func storeURL(
        for location: A17LifecycleRecoveryLabExampleLocation,
        in rootURL: URL
    ) -> URL {
        switch location {
        case .legacy:
            rootURL.appending(path: "a17-lifecycle-v1.sqlite")
        case let .example(id):
            rootURL
                .appending(path: "Examples", directoryHint: .isDirectory)
                .appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory)
                .appending(path: "a17-lifecycle-v1.sqlite")
        }
    }

    private static func decodeSelection(from url: URL) throws -> A17LifecycleRecoveryLabSelection {
        let data = try Data(contentsOf: url)
        let selection = try JSONDecoder().decode(A17LifecycleRecoveryLabSelection.self, from: data)
        guard selection.version == A17LifecycleRecoveryLabSelection.currentVersion else {
            throw A17LifecycleRecoveryLabSessionError.invalidSelectionMetadata
        }
        return selection
    }

    private static func persistSelection(
        _ location: A17LifecycleRecoveryLabExampleLocation,
        in rootURL: URL,
        beforeWrite: () throws -> Void = {}
    ) throws {
        try beforeWrite()
        let selection = A17LifecycleRecoveryLabSelection(
            version: A17LifecycleRecoveryLabSelection.currentVersion,
            location: location
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(selection).write(
            to: selectionFileURL(in: rootURL),
            options: .atomic
        )
    }

    private static func openSelectedExample(
        _ location: A17LifecycleRecoveryLabExampleLocation,
        in rootURL: URL
    ) throws -> A17LifecycleRecoveryLabSession {
        let storeURL = storeURL(for: location, in: rootURL)
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            throw A17LifecycleRecoveryLabSessionError.invalidSelectionMetadata
        }
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        do {
            let snapshot = try repository.loadSnapshot()
            try validateSelectedSnapshot(snapshot, location: location)
            try repository.validate()
            return makeSession(
                storeURL: storeURL,
                rootURL: rootURL,
                selectedLocation: location,
                repository: repository,
                snapshot: snapshot,
                startTime: nextSyntheticTime(after: snapshot),
                status: "Reopened the selected A17-owned example. No recovery was applied yet."
            )
        } catch {
            try? repository.shutdown()
            throw error
        }
    }

    private static func createAndSelectNewExample(
        in rootURL: URL
    ) throws -> A17LifecycleRecoveryLabSession {
        let candidate = try prepareNewExample(in: rootURL)
        do {
            try persistSelection(candidate.location, in: rootURL)
            return makeSession(
                storeURL: candidate.storeURL,
                rootURL: rootURL,
                selectedLocation: candidate.location,
                repository: candidate.repository,
                snapshot: candidate.snapshot,
                startTime: A17LifecycleRecoveryLabScenario.initialTime,
                status: "A fresh synthetic Focus run is checkpointed at \(timestamp(A17LifecycleRecoveryLabScenario.initialTime)). Advance the UTC clock, then test a clean or unclean reopen."
            )
        } catch {
            try? candidate.repository.shutdown()
            try? FileManager.default.removeItem(at: candidate.directoryURL)
            throw error
        }
    }

    private static func prepareNewExample(
        in rootURL: URL
    ) throws -> (
        location: A17LifecycleRecoveryLabExampleLocation,
        storeURL: URL,
        directoryURL: URL,
        repository: CoreDataM3DataRepository,
        snapshot: M3DataSnapshot
    ) {
        let examplesURL = rootURL.appending(path: "Examples", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: examplesURL,
            withIntermediateDirectories: true
        )

        var id = UUID()
        var directoryURL = examplesURL.appending(
            path: id.uuidString.lowercased(),
            directoryHint: .isDirectory
        )
        while FileManager.default.fileExists(atPath: directoryURL.path) {
            id = UUID()
            directoryURL = examplesURL.appending(
                path: id.uuidString.lowercased(),
                directoryHint: .isDirectory
            )
        }
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: false
        )

        let location = A17LifecycleRecoveryLabExampleLocation.example(id)
        let storeURL = storeURL(for: location, in: rootURL)
        let repository: CoreDataM3DataRepository
        do {
            repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        } catch {
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }
        do {
            let blank = try repository.loadSnapshot()
            guard blank.runtime == nil,
                  blank.actualIntervals.isEmpty,
                  blank.plannedOccurrences.isEmpty,
                  blank.actionEvents.isEmpty,
                  blank.actionReceipts.isEmpty else {
                throw A17LifecycleRecoveryStoreError.recoveryBlocked
            }
            try repository.install(try A17LifecycleRecoveryLabScenario.makeSeedSnapshot(
                identity: id,
                scenarioID: id
            ))
            var snapshot = try repository.loadSnapshot()
            let checkpoint = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                from: snapshot,
                at: A17LifecycleRecoveryLabScenario.initialTime,
                state: .running
            )
            _ = try repository.recordEvidence(checkpoint)
            snapshot = try repository.loadSnapshot()
            try validateSelectedSnapshot(snapshot, location: location)
            try repository.validate()
            return (location, storeURL, directoryURL, repository, snapshot)
        } catch {
            try? repository.shutdown()
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }
    }

    private static func validateSelectedSnapshot(
        _ snapshot: M3DataSnapshot,
        location: A17LifecycleRecoveryLabExampleLocation
    ) throws {
        guard let runtime = snapshot.runtime,
              let originEvent = snapshot.actionEvents.first(where: {
                  $0.kind == A17LifecycleEventKind.labOrigin
              }),
              let payload = originEvent.payload,
              let origin = try? JSONDecoder().decode(A17LifecycleLabOrigin.self, from: payload),
              origin.version == A17LifecycleLabOrigin.currentVersion,
              origin.originID == originEvent.eventID,
              origin.deviceID == runtime.deviceID else {
            throw A17LifecycleRecoveryStoreError.recoveryBlocked
        }
        if case let .example(id) = location, origin.scenarioID != id {
            throw A17LifecycleRecoveryLabSessionError.invalidSelectionMetadata
        }
    }

    private static func makeSession(
        storeURL: URL,
        rootURL: URL,
        selectedLocation: A17LifecycleRecoveryLabExampleLocation,
        repository: CoreDataM3DataRepository,
        snapshot: M3DataSnapshot,
        startTime: Date,
        status: String
    ) -> A17LifecycleRecoveryLabSession {
        let clockSource = A17LabFixedClockSource(at: startTime)
        let clock = TemporalLabClock(source: clockSource.read)
        clock.jump(to: startTime)
        let session = A17LifecycleRecoveryLabSession(
            storeURL: storeURL,
            rootURL: rootURL,
            selectedLocation: selectedLocation,
            repository: repository,
            snapshot: snapshot,
            clock: clock
        )
        session.status = status
        return session
    }

    private static func nextSyntheticTime(after snapshot: M3DataSnapshot) -> Date {
        let latest = snapshot.actionEvents
            .filter { $0.kind.hasPrefix("a17.lifecycle.") }
            .map(\.occurredAt)
            .max()
            ?? A17LifecycleRecoveryLabScenario.initialTime
        return max(A17LifecycleRecoveryLabScenario.initialTime, latest.addingTimeInterval(5 * 60))
    }

    private static func targetLabel(_ target: A17CurrentTarget) -> String {
        switch target {
        case .focus: "Focus"
        case .rest: "On-screen Rest"
        case .idle: "Idle"
        case .none(.knownAway): "Away"
        case .none(.outsideWorkday): "Not tracked"
        case .none(.noUsableCheckpoint): "Unavailable"
        }
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)!
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

@MainActor
private final class A17LabFixedClockSource {
    private var reading: ClockReading

    init(at date: Date) {
        reading = ClockReading(
            wallTime: date,
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        )
    }

    func read() -> ClockReading { reading }
}

private extension A17LifecycleMarker.State {
    var label: String {
        switch self {
        case .running: "Running"
        case .cleanExit: "Clean Exit"
        case .logout: "Logout"
        case .knownShutdown: "Known Shutdown"
        }
    }
}
#endif
