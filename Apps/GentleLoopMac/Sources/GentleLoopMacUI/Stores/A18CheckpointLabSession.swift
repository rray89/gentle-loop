#if DEBUG
import Foundation
import Observation
import GentleLoopCore

/// A lazy, independent synthetic caller. It never resolves a live or shared
/// Lab root. Closing detaches the store and preserves the example's evidence.
@MainActor @Observable
final class A18CheckpointLabSession {
    static let trackingEnd = TemporalLabFoundationSample.start.addingTimeInterval(8 * 3600)
    static let sameDayRecoveryAt = trackingEnd.addingTimeInterval(5 * 60)
    static let nextDayRecoveryAt = TemporalLabFoundationSample.start.addingTimeInterval(24 * 3600 + 35 * 60)

    let storePath: String
    private(set) var snapshot: M3DataSnapshot
    private(set) var currentDate = A17LifecycleRecoveryLabScenario.initialTime
    private(set) var status = "Fresh isolated Focus. Close tracking at 17:00 UTC to commit its checkpoint."
    private(set) var closeReceipt: A18TrackingEndReceipt?
    private(set) var recoveryReceipt: A17LifecycleRecoveryReceipt?

    @ObservationIgnored private var repository: CoreDataM3DataRepository?
    @ObservationIgnored private let storeURL: URL
    @ObservationIgnored private let clockScopeID = UUID()
    @ObservationIgnored private var closeCommand: A18TrackingEndCommand?
    @ObservationIgnored private var recoveryCommand: A17LifecycleRecoveryCommand?
    @ObservationIgnored private var isClosed = false

    var canCloseTracking: Bool { !isClosed && closeReceipt == nil }
    var canRecover: Bool { !isClosed && closeReceipt != nil && recoveryCommand == nil }
    var hasCloseCommand: Bool { !isClosed && closeCommand != nil }
    var hasRecoveryCommand: Bool { !isClosed && recoveryCommand != nil }

    private init(repository: CoreDataM3DataRepository, storeURL: URL, snapshot: M3DataSnapshot) {
        self.repository = repository
        self.storeURL = storeURL
        self.storePath = storeURL.path
        self.snapshot = snapshot
    }

    static func openIsolated() throws -> A18CheckpointLabSession {
        let root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-a18-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let storeURL = root.appending(path: "a18-checkpoint.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        do {
            let seed = try A17LifecycleRecoveryLabScenario.makeSeedSnapshot(identity: UUID())
            try repository.install(seed)
            let initial = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                from: repository.loadSnapshot(), at: A17LifecycleRecoveryLabScenario.initialTime, state: .running
            )
            _ = try repository.recordEvidence(initial)
            return try Self(repository: repository, storeURL: storeURL, snapshot: repository.loadSnapshot())
        } catch {
            try? repository.shutdown()
            throw error
        }
    }

    func closeTracking(fault: A18CheckpointFault = .none) throws {
        guard !isClosed, let repository else { throw A18CheckpointError.closed }
        if closeCommand == nil {
            let reading = ClockReading(wallTime: Self.trackingEnd,
                continuousTime: .init(scopeID: clockScopeID,
                    seconds: Self.trackingEnd.timeIntervalSince(A17LifecycleRecoveryLabScenario.initialTime)))
            closeCommand = try A18TrackingEndService(repository: repository).prepare(at: reading)
        }
        guard let closeCommand else { throw A18CheckpointError.invalidCommand }
        if recoveryCommand == nil { currentDate = Self.trackingEnd }
        do {
            closeReceipt = try A18TrackingEndService(repository: repository).apply(closeCommand, fault: fault)
            snapshot = try repository.loadSnapshot()
            status = "Original tracking-end receipt \(closeReceipt!.operationID.uuidString). Focus closed at 17:00 UTC; checkpoint and receipt committed together. Replaying this command adds no records."
        } catch {
            if let latest = try? repository.loadSnapshot() { snapshot = latest }
            status = "Close acknowledgement is unresolved. Its exact request is retained; replay checks the durable receipt."
            throw error
        }
    }

    func replayClose() throws {
        guard closeCommand != nil else { throw A18CheckpointError.unsupportedState }
        try closeTracking()
    }

    func reopenAndRecover(nextDay: Bool, fault: A18CheckpointFault = .none) throws {
        guard canRecover, let repository else { throw A18CheckpointError.unsupportedState }
        // Freeze the command before detach. A failed open/commit/ack never
        // causes Retry to generate a new operation ID or substitute a new now.
        let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
            from: repository.loadSnapshot(), now: nextDay ? Self.nextDayRecoveryAt : Self.sameDayRecoveryAt
        )
        recoveryCommand = command
        try applyRecovery(command, fault: fault)
    }

    func replayRecovery() throws {
        guard let recoveryCommand else { throw A18CheckpointError.unsupportedState }
        try applyRecovery(recoveryCommand, fault: .none)
    }

    private func applyRecovery(_ command: A17LifecycleRecoveryCommand, fault: A18CheckpointFault) throws {
        guard !isClosed else { throw A18CheckpointError.closed }
        currentDate = command.now
        do {
            try repository?.shutdown()
            repository = nil
            // Missing evidence must not turn an explicit reopen into creation.
            guard FileManager.default.fileExists(atPath: storeURL.path) else {
                throw M3DataRepositoryError.storeUnavailable
            }
            let reopened = try CoreDataM3DataRepository.open(storeURL: storeURL)
            repository = reopened
            if case .beforeMutation = fault { throw A18CheckpointError.injectedBeforeMutation }
            if case .beforeSave = fault { reopened.failNextA17RecoveryForTesting() }
            let receipt = try reopened.applyRecovery(command)
            if case .afterCommitAcknowledgement = fault { throw A18CheckpointError.acknowledgementLost }
            recoveryReceipt = receipt
            snapshot = try reopened.loadSnapshot()
            currentDate = command.now
            status = "Same-store recovery receipt \(receipt.operationID.uuidString). \(receipt.plan.gapSegments.count) tracked gap segment(s); no overnight or missed-notification replay."
        } catch {
            if let latest = try? repository?.loadSnapshot() { snapshot = latest }
            status = "Recovery is unresolved. Original evidence and the exact recovery request are retained; use Replay recovery to retry."
            throw error
        }
    }

    func close() throws {
        try repository?.shutdown()
        repository = nil
        isClosed = true
        status = "Example detached. Synthetic evidence is preserved at \(storePath)."
    }

    deinit { try? repository?.shutdown() }
}
#endif
