import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 install lifecycle retention", .serialized)
struct InstallLifecycleRetentionTests {
    #if DEBUG
    @Test("An explicitly reconstructed equal-cutoff candidate cannot restore lifecycle removed by Debug clear",
          arguments: [M3LifecycleKind.away, .unavailable, .unknown])
    func clearedLifecycleCannotReturn(_ kind: M3LifecycleKind) throws {
        let f = try LifecycleInstallFixture(); defer { f.remove() }
        let old = lifecycle(kind, 1_000, 2_000), retained = lifecycle(kind, 3_000, 4_000)
        try f.repository.install(f.snapshot(cutoff: nil, intervals: [old, retained]))
        let retention = watermark(2_000)
        let cleared = try f.repository.clearHistoryAtomically(ownership: f.ownership,
            prepare: { _ in retention }, complete: { snapshot, _ in snapshot })
        #expect(cleared.lifecycleIntervals == [retained])
        #expect(cleared.retentionState == retention)
        // This explicitly combines the post-clear watermark with pre-clear
        // lifecycle. It is a repository API counterexample, not a UI rollback.
        let candidate = replacingLifecycle(cleared, intervals: [old, retained])
        let bytes = try Data(contentsOf: f.repository.storeURL)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try f.repository.install(candidate) }
        #expect(try f.repository.loadSnapshot() == cleared)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        try f.repository.install(cleared)
        #expect(try f.reopen() == cleared)
        #expect(try f.repository.loadSnapshot().lifecycleIntervals.first?.evidencePayload == retained.evidencePayload)
    }
    #endif

    @Test("All lifecycle kinds use closed end eligibility and preserve whole open, crossing and current intervals",
          arguments: [M3LifecycleKind.away, .unavailable, .unknown],
          ["before", "equal", "crossing", "current", "open"])
    func boundaries(_ kind: M3LifecycleKind, _ boundary: String) throws {
        let f = try LifecycleInstallFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [lifecycle(kind, 3_000, 4_000)]))
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        let interval: M3LifecycleInterval
        switch boundary {
        case "before": interval = lifecycle(kind, 1_000, 1_999)
        case "equal": interval = lifecycle(kind, 1_000, 2_000)
        case "crossing": interval = lifecycle(kind, 1_999, 2_001)
        case "current": interval = lifecycle(kind, 2_000, 3_000)
        default: interval = lifecycle(kind, 1_000, nil)
        }
        let candidate = try f.snapshot(cutoff: 2_000, intervals: [interval])
        if boundary == "before" || boundary == "equal" {
            #expect(throws: M3DataRepositoryError.invalidRetentionState) { try f.repository.install(candidate) }
            #expect(try f.repository.loadSnapshot() == before)
            #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        } else {
            try f.repository.install(candidate)
            #expect(try f.reopen() == candidate)
            #expect(try f.repository.loadSnapshot().lifecycleIntervals == [interval])
        }
        try f.requireReleasedLease()
    }

    @Test("Fresh first-finite and advancing installs use the accepted incoming cutoff",
          arguments: [false, true])
    func incomingCutoff(advancing: Bool) throws {
        let f = try LifecycleInstallFixture(); defer { f.remove() }
        if advancing {
            try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [lifecycle(.away, 3_000, 4_000)]))
        }
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        // Newer than the old 2,000 cutoff but eligible at incoming 2,500.
        let candidate = try f.snapshot(cutoff: 2_500, intervals: [lifecycle(.unavailable, 2_000, 2_500)])
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try f.repository.install(candidate) }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        let valid = try f.snapshot(cutoff: 2_500, intervals: [lifecycle(.unavailable, 2_000, 2_501)])
        try f.repository.install(valid)
        #expect(try f.reopen() == valid)
    }

    @Test("Nil-watermark historical installs and empty retained installs keep their existing behavior")
    func nilAndEmptyCompatibility() throws {
        let f = try LifecycleInstallFixture(); defer { f.remove() }
        let nilSnapshot = try f.snapshot(cutoff: nil, intervals: [lifecycle(.unknown, 1_000, 1_500)])
        for _ in 0..<2 {
            try f.repository.install(nilSnapshot)
            #expect(try f.reopen() == nilSnapshot)
        }
        for cutoff in [2_000.0, 2_500.0] {
            let empty = try f.snapshot(cutoff: cutoff, intervals: [])
            try f.repository.install(empty)
            #expect(try f.reopen() == empty)
        }
    }

    @Test("Existing lifecycle structural errors precede retention rejection",
          arguments: ["duplicate", "two-open", "empty-reason", "reversed", "overlap", "open-before-closed"])
    func structuralErrorPriority(_ fault: String) throws {
        let f = try LifecycleInstallFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [lifecycle(.away, 3_000, 4_000)]))
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        let eligible = lifecycle(.away, 1_000, 2_000)
        let malformed: [M3LifecycleInterval]
        switch fault {
        case "duplicate": malformed = [eligible, eligible]
        case "two-open": malformed = [eligible, lifecycle(.away, 3_000, nil), lifecycle(.unknown, 4_000, nil)]
        case "empty-reason": malformed = [.init(intervalID: UUID(), kind: .away,
            startedAt: moment(1_000), endedAt: moment(2_000), reasonCode: "")]
        case "reversed": malformed = [lifecycle(.away, 2_000, 1_000)]
        case "overlap": malformed = [eligible, lifecycle(.unknown, 1_500, 2_500)]
        default: malformed = [lifecycle(.away, 500, nil), eligible]
        }
        #expect(throws: M3DataRepositoryError.invalidLifecycleInterval) {
            try f.repository.install(f.snapshot(cutoff: 2_000, intervals: malformed))
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
    }

    @Test("Lifecycle checking retains the existing peer-advance monotonic admission boundary")
    func peerAdvanceBeforeAdmission() throws {
        let f = try LifecycleInstallFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        let old = try f.snapshot(cutoff: 1_000, intervals: [lifecycle(.away, 1_100, 1_500)])
        try f.repository.install(old)
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let advanced = try f.snapshot(cutoff: 2_000, intervals: [lifecycle(.away, 3_000, 4_000)])
        let worker = RetentionTestWorker { try f.repository.install(old) }
        defer {
            safeToClean = worker.join(timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        let advancedBytes = try peer.withHistoryAccess { _ in
            try worker.start()
            try #require(worker.started.wait(timeout: .now() + 5) == .success)
            #expect(worker.wait(timeout: .now() + 0.15) == .timedOut)
            try peer.install(advanced)
            return try Data(contentsOf: peer.storeURL)
        }
        try #require(worker.wait(timeout: .now() + 5) == .success)
        #expect(worker.error as? M3DataRepositoryError == .invalidRetentionState)
        #expect(try f.repository.loadSnapshot() == advanced)
        #expect(try peer.loadSnapshot() == advanced)
        #expect(try Data(contentsOf: f.repository.storeURL) == advancedBytes)
        try f.requireReleasedLease()
        // This refusal is the existing durable monotonic guard. The new
        // lifecycle predicate always classifies against the incoming cutoff.
        try f.repository.install(advanced)
        try peer.shutdown()
        #expect(try f.reopen() == advanced)
    }
}

private func moment(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

private func watermark(_ seconds: Double) -> M3RetentionState {
    .init(historyClearedBefore: moment(seconds), sampledTimeZoneIdentifier: "America/Vancouver",
          configurationRevision: 0, resolutionCode: "synthetic-lifecycle-cutoff")
}

private func lifecycle(_ kind: M3LifecycleKind, _ start: Double, _ end: Double?) -> M3LifecycleInterval {
    .init(intervalID: UUID(), kind: kind, startedAt: moment(start), endedAt: end.map(moment),
          reasonCode: "synthetic-\(kind.rawValue)", evidencePayload: Data([0, 255, 17, 0, 128]))
}

private func replacingLifecycle(_ snapshot: M3DataSnapshot, intervals: [M3LifecycleInterval]) -> M3DataSnapshot {
    .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
        runtime: snapshot.runtime, quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments, actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: intervals, actionEvents: snapshot.actionEvents, deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState, planProposals: snapshot.planProposals)
}

private final class LifecycleInstallFixture: @unchecked Sendable {
    let ownership: RetentionTestDirectory
    var root: URL { ownership.root }
    var repository: CoreDataM3DataRepository
    let base: M3DataSnapshot

    init() throws {
        ownership = try .create()
        repository = try CoreDataM3DataRepository.open(storeURL: ownership.root.appending(path: M3DataBootstrap.storeFilename))
        base = try RetentionTestData.planSnapshot(identity: UUID())
    }

    func snapshot(cutoff: Double?, intervals: [M3LifecycleInterval]) throws -> M3DataSnapshot {
        let runtime = try #require(base.runtime)
        return .init(plannedOccurrences: base.plannedOccurrences, actualIntervals: [],
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration, session: nil,
                           onboarding: runtime.onboarding, activeExecutionID: nil, sessionRevision: runtime.sessionRevision),
            quarantine: base.quarantine, planDocuments: base.planDocuments,
            reminderDocuments: base.reminderDocuments, actionReceipts: base.actionReceipts,
            lifecycleIntervals: intervals, actionEvents: base.actionEvents, deviceIdentities: base.deviceIdentities,
            retentionState: cutoff.map(watermark), planProposals: base.planProposals)
    }

    func requireReleasedLease() throws {
        let fd = open(root.appending(path: ".gentle-loop-v1.lock").path, O_RDWR | O_NOFOLLOW)
        defer { if fd >= 0 { close(fd) } }
        try #require(fd >= 0)
        let acquired = flock(fd, LOCK_EX | LOCK_NB)
        #expect(acquired == 0)
        if acquired == 0 { flock(fd, LOCK_UN) }
    }

    func reopen() throws -> M3DataSnapshot {
        let url = repository.storeURL
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: url)
        return try repository.loadSnapshot()
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: ownership.root)
    }
}
