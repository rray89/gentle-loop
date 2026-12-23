import Darwin
import Foundation
import GentleLoopCore
import SQLite3
import Testing
@testable import GentleLoopMacUI

@Suite("A01 install retention watermark", .serialized)
struct InstallRetentionWatermarkTests {
    @Test("A stale install or reset rollback cannot remove or lower durable retention",
          arguments: ["missing", "older", "reset-missing", "reset-older"])
    func staleInstall(_ kind: String) throws {
        let f = try InstallWatermarkFixture(); defer { f.remove() }
        let prior = try f.snapshot(cutoff: kind.hasSuffix("older") ? 1_000 : nil, label: "prior")
        try f.repository.install(prior)
        let rollback = try f.repository.loadSnapshot()
        let advanced = try f.snapshot(cutoff: 2_000, label: "newer durable contents")
        try f.repository.install(advanced)
        if kind.hasPrefix("reset") {
            // The real reset preserves retention before a later failed phase
            // attempts to restore its previously captured whole snapshot.
            try f.resetAuthority()
        }
        let before = try f.repository.loadSnapshot()
        let bytes = try Data(contentsOf: f.repository.storeURL)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try f.repository.install(rollback)
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        // A failed install must release admission and leave the repository usable.
        try f.repository.install(advanced)
        #expect(try f.reopen() == advanced)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("Finite monotonic watermarks also require incoming Actual to respect the accepted cutoff",
          arguments: [2_000.0, 5_000.0])
    func equalOrNewer(_ cutoff: Double) throws {
        let f = try InstallWatermarkFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000, label: "prior"))
        let before = try f.repository.loadSnapshot()
        let incoming = try f.snapshot(cutoff: cutoff, label: "replacement")
        // The subsequent typed-Actual increment explicitly closes this former
        // watermark-only allowance. Opaque/nested payload proof stays separate.
        if cutoff == 5_000 {
            #expect(incoming.actualIntervals.contains { M3HistoryRetention.eligible($0,
                cutoff: Date(timeIntervalSinceReferenceDate: cutoff)) })
            #expect(throws: M3DataRepositoryError.invalidRetentionState) { try f.repository.install(incoming) }
            #expect(try f.reopen() == before)
        } else {
            try f.repository.install(incoming)
            #expect(try f.reopen() == incoming)
            #expect(try f.repository.loadSnapshot().quarantine == incoming.quarantine)
        }
    }

    @Test("Fresh and nil-watermark installs retain ordinary compatibility and legitimate finite dates")
    func freshAndFiniteDates() throws {
        let f = try InstallWatermarkFixture(); defer { f.remove() }
        for label in ["first nil", "replacement nil"] {
            let snapshot = try f.snapshot(cutoff: nil, label: label)
            try f.repository.install(snapshot)
            #expect(try f.repository.loadSnapshot() == snapshot)
        }
        for cutoff in [Date.distantPast.timeIntervalSinceReferenceDate, -1, 0,
                       Date.distantFuture.timeIntervalSinceReferenceDate] {
            // Keep this date-validity test free of newly forbidden eligible
            // Actual, including when the cutoff reaches distantFuture.
            let snapshot = try f.snapshot(cutoff: cutoff, label: "finite",
                                          actualStart: max(3_000, cutoff + 1))
            try f.repository.install(snapshot)
            #expect(try f.reopen() == snapshot)
        }
    }

    @Test("Nonfinite incoming cutoffs fail before any mutation with or without existing retention",
          arguments: [Double.nan, Double.infinity, -Double.infinity])
    func invalidIncomingCutoff(_ cutoff: Double) throws {
        for hasRetention in [false, true] {
            let f = try InstallWatermarkFixture(); defer { f.remove() }
            if hasRetention { try f.repository.install(f.snapshot(cutoff: 2_000, label: "durable")) }
            let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
            #expect(throws: M3DataRepositoryError.invalidRetentionState) {
                try f.repository.install(f.snapshot(cutoff: cutoff, label: "invalid incoming"))
            }
            #expect(try f.repository.loadSnapshot() == before)
            #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
            try f.requireReleasedLease()
            let valid = try f.snapshot(cutoff: 3_000, label: "retry")
            try f.repository.install(valid)
            #expect(try f.reopen() == valid)
        }
    }

    @Test("An invalid durable retention state cannot be overwritten by a structurally valid install",
          arguments: ["positive-infinity", "negative-infinity", "revision", "zone", "resolution"])
    func invalidDurableState(_ kind: String) throws {
        let f = try InstallWatermarkFixture(); defer { f.remove() }
        let original = try f.snapshot(cutoff: 2_000, label: "preserve even when damaged")
        try f.repository.install(original)
        // Deliberately corrupt only this owned synthetic SQLite row. Production
        // install cannot create these invalid durable states after the fix.
        try f.damageRetention(kind)
        if kind.hasSuffix("infinity") {
            let cutoff = try #require(f.repository.loadSnapshot().retentionState?.historyClearedBefore)
            #expect(!cutoff.timeIntervalSinceReferenceDate.isFinite)
        }
        let bytes = try Data(contentsOf: f.repository.storeURL)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try f.repository.install(f.snapshot(cutoff: 3_000, label: "must not replace"))
        }
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
        try f.requireReleasedLease()
        // Repair only the test-injected row, then prove a normal retry/reopen.
        try f.restoreRetentionRow()
        #expect(try f.repository.loadSnapshot() == original)
        let next = try f.snapshot(cutoff: 3_000, label: "valid retry")
        try f.repository.install(next)
        #expect(try f.reopen() == next)
    }

    @Test("Install observes a peer's durable advance after waiting for authority admission")
    func peerAdvanceBeforeAdmission() throws {
        let f = try InstallWatermarkFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        let old = try f.snapshot(cutoff: 1_000, label: "old sampled rollback")
        try f.repository.install(old)
        let stale = try f.repository.loadSnapshot()
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let advanced = try f.snapshot(cutoff: 2_000, label: "peer advanced")
        let worker = RetentionTestWorker { try f.repository.install(stale) }
        defer {
            // This scope is outside withHistoryAccess: authority has unwound
            // before joining, even when the assertion or peer install throws.
            safeToClean = worker.join(timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        try peer.withHistoryAccess { _ in
            try worker.start()
            try #require(worker.started.wait(timeout: .now() + 5) == .success)
            #expect(worker.wait(timeout: .now() + 0.15) == .timedOut)
            // Same peer/context reentry retains its authority lease; the
            // blocked repository must fetch current retention after admission.
            try peer.install(advanced)
        }
        try #require(worker.wait(timeout: .now() + 5) == .success)
        #expect(worker.error as? M3DataRepositoryError == .invalidRetentionState)
        #expect(try f.repository.loadSnapshot() == advanced)
        #expect(try peer.loadSnapshot() == advanced)
        try f.requireReleasedLease()
        let next = try f.snapshot(cutoff: 3_000, label: "retry after peer")
        try f.repository.install(next)
        try peer.shutdown()
        #expect(try f.reopen() == next)
    }

    #if DEBUG
    @Test("Debug Lab refuses loading an older scenario or clearing a retained authority without changing the archive")
    @MainActor
    func retainedLabScenarioRefusal() throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-install-watermark-lab-\(UUID().uuidString)")
        let storage = try TemporalLabStorage(root: root)
        let repository = try CoreDataM3DataRepository.open(storeURL: storage.repositoryURL)
        defer { try? repository.shutdown(); try? FileManager.default.removeItem(at: root) }
        let reading = ClockReading(wallTime: Date(timeIntervalSinceReferenceDate: 6_000),
                                   continuousTime: .init(scopeID: UUID(), seconds: 0))
        let lab = try TemporalLabSession(storage: storage, repository: repository,
                                        clock: TemporalLabClock(source: { reading }))
        try lab.loadFoundationSample()
        try lab.saveScenario(named: "before retention")
        let scenarioID = try #require(lab.scenarios.first?.id)
        let prior = try repository.loadSnapshot()
        let retained = replacingRetention(prior, cutoff: 0)
        try repository.install(retained)
        try lab.refreshStoredSnapshot()
        let clock = lab.clock.capture(), generation = lab.repositoryGeneration
        let archiveURL = root.appending(path: "scenarios-v1.json"), bytes = try Data(contentsOf: archiveURL)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try lab.loadScenario(id: scenarioID) }
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try lab.clearLabData() }
        #expect(lab.clock.capture() == clock)
        #expect(lab.repositoryGeneration == generation)
        #expect(lab.snapshot == retained)
        #expect(try repository.loadSnapshot() == retained)
        #expect(try Data(contentsOf: archiveURL) == bytes)
    }
    #endif
}

private func replacingRetention(_ snapshot: M3DataSnapshot, cutoff: Double) -> M3DataSnapshot {
    .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
          runtime: snapshot.runtime, quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments,
          reminderDocuments: snapshot.reminderDocuments, actionReceipts: snapshot.actionReceipts,
          lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: snapshot.actionEvents,
          deviceIdentities: snapshot.deviceIdentities,
          retentionState: .init(historyClearedBefore: Date(timeIntervalSinceReferenceDate: cutoff),
                                sampledTimeZoneIdentifier: "America/Vancouver", configurationRevision: 0,
                                resolutionCode: "synthetic-finite-cutoff"), planProposals: snapshot.planProposals)
}

private final class InstallWatermarkFixture: @unchecked Sendable {
    let ownership: RetentionTestDirectory
    let root: URL
    var repository: CoreDataM3DataRepository
    let configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
    let identity = UUID()
    let unknownBytes = Data("unrelated synthetic evidence: preserve exact bytes".utf8)
    var unknownURL: URL { root.appending(path: "unrelated-evidence") }

    init() throws {
        ownership = try .create()
        root = ownership.root.appending(path: "data")
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
        try unknownBytes.write(to: unknownURL)
    }

    func snapshot(cutoff: Double?, label: String, actualStart: Double = 3_000) throws -> M3DataSnapshot {
        M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: UUID(), kind: .focus,
                  startedAt: Date(timeIntervalSinceReferenceDate: actualStart),
                  endedAt: Date(timeIntervalSinceReferenceDate: actualStart + 1_000), plannedOccurrenceID: nil)
        ], runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(configuration),
                         session: nil, onboarding: nil, activeExecutionID: nil),
        quarantine: [.init(id: UUID(), sourceName: label, reason: "synthetic", payload: Data(label.utf8))],
        actionEvents: [.init(eventID: UUID(), idempotencyKey: UUID(),
                            occurredAt: Date(timeIntervalSinceReferenceDate: 5_000), kind: label,
                            payload: Data(label.utf8))],
        deviceIdentities: [.init(deviceID: identity, createdAt: Date(timeIntervalSinceReferenceDate: 0))],
        retentionState: cutoff.map {
            .init(historyClearedBefore: Date(timeIntervalSinceReferenceDate: $0),
                  sampledTimeZoneIdentifier: "America/Vancouver", configurationRevision: 0,
                  resolutionCode: "synthetic-finite-cutoff")
        }, planProposals: [.init(proposalID: UUID(), payload: Data(label.utf8))])
    }

    func resetAuthority() throws {
        let now = Date(timeIntervalSinceReferenceDate: 6_000)
        let session = SessionSnapshot(state: ResetRecoveryCoordinator.freshSessionState(),
            lastDurableObservation: .init(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 0)),
            greatestTrustedWallTime: now, processLifecycle: .running, timeZoneIdentifier: "America/Vancouver")
        try repository.resetAuthority(configuration: JSONEncoder().encode(configuration),
            onboarding: JSONEncoder().encode(OnboardingProgress.fresh(configuration: configuration,
                                                                     launchAtLoginEnabled: false)),
            session: JSONEncoder().encode(session))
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

    func damageRetention(_ kind: String) throws {
        let assignments: [String: String] = [
            "positive-infinity": "ZHISTORYCLEAREDBEFORE = 1e999",
            "negative-infinity": "ZHISTORYCLEAREDBEFORE = -1e999",
            "revision": "ZCONFIGURATIONREVISION = -1",
            "zone": "ZSAMPLEDTIMEZONEIDENTIFIER = 'invalid-zone'",
            "resolution": "ZRESOLUTIONCODE = ''"
        ]
        try updateRetentionRow(#require(assignments[kind]))
    }

    func restoreRetentionRow() throws {
        try updateRetentionRow("ZHISTORYCLEAREDBEFORE = 2000, ZCONFIGURATIONREVISION = 0, "
            + "ZSAMPLEDTIMEZONEIDENTIFIER = 'America/Vancouver', ZRESOLUTIONCODE = 'synthetic-finite-cutoff'")
    }

    private func updateRetentionRow(_ assignments: String) throws {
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
