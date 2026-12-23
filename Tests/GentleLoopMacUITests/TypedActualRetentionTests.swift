import Darwin
import Foundation
import GentleLoopCore
import SQLite3
import Testing
@testable import GentleLoopMacUI

@Suite("A01 typed Actual retention", .serialized)
struct TypedActualRetentionTests {
    @Test("Same/newer snapshot installs and reset-session reject eligible typed Actual before deleting anything",
          arguments: ["install-equal", "install-newer", "reset-session"])
    func eligibleActualIsRejected(_ kind: String) throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        let existing = try f.snapshot(cutoff: 2_000, intervals: [actual(3_000, 4_000)])
        try f.repository.install(existing)
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        let eligible = actual(1_000, 2_000)
        let session = makeSession([eligible])
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            if kind == "reset-session" {
                try M3SessionSnapshotStore(repository: f.repository).replaceForReset(session)
            } else {
                try f.repository.install(f.snapshot(cutoff: kind == "install-newer" ? 2_500 : 2_000,
                                                    intervals: [eligible]))
            }
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        let valid = try f.snapshot(cutoff: 2_500, intervals: [actual(3_000, 4_000)])
        try f.repository.install(valid)
        #expect(try f.reopen() == valid)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("Before/equal cutoff is refused while open, crossing and current intervals survive both entry points",
          arguments: ["before", "equal", "crossing", "current", "open"], [false, true])
    func intervalBoundaries(_ boundary: String, resetSession: Bool) throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [actual(3_000, 4_000)]))
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        let interval: M3ActualInterval
        switch boundary {
        case "before": interval = actual(1_000, 1_999)
        case "equal": interval = actual(1_000, 2_000)
        case "crossing": interval = actual(1_999, 2_001)
        case "current": interval = actual(2_000, 3_000)
        default: interval = actual(1_000, nil)
        }
        let session = makeSession([interval])
        let candidate = try f.snapshot(cutoff: 2_000, intervals: [interval])
        func apply() throws {
            if resetSession { try M3SessionSnapshotStore(repository: f.repository).replaceForReset(session) }
            else { try f.repository.install(candidate) }
        }
        if boundary == "before" || boundary == "equal" {
            #expect(throws: M3DataRepositoryError.invalidRetentionState) { try apply() }
            #expect(try f.repository.loadSnapshot() == before)
            #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        } else {
            try apply()
            let expected = try resetSession ? afterReset(before, session: session) : candidate
            #expect(try f.reopen() == expected)
        }
        try f.requireReleasedLease()
    }

    @Test("A first retained install uses its incoming cutoff even without a durable watermark")
    func firstRetainedInstall() throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [actual(1_000, 2_000)]))
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        let valid = try f.snapshot(cutoff: 2_000, intervals: [actual(1_000, 2_001), actual(3_000, nil)])
        try f.repository.install(valid)
        #expect(try f.reopen() == valid)
    }

    @Test("An advancing install classifies Actual against its incoming cutoff rather than the older durable cutoff")
    func higherIncomingCutoff() throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [actual(3_000, 4_000)]))
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        // This interval is allowed by 2,000 but eligible at incoming 2,500.
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try f.repository.install(f.snapshot(cutoff: 2_500, intervals: [actual(2_000, 2_500)]))
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
    }

    @Test("Nil retention, newer safe installs and empty resets preserve plans, runtime settings and revision behavior")
    func nilAndSuccessfulResetCompatibility() throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        let old = actual(1_000, 1_500)
        try f.repository.install(f.snapshot(cutoff: nil, intervals: [old]))
        let noRetention = try f.repository.loadSnapshot(), oldSession = makeSession([old])
        let writer = try M3SessionSnapshotStore(repository: f.repository)
        try writer.replaceForReset(oldSession)
        #expect(try f.repository.loadSnapshot() == afterReset(noRetention, session: oldSession))
        let safe = try f.snapshot(cutoff: 3_000, intervals: [actual(3_000, 4_000), actual(5_000, nil)])
        try f.repository.install(safe)
        #expect(try f.repository.loadSnapshot() == safe)
        let empty = makeSession([])
        try writer.replaceForReset(empty)
        let reset = try afterReset(safe, session: empty)
        #expect(try f.reopen() == reset)
        #expect(!reset.planDocuments.isEmpty)
        #expect(reset.quarantine == safe.quarantine, "Opaque evidence is preserved, not classified as safe to clear")
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("A refused reset-session can retry valid content without consuming its durable revision")
    func resetRetry() throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [actual(3_000, 4_000)]))
        let before = try f.repository.loadSnapshot(), writer = try M3SessionSnapshotStore(repository: f.repository)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try writer.replaceForReset(makeSession([actual(1_000, 2_000)]))
        }
        try f.requireReleasedLease()
        let valid = makeSession([actual(1_000, 2_001), actual(3_000, nil)])
        try writer.replaceForReset(valid)
        let expected = try afterReset(before, session: valid)
        #expect(try writer.load() == valid)
        #expect(try f.reopen() == expected)
    }

    @Test("Reset-session checks the peer's advanced durable cutoff after waiting for admission")
    func peerAdvanceBeforeAdmission() throws {
        let f = try TypedActualFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        try f.repository.install(f.snapshot(cutoff: 1_000, intervals: [actual(3_000, 4_000)]))
        let writer = try M3SessionSnapshotStore(repository: f.repository)
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let advanced = try f.snapshot(cutoff: 2_000, intervals: [actual(3_000, 4_000)])
        let session = makeSession([actual(1_100, 2_000)])
        let worker = RetentionTestWorker { try writer.replaceForReset(session) }
        defer {
            safeToClean = worker.join(timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        try peer.withHistoryAccess { _ in
            try worker.start()
            try #require(worker.started.wait(timeout: .now() + 5) == .success)
            #expect(worker.wait(timeout: .now() + 0.15) == .timedOut)
            try peer.install(advanced)
        }
        try #require(worker.wait(timeout: .now() + 5) == .success)
        #expect(worker.error as? M3DataRepositoryError == .invalidRetentionState)
        #expect(try f.repository.loadSnapshot() == advanced)
        #expect(try peer.loadSnapshot() == advanced)
        try f.requireReleasedLease()
        let valid = makeSession([actual(3_000, 4_000)])
        try writer.replaceForReset(valid)
        try peer.shutdown()
        #expect(try f.reopen() == afterReset(advanced, session: valid))
    }

    @Test("Reset-session validates durable retention even when incoming Actual is empty",
          arguments: ["ZHISTORYCLEAREDBEFORE = 1e999", "ZSAMPLEDTIMEZONEIDENTIFIER = 'invalid-zone'"])
    func invalidDurableRetention(_ corruption: String) throws {
        let f = try TypedActualFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, intervals: [actual(3_000, 4_000)]))
        let before = try f.repository.loadSnapshot(), writer = try M3SessionSnapshotStore(repository: f.repository)
        try f.updateRetentionRow(corruption)
        let bytes = try Data(contentsOf: f.repository.storeURL)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try writer.replaceForReset(makeSession([])) }
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        try f.updateRetentionRow("ZHISTORYCLEAREDBEFORE = 2000, ZSAMPLEDTIMEZONEIDENTIFIER = 'America/Vancouver'")
        #expect(try f.repository.loadSnapshot() == before)
        let valid = makeSession([])
        try writer.replaceForReset(valid)
        #expect(try f.reopen() == afterReset(before, session: valid))
    }
}

private func afterReset(_ snapshot: M3DataSnapshot, session: SessionSnapshot) throws -> M3DataSnapshot {
    let runtime = try #require(snapshot.runtime), encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let intervals = try M3SessionSnapshotStore.actuals(from: session)
    return .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: intervals,
        runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration,
                       session: try encoder.encode(session), onboarding: runtime.onboarding,
                       activeExecutionID: intervals.first { $0.endedAt == nil }?.executionID,
                       sessionRevision: runtime.sessionRevision + 1),
        quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments, actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: snapshot.actionEvents,
        deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals)
}

private func instant(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

private func actual(_ start: Double, _ end: Double?) -> M3ActualInterval {
    .init(executionID: UUID(), kind: .focus, startedAt: instant(start), endedAt: end.map(instant),
          plannedOccurrenceID: nil)
}

private func makeSession(_ intervals: [M3ActualInterval]) -> SessionSnapshot {
    let scope = UUID()
    func intent(_ interval: M3ActualInterval) -> Intent {
        .init(id: interval.executionID, kind: .focus, source: .manual,
              clockAnchor: .init(wallStartedAt: interval.startedAt,
                                 continuousStartedAt: .init(scopeID: scope, seconds: 0),
                                 plannedDuration: 600))
    }
    let state = SessionState(activeIntent: intervals.first { $0.endedAt == nil }.map(intent),
        automation: .running, completedIntents: intervals.compactMap { interval in
            interval.endedAt.map { .init(intent: intent(interval), endedAt: $0, reason: .completed) }
        }, routineCompletedFocusCount: 0, commandResultsByID: [:])
    return .init(state: state,
        lastDurableObservation: .init(wallTime: instant(10_000), continuousTime: .init(scopeID: scope, seconds: 0)),
        greatestTrustedWallTime: instant(10_000), processLifecycle: .running,
        timeZoneIdentifier: "America/Vancouver")
}

private final class TypedActualFixture: @unchecked Sendable {
    let ownership: RetentionTestDirectory
    let root: URL
    var repository: CoreDataM3DataRepository
    let base: M3DataSnapshot
    let unknownBytes = Data("synthetic unrelated evidence".utf8)
    var unknownURL: URL { root.appending(path: "unknown-evidence") }

    init() throws {
        ownership = try .create()
        root = ownership.root.appending(path: "data")
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
        base = try RetentionTestData.planSnapshot(identity: UUID())
        try unknownBytes.write(to: unknownURL)
    }

    func snapshot(cutoff: Double?, intervals: [M3ActualInterval]) throws -> M3DataSnapshot {
        let runtime = try #require(base.runtime)
        return .init(plannedOccurrences: base.plannedOccurrences, actualIntervals: intervals,
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration, session: nil,
                           onboarding: runtime.onboarding,
                           activeExecutionID: intervals.first { $0.endedAt == nil }?.executionID,
                           sessionRevision: runtime.sessionRevision),
            quarantine: [.init(id: UUID(), sourceName: "opaque-evidence", reason: "synthetic",
                               payload: unknownBytes)], planDocuments: base.planDocuments,
            reminderDocuments: base.reminderDocuments, actionReceipts: base.actionReceipts,
            lifecycleIntervals: base.lifecycleIntervals, actionEvents: base.actionEvents,
            deviceIdentities: base.deviceIdentities,
            retentionState: cutoff.map { .init(historyClearedBefore: instant($0),
                sampledTimeZoneIdentifier: "America/Vancouver", configurationRevision: 0,
                resolutionCode: "synthetic-cutoff") }, planProposals: base.planProposals)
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

    func updateRetentionRow(_ assignments: String) throws {
        // Only a freshly owned synthetic row is damaged/repaired by this test.
        try M3AuthorityLock.withLock(at: root) {
            var database: OpaquePointer?
            let opened = sqlite3_open_v2(repository.storeURL.path, &database, SQLITE_OPEN_READWRITE, nil)
            defer { if let database { sqlite3_close(database) } }
            try #require(opened == SQLITE_OK)
            try #require(sqlite3_exec(database, "UPDATE ZM3RETENTIONSTATE SET " + assignments,
                                     nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_changes(database) == 1)
        }
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: ownership.root)
    }
}
