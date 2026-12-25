#if DEBUG
import Foundation
import SQLite3
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Temporary ordinary calendar handover", .serialized) @MainActor
struct M3IsolatedLegacyHandoverTests {
    private func writeLegacy(_ f: NativeSessionFixture, lifecycle: SessionProcessLifecycle = .orderlyShutdown,
                             active: Bool = false, paused: Bool = false) throws {
        let clock = f.clock.read()
        let historical = Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: clock.wallTime.addingTimeInterval(-600),
                continuousStartedAt: clock.continuousTime, plannedDuration: 300))
        let activeIntent = active ? Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: clock.wallTime, continuousStartedAt: clock.continuousTime,
                plannedDuration: 300)) : nil
        let state = SessionState(activeIntent: activeIntent, automation: paused ? .paused(until: .indefinitely) : .running,
            completedIntents: [.init(intent: historical, endedAt: historical.plannedEnd, reason: .completed)],
            routineCompletedFocusCount: 0, commandResultsByID: [UUID(): .applied])
        let session = SessionSnapshot(state: state, lastDurableObservation: clock, greatestTrustedWallTime: clock.wallTime,
            processLifecycle: lifecycle, timeZoneIdentifier: f.zone.identifier)
        try M3SessionSnapshotStore(repository: f.repository).save(session)
        let config = try #require(try M3GentleLoopConfigurationStore(repository: f.repository).load())
        try M3OnboardingProgressStore(repository: f.repository).save(.completed(configuration: config, launchAtLoginEnabled: false))
    }

    private func open(_ f: NativeSessionFixture) throws -> M3IsolatedLegacyHandover {
        try .open(executor: f.admission, source: f.repository, at: f.clock.read(), readClock: { f.clock.read() })
    }

    @Test("Clean legacy history stays byte-identical through genuine V1 begin, close and reopen")
    func preserve() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        try writeLegacy(f)
        let prior = try f.repository.loadSnapshot()
        let runtime = try #require(prior.runtime)
        let value = try JSONSerialization.jsonObject(with: runtime.configuration)
        let ordinaryBytes = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted])
        let cutoff = M3RetentionState(historyClearedBefore: f.authoredAt, sampledTimeZoneIdentifier: f.zone.identifier,
                                      configurationRevision: 0, resolutionCode: "beforeCurrentWeek")
        let ordinary = M3RuntimeState(deviceID: runtime.deviceID, configuration: ordinaryBytes, session: runtime.session,
            onboarding: runtime.onboarding, activeExecutionID: runtime.activeExecutionID, sessionRevision: runtime.sessionRevision)
        try f.repository.install(.init(plannedOccurrences: prior.plannedOccurrences, actualIntervals: prior.actualIntervals,
            runtime: ordinary, quarantine: [], planDocuments: prior.planDocuments,
            deviceIdentities: prior.deviceIdentities, retentionState: cutoff))
        let snapshot = try f.repository.loadSnapshot()
        #expect(snapshot.retentionState == cutoff)
        let bytes = try f.bytes()
        #expect(snapshot.actualIntervals.count == 1)
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository) == nil)
        let handover = try open(f)
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository)?.status == .unstarted)
        #expect(throws: M3IsolatedHandoverError.alreadyOpen) { _ = try open(f) }
        let started = try handover.owner.beginOrRecover()
        let live = try #require(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository))
        #expect(live.status == .running && live.day == f.first && live.snapshot == started.snapshot)
        let audit = try #require(try M3NativeReceiptAuthority.audit(started.snapshot))
        #expect(audit.origin.deviceID == snapshot.runtime?.deviceID)
        #expect(audit.origin.domain == "isolated")
        let config = try M3NativeWire.decode(GentleLoopConfiguration.self, ordinaryBytes)
        let policyWire = try M3NativeWire.encode(config)
        #expect(started.snapshot.runtime?.configuration == policyWire && ordinaryBytes != policyWire)
        #expect(started.snapshot.actualIntervals.first?.startedAt == f.clock.now)
        #expect(try started.proof?.admits(snapshot: started.snapshot, storeURL: handover.repository.storeURL) == true)
        f.clock.now = f.clock.now.addingTimeInterval(1)
        f.clock.seconds += 1
        let ended = try handover.owner.cleanClose()
        #expect(ended.snapshot.runtime?.activeExecutionID == nil)
        try handover.shutdown()
        let oldBytes = try Data(contentsOf: handover.repository.storeURL)
        let last = try #require(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository))
        #expect(last.status == .cleanExit && last.snapshot == ended.snapshot)
        #expect(try Data(contentsOf: handover.repository.storeURL) == oldBytes)
        let again = try open(f)
        #expect(try again.repository.loadSnapshot() == ended.snapshot)
        try again.shutdown()
        #expect(try f.bytes() == bytes)
        #expect(try f.repository.loadSnapshot() == snapshot)
    }

    @Test("Cold discovery distinguishes a partial pair from first use without creating a store")
    func partialPair() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        try writeLegacy(f)
        let root = try #require(f.scope.isolatedDataRoot).deletingLastPathComponent()
        let link = root.appending(path: "native-link-" + f.first.storageKey + ".json")
        try Data("incomplete".utf8).write(to: link)
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) {
            _ = try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "native-day-" + f.first.storageKey).path))
    }

    @Test("A run killed while it was being created is discarded, and the day opens again", arguments: ["folder", "store", "link"])
    func unfinishedCreation(killedAfter stage: String) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        try writeLegacy(f)
        let parent = f.admission.calendarDirectory
        let day = parent.appending(path: "native-day-" + f.first.storageKey, directoryHint: .isDirectory)
        if stage == "folder" {
            try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        } else {
            let creating = try #require(try StorageRootAdmission.join(at: day, role: .application))
            try CoreDataM3DataRepository.open(
                storeURL: day.appending(path: M3DataBootstrap.storeFilename), admission: creating).shutdown()
            try creating.close()
            if stage == "link" {
                try Data("{".utf8).write(to: parent.appending(path: "native-link-" + f.first.storageKey + ".json"))
            }
        }
        let run = try open(f)
        #expect(run.generation == 0)
        _ = try run.owner.beginOrRecover()
        try run.shutdown()
        #expect(try latest(f)?.status == .running)
        #expect(try !names(f).contains { $0.hasPrefix("retired-history-") })
    }

    @Test("A finished run that lost its link is still refused and kept")
    func missingLink() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        try writeLegacy(f)
        let run = try open(f)
        _ = try run.owner.beginOrRecover()
        try run.shutdown()
        try FileManager.default.removeItem(
            at: f.admission.calendarDirectory.appending(path: "native-link-" + f.first.storageKey + ".json"))
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) { _ = try open(f) }
        #expect(FileManager.default.fileExists(atPath: run.repository.storeURL.path))
    }

    /// Leaves a closed store as a kill during a write does: with a journal that
    /// was never finished, or with half of the write already in the database.
    private func interruptWrite(_ store: URL, applied: Bool) throws {
        let journal = URL(fileURLWithPath: store.path + "-journal")
        guard applied else { return try Data(count: 33_344).write(to: journal) }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let update = "BEGIN; UPDATE ZM3STOREMETADATA SET Z_OPT = Z_OPT + 1000"
        try #require(sqlite3_exec(database, update, nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_db_cacheflush(database) == SQLITE_OK)
        let torn = try (Data(contentsOf: store), Data(contentsOf: journal))
        try #require(sqlite3_exec(database, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        let committed = try Data(contentsOf: store)
        try #require(torn.0 != committed)
        try torn.0.write(to: store)
        try torn.1.write(to: journal)
    }

    @Test("A write interrupted by a kill is rolled back when the calendar or a day is next opened", arguments: [false, true])
    func interruptedWrite(applied: Bool) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        try writeLegacy(f)
        let run = try open(f)
        let begun = try run.owner.beginOrRecover()
        try run.shutdown()
        let calendar = try f.repository.loadSnapshot()
        try f.repository.shutdown()
        let stores = [f.repository.storeURL, run.repository.storeURL]
        let bytes = try stores.map { try Data(contentsOf: $0) }
        for store in stores { try interruptWrite(store, applied: applied) }

        try f.reopen()
        #expect(try f.repository.loadSnapshot() == calendar)
        #expect(try latest(f)?.snapshot == begun.snapshot)
        for (store, before) in zip(stores, bytes) {
            #expect(try Data(contentsOf: store) == before)
            #expect(!FileManager.default.fileExists(atPath: store.path + "-journal"))
        }
    }

    @Test("The app's own data folder opens after an interrupted write", arguments: [false, true])
    func interruptedWriteInProductionRoot(applied: Bool) throws {
        let f = try RetentionProductionFixture()
        defer { f.remove() }
        let store = f.repository.storeURL
        try f.close()
        try interruptWrite(store, applied: applied)
        #expect(try f.reopen() == f.original)
        #expect(!FileManager.default.fileExists(atPath: store.path + "-journal"))
    }

    @Test("Origin rejects a changed successor plan and the next date rejects a still-running journal")
    func unpublishedAndUnfinished() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let handover = try open(f)
        let seed = try handover.repository.loadSnapshot()
        let plans = NativeSessionFixture.service(handover.repository, zone: f.zone, authoredAt: f.authoredAt)
        _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 60, endMinute: 90, note: "new")],
            for: f.second, expectedRevision: 0, within: plans.workday(for: f.second))
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) { _ = try handover.owner.beginOrRecover() }
        #expect(try handover.repository.loadSnapshot().actionEvents.isEmpty)
        try handover.repository.install(seed)
        try handover.shutdown()

        let again = try open(f)
        _ = try again.owner.beginOrRecover()
        try again.shutdown()
        f.clock.now = f.midnight.addingTimeInterval(60)
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) { _ = try open(f) }
        let parent = try #require(f.scope.isolatedDataRoot).deletingLastPathComponent()
        #expect(!FileManager.default.fileExists(atPath: parent.appending(path: "native-day-" + f.second.storageKey).path))
    }

    private func advance(_ f: NativeSessionFixture, _ seconds: TimeInterval = 1) {
        f.clock.now = f.clock.now.addingTimeInterval(seconds)
        f.clock.seconds += seconds
    }

    private func latest(_ f: NativeSessionFixture) throws -> M3IsolatedLegacyHandover.PriorDay? {
        try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository)
    }

    /// A future-block edit of the next day, which changes what the calendar executes.
    private func edit(_ f: NativeSessionFixture, startMinute: Int) throws {
        let plans = f.planService()
        let revision = try plans.load(for: f.second).revision
        _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: startMinute, endMinute: startMinute + 30, note: "edit")],
            for: f.second, expectedRevision: revision, within: plans.workday(for: f.second))
    }

    private func link(_ f: NativeSessionFixture, _ suffix: String) throws -> M3IsolatedLegacyHandover.Link {
        let url = f.admission.calendarDirectory.appending(path: "native-link-" + suffix + ".json")
        return try M3NativeWire.decode(M3IsolatedLegacyHandover.Link.self, Data(contentsOf: url))
    }

    private func names(_ f: NativeSessionFixture) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: f.admission.calendarDirectory.path).sorted()
    }

    @Test("An edited calendar makes the running day stale: its other commands refuse, its clean exit is still recorded, and the day's next run follows the edit")
    func edited() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let handover = try open(f)
        let started = try handover.owner.beginOrRecover()
        let proof = try #require(started.proof)
        let firstRun = M3NativeRootIdentity(try #require(handover.repository.rootAdmission?.stamp))
        #expect(!handover.staleObserved)
        #expect(try !handover.executionIsStale())
        try edit(f, startMinute: 60)
        #expect(throws: M3IsolatedHandoverError.calendarChanged) {
            _ = try proof.admits(snapshot: started.snapshot, storeURL: handover.repository.storeURL)
        }
        #expect(handover.staleObserved)
        #expect(try handover.executionIsStale())
        #expect(try handover.repository.loadSnapshot() == started.snapshot)

        // The stale run can still record its clean exit.
        advance(f)
        let ended = try handover.owner.cleanClose()
        #expect(ended.snapshot.runtime?.activeExecutionID == nil)
        try handover.shutdown()
        let closed = try #require(try latest(f))
        #expect(closed.status == .cleanExit && closed.generation == 0 && closed.snapshot == ended.snapshot)

        // The same day's next run is seeded from the edited calendar and names the run before it.
        advance(f, 60)
        let next = try open(f)
        #expect(next.generation == 1 && next.day == f.first.storageKey)
        let recorded = try link(f, f.first.storageKey + ".g1")
        #expect(recorded.version == 2 && recorded.generation == 1 && recorded.predecessor == firstRun)
        let edited = try M3ExecutionProjection(f.repository.loadSnapshot())
        #expect(recorded.sourceDigest == nil && recorded.projection == edited)
        let begun = try next.owner.beginOrRecover()
        #expect(begun.snapshot.plannedOccurrences == (try f.repository.loadSnapshot().plannedOccurrences))
        #expect(try !next.executionIsStale())
        try next.shutdown()
        let running = try #require(try latest(f))
        #expect(running.status == .running && running.generation == 1)
        // The first run is kept as it was.
        let names = try names(f)
        #expect(names.contains("native-day-" + f.first.storageKey) && names.contains("native-day-" + f.first.storageKey + ".g1"))
        #expect(try link(f, f.first.storageKey).generation == 0)
    }

    @Test("Planner session writes and started-block lock latching leave a running day following its calendar and resumable")
    func plannerWritesKeepRunning() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        let plans = f.planService()
        _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 1415, endMinute: 1425, note: "later")],
            for: f.first, expectedRevision: 0, within: plans.workday(for: f.first))
        try writeLegacy(f)
        let handover = try open(f)
        let started = try handover.owner.beginOrRecover()
        let proof = try #require(started.proof)
        let before = try f.repository.loadSnapshot()
        // As the ordinary planner does: record its session, and latch the lock of a block it saw start.
        let sessions = try M3SessionSnapshotStore(repository: f.repository)
        let session = try #require(try sessions.load())
        let state = SessionState(activeIntent: nil, automation: .running, completedIntents: session.state.completedIntents,
            routineCompletedFocusCount: 0, commandResultsByID: session.state.commandResultsByID.merging([UUID(): .applied]) { $1 })
        try sessions.save(.init(state: state, lastDurableObservation: f.clock.read(), greatestTrustedWallTime: session.greatestTrustedWallTime,
            processLifecycle: .orderlyShutdown, timeZoneIdentifier: f.zone.identifier))
        _ = try f.repository.loadValidatedSelectedDayPlan(for: f.first, observedAt: f.clock.now.addingTimeInterval(600))
        let after = try f.repository.loadSnapshot()
        #expect(try M3NativeWire.digest(after) != M3NativeWire.digest(before))
        #expect(after.runtime?.sessionRevision != before.runtime?.sessionRevision)
        #expect(try M3NativeReceiptAuthority.plans(after, keepingLocks: true) != M3NativeReceiptAuthority.plans(before, keepingLocks: true))
        #expect(try proof.admits(snapshot: started.snapshot, storeURL: handover.repository.storeURL))
        #expect(try !handover.executionIsStale())
        #expect(!handover.staleObserved)
        advance(f)
        let ended = try handover.owner.cleanClose()
        #expect(!handover.staleObserved)
        try handover.shutdown()
        // An unchanged calendar resumes the same run.
        let again = try open(f)
        #expect(again.generation == 0)
        #expect(try again.repository.loadSnapshot() == ended.snapshot)
        try again.shutdown()
        #expect(try !names(f).contains { $0.hasSuffix(".g1") })
    }

    @Test("A stopped run is followed the same day by the day's next run, and again after that run is stopped")
    func abandonThenRestart() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let first = try open(f)
        _ = try first.owner.beginOrRecover()
        try first.shutdown()
        // Stopping a run other than the latest is refused.
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) {
            try M3IsolatedLegacyHandover.abandon(executor: f.admission, source: f.repository,
                                                 day: f.first.storageKey, generation: 1, at: f.clock.now)
        }
        try M3IsolatedLegacyHandover.abandon(executor: f.admission, source: f.repository,
                                             day: f.first.storageKey, generation: 0, at: f.clock.now)
        #expect(try latest(f)?.status == .abandoned)
        for generation in 1...2 {
            advance(f, 60)
            let next = try open(f)
            #expect(next.generation == generation)
            _ = try next.owner.beginOrRecover()
            try next.shutdown()
            let running = try #require(try latest(f))
            #expect(running.status == .running && running.generation == generation)
            try M3IsolatedLegacyHandover.abandon(executor: f.admission, source: f.repository,
                                                 day: f.first.storageKey, at: f.clock.now)
            #expect(try latest(f)?.status == .abandoned)
        }
        let names = try names(f)
        for suffix in [f.first.storageKey, f.first.storageKey + ".g1", f.first.storageKey + ".g2"] {
            #expect(names.contains("native-abandoned-" + suffix + ".json"))
            #expect(names.contains("native-day-" + suffix))
        }
    }

    @Test("A run left running on a calendar that has since changed is stopped, and the day's next run follows the change")
    func runningOnChangedCalendar() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let first = try open(f)
        let begun = try first.owner.beginOrRecover()
        try first.shutdown()
        // Unchanged, the running day resumes as a relaunch does.
        let same = try open(f)
        #expect(same.generation == 0)
        try same.shutdown()
        try edit(f, startMinute: 120)
        advance(f, 60)
        let next = try open(f)
        #expect(next.generation == 1)
        try next.shutdown()
        #expect(try names(f).contains("native-abandoned-" + f.first.storageKey + ".json"))
        #expect(try latest(f)?.status == .unstarted)
        // The stopped run's records are kept as they were.
        let read = try #require(try StorageRootAdmission.join(
            at: f.admission.calendarDirectory.appending(path: "native-day-" + f.first.storageKey), role: .command))
        defer { try? read.close() }
        #expect(try CoreDataM3DataRepository.recordedCalendarSnapshot(admission: read) == begun.snapshot)
    }

    private struct InjectedFault: Error {}

    @Test("Clear History removes every run of a day, reports runs it cannot remove or flush to disk, and a retry finishes")
    func retireEveryRun() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        defer {
            M3IsolatedLegacyHandover.retiredRemovalFailureForTesting = nil
            M3IsolatedLegacyHandover.retiredSyncFailureForTesting = nil
            M3IsolatedLegacyHandover.retiredDeviceFlushFailureForTesting = nil
        }
        try writeLegacy(f)
        // Run 0 exits cleanly, run 1 follows an edit and exits cleanly, run 2 follows another edit and is stopped.
        for generation in 0...2 {
            if generation > 0 { try edit(f, startMinute: 60 * generation) }
            advance(f, 60)
            let run = try open(f)
            #expect(run.generation == generation)
            _ = try run.owner.beginOrRecover()
            advance(f)
            if generation < 2 { _ = try run.owner.cleanClose() }
            try run.shutdown()
        }
        try M3IsolatedLegacyHandover.abandon(executor: f.admission, source: f.repository,
                                             day: f.first.storageKey, generation: 2, at: f.clock.now)
        let parent = f.admission.calendarDirectory
        let scope = try f.admission.isolatedCalendarScope(for: f.repository)
        let stamp = try #require(f.repository.rootAdmission?.stamp)
        func retire() throws -> Int {
            try M3IsolatedLegacyHandover.retireHistory(in: parent, source: stamp, executorScope: scope, cutoff: f.midnight)
        }
        // Every run is renamed out of the calendar, then removing their files fails.
        M3IsolatedLegacyHandover.retiredRemovalFailureForTesting = { _ in throw InjectedFault() }
        #expect(throws: M3IsolatedLegacyHandover.RetiredHistoryResidue.self) { _ = try retire() }
        var names = try names(f)
        #expect(!names.contains { $0.hasPrefix("native-day-") || $0.hasPrefix("native-link-") })
        #expect(names.filter { $0.hasPrefix("retired-history-") }.count == 3)
        #expect(names.contains("native-abandoned-" + f.first.storageKey + ".g2.json"))
        #expect(try latest(f) == nil)

        // The files are removed, then flushing the removals to the drive fails.
        M3IsolatedLegacyHandover.retiredRemovalFailureForTesting = nil
        M3IsolatedLegacyHandover.retiredDeviceFlushFailureForTesting = { _ in throw InjectedFault() }
        #expect(throws: M3IsolatedLegacyHandover.RetiredHistoryResidue.self) { _ = try retire() }
        names = try self.names(f)
        #expect(!names.contains { $0.hasPrefix("retired-history-") || $0.hasPrefix("native-abandoned-") })

        // A retry flushes the calendar folder and completes.
        var flushed: [String] = []
        M3IsolatedLegacyHandover.retiredDeviceFlushFailureForTesting = { flushed.append($0.standardizedFileURL.path) }
        M3IsolatedLegacyHandover.retiredSyncFailureForTesting = { flushed.append($0.standardizedFileURL.path) }
        #expect(try retire() == 0)
        #expect(flushed == [parent.standardizedFileURL.path, parent.standardizedFileURL.path])
        #expect(try self.names(f).filter { $0.hasPrefix("native-") || $0.hasPrefix("retired-") }.isEmpty)
    }

    @Test("A day recorded with a version 1 link stays readable, resumes, is followed by a next run, and is retired with it")
    func versionOneLink() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let first = try open(f)
        _ = try first.owner.beginOrRecover()
        advance(f)
        let ended = try first.owner.cleanClose()
        try first.shutdown()
        // As builds before same-day runs wrote it: no run number, and the whole calendar's digest.
        let url = f.admission.calendarDirectory.appending(path: "native-link-" + f.first.storageKey + ".json")
        let current = try link(f, f.first.storageKey)
        let legacy = M3IsolatedLegacyHandover.Link(version: 1, day: current.day, source: current.source,
            destination: current.destination, sourceDigest: try M3NativeWire.digest(f.repository.loadSnapshot()),
            seedDigest: current.seedDigest)
        try M3NativeWire.encode(legacy).write(to: url, options: .atomic)
        let keys = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]).keys
        #expect(Set(keys) == ["version", "day", "source", "destination", "sourceDigest", "seedDigest"])

        let prior = try #require(try latest(f))
        #expect(prior.status == .cleanExit && prior.generation == 0 && prior.snapshot == ended.snapshot)
        let again = try open(f)
        #expect(again.generation == 0)
        try again.shutdown()
        #expect(try link(f, f.first.storageKey) == legacy)

        try edit(f, startMinute: 90)
        advance(f, 60)
        let next = try open(f)
        #expect(next.generation == 1)
        #expect(try link(f, f.first.storageKey + ".g1").predecessor == legacy.destination)
        _ = try next.owner.beginOrRecover()
        advance(f)
        _ = try next.owner.cleanClose()
        try next.shutdown()
        #expect(try latest(f)?.generation == 1)

        let scope = try f.admission.isolatedCalendarScope(for: f.repository)
        let stamp = try #require(f.repository.rootAdmission?.stamp)
        #expect(try M3IsolatedLegacyHandover.retireHistory(in: f.admission.calendarDirectory, source: stamp,
                                                           executorScope: scope, cutoff: f.midnight) == 2)
        #expect(try latest(f) == nil)
    }

    @Test("Live intents, unclean process state, pause, maintenance and unknown legacy wire refuse before creating any successor",
          arguments: ["active", "unclean", "paused", "reset", "history", "unknown"])
    func refused(_ scenario: String) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        try writeLegacy(f, lifecycle: scenario == "unclean" ? .running : .orderlyShutdown,
                        active: scenario == "active", paused: scenario == "paused")
        let root = try #require(f.scope.isolatedDataRoot)
        if scenario == "reset" || scenario == "history" {
            let name = scenario == "reset" ? "reset-in-progress-v1.json" : "history-recovery-manifest-v1.json"
            try Data("pending".utf8).write(to: root.appending(path: name))
        }
        if scenario == "unknown" {
            let s = try f.repository.loadSnapshot(), r = try #require(s.runtime)
            let bytes = try #require(r.session)
            var value = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            value["futureField"] = true
            try f.repository.install(.init(plannedOccurrences: s.plannedOccurrences, actualIntervals: s.actualIntervals,
                runtime: .init(deviceID: r.deviceID, configuration: r.configuration,
                    session: try JSONSerialization.data(withJSONObject: value), onboarding: r.onboarding,
                    activeExecutionID: r.activeExecutionID, sessionRevision: r.sessionRevision),
                quarantine: [], planDocuments: s.planDocuments, deviceIdentities: s.deviceIdentities))
        }
        let files = try f.bytes()
        #expect(throws: (any Error).self) { _ = try open(f) }
        #expect(try f.bytes() == files)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)
        #expect(!names.contains { $0.hasPrefix("native-day-") || $0.hasPrefix("native-link-") })
    }
}
#endif
