import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("History persistence")
struct HistoryPersistenceTests {
    @Test("Presence history round-trips in the current schema")
    func historyRoundTrips() throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let snapshot = fixture.snapshot(
            lifecycle: .running,
            lastObservedAt: fixture.date(150)
        )
        let store = FileSessionSnapshotStore(url: location)

        try store.save(snapshot)
        let loaded = try #require(try store.load())

        #expect(SessionSnapshot.currentSchemaVersion == 6)
        #expect(loaded == snapshot)
        #expect(loaded.state.presenceTransitions.count == 1)
    }

    @Test("Schema three migrates with empty presence history")
    func schemaThreeMigrates() throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var state = fixture.state
        state.presenceTransitions = []
        let snapshot = fixture.snapshot(
            state: state,
            lifecycle: .orderlyShutdown,
            lastObservedAt: fixture.date(150)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(snapshot)
        var root = try #require(
            JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        )
        root["schemaVersion"] = 3
        var legacyState = try #require(
            root["state"] as? [String: Any]
        )
        legacyState.removeValue(forKey: "presenceTransitions")
        legacyState.removeValue(forKey: "historyRetentionPolicy")
        legacyState.removeValue(forKey: "historyDeletionAt")
        root["state"] = legacyState
        try FileManager.default.createDirectory(
            at: location.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: root)
            .write(to: location, options: .atomic)

        let loaded = try #require(
            try FileSessionSnapshotStore(url: location).load()
        )

        #expect(loaded.schemaVersion == 6)
        #expect(loaded.state.presenceTransitions.isEmpty)
        #expect(loaded.state.historyRetentionPolicy == .ninetyDays)
    }

    @Test("Orphaned presence transitions are rejected")
    func orphanedTransitionIsRejected() {
        let fixture = Fixture()
        var state = fixture.state
        state.presenceTransitions = [
            PresenceTransition(
                id: UUID(),
                workdayInstanceID: UUID(),
                at: fixture.date(120),
                bucket: .activeUse
            ),
        ]
        let snapshot = fixture.snapshot(
            state: state,
            lifecycle: .running,
            lastObservedAt: fixture.date(150)
        )

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try FileSessionSnapshotStore(
                url: temporaryLocation()
            ).save(snapshot)
        }
    }

    @Test("Coordinator records observation transitions atomically")
    func coordinatorRecordsObservation() async throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let fileStore = FileSessionSnapshotStore(url: location)
        var initial = fixture.state
        initial.presenceTransitions = []
        let launch = fixture.reading(at: 100)
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: launch,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let transitionID = UUID()

        try await coordinator.recordPresence(
            .activeUse,
            workdayInstanceID: fixture.workday.id,
            at: fixture.reading(at: 120),
            id: transitionID
        )

        let persisted = try #require(try fileStore.load())
        #expect(persisted.state.presenceTransitions == [
            PresenceTransition(
                id: transitionID,
                workdayInstanceID: fixture.workday.id,
                at: fixture.date(120),
                bucket: .activeUse
            ),
        ])
        #expect(
            persisted.lastDurableObservation == fixture.reading(at: 120)
        )
    }

    @Test("Orderly shutdown closes the open bucket as Unknown")
    func orderlyShutdownClosesObservation() async throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let fileStore = FileSessionSnapshotStore(url: location)
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: fixture.state,
            launchReading: fixture.reading(at: 100),
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        try await coordinator.markOrderlyShutdown(
            at: fixture.reading(at: 180),
            timeZoneIdentifier: "America/Vancouver",
            transitionID: UUID()
        )

        let persisted = try #require(try fileStore.load())
        #expect(persisted.processLifecycle == .orderlyShutdown)
        #expect(persisted.state.presenceTransitions.last?.bucket == .unknown)
        #expect(
            persisted.state.presenceTransitions.last?.at
                == fixture.date(180)
        )
    }

    @Test("Provisional presence backfill commits atomically")
    func coordinatorBackfillsObservation() async throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let fileStore = FileSessionSnapshotStore(url: location)
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: fixture.state,
            launchReading: fixture.reading(at: 100),
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        try await coordinator.recordPresence(
            .breakScreenVisible,
            workdayInstanceID: fixture.workday.id,
            at: fixture.reading(at: 150),
            id: UUID()
        )
        let awayID = UUID()

        try await coordinator.backfillPresence(
            .away,
            workdayInstanceID: fixture.workday.id,
            from: fixture.date(130),
            through: fixture.reading(at: 180),
            id: awayID
        )

        let persisted = try #require(try fileStore.load())
        #expect(
            persisted.state.presenceTransitions.map(\.bucket)
                == [.activeUse, .away]
        )
        #expect(persisted.state.presenceTransitions.last?.id == awayID)
        #expect(persisted.state.presenceTransitions.last?.at == fixture.date(130))
        #expect(
            persisted.lastDurableObservation == fixture.reading(at: 180)
        )
    }

    @Test("Unclean relaunch makes the unobserved gap Unknown")
    func uncleanRelaunchClosesObservation() throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let fileStore = FileSessionSnapshotStore(url: location)
        try fileStore.save(fixture.snapshot(
            lifecycle: .running,
            lastObservedAt: fixture.date(150)
        ))

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: fixture.state,
            launchReading: fixture.reading(at: 240),
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        #expect(
            coordinator.launchState.presenceTransitions.last?.bucket
                == .unknown
        )
        #expect(
            coordinator.launchState.presenceTransitions.last?.at
                == fixture.date(150)
        )
    }

    @Test("Shutdown at an existing boundary preserves its real bucket")
    func equalShutdownBoundaryPreservesObservation() async throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var state = fixture.state
        state.presenceTransitions = [
            PresenceTransition(
                id: UUID(),
                workdayInstanceID: fixture.workday.id,
                at: fixture.workday.endAt,
                bucket: .activeUse
            ),
        ]
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: FileSessionSnapshotStore(url: location),
            initialState: state,
            launchReading: fixture.reading(at: 100),
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        try await coordinator.markOrderlyShutdown(
            at: fixture.reading(at: 4_000),
            timeZoneIdentifier: "America/Vancouver",
            transitionID: UUID()
        )

        #expect(
            await coordinator.state.presenceTransitions.map(\.bucket)
                == [.activeUse]
        )
    }

    @Test("A forward launch-clock jump cannot prune retained history")
    func forwardClockJumpDoesNotPruneHistory() throws {
        let fixture = Fixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let fileStore = FileSessionSnapshotStore(url: location)
        var persistedState = fixture.state
        persistedState.currentWorkdayInstanceID = nil
        persistedState.routineLogicalWorkdayID = nil
        try fileStore.save(fixture.snapshot(
            state: persistedState,
            lifecycle: .orderlyShutdown,
            lastObservedAt: fixture.date(180)
        ))
        let future = fixture.reading(at: 400 * 24 * 60 * 60)

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: future,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        #expect(coordinator.launchState.workdayInstances.count == 1)
        #expect(
            coordinator.launchState.workdayInstances.first?.id
                == fixture.workday.id
        )
    }

    @Test("A presence commit failure does not disable user commands")
    @MainActor
    func presenceFailureDoesNotBlockActions() async throws {
        let fixture = Fixture()
        var initialState = fixture.state
        initialState.automation = .paused(until: .indefinitely)
        initialState.presenceTransitions = []
        let snapshotStore = OneShotPresenceFailingSnapshotStore()
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: snapshotStore,
            initialState: initialState,
            launchReading: fixture.reading(at: 100),
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        snapshotStore.failNextSave()
        let now = fixture.reading(at: 120)
        let timeZone = try #require(
            TimeZone(identifier: "America/Vancouver")
        )
        let appStore = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: try TodayTimelineSeedFactory.empty(
                axisStart: fixture.workday.startAt,
                axisEnd: fixture.workday.endAt,
                at: now.wallTime
            ),
            timeZone: timeZone,
            clock: { now },
            observationPresence: { .active },
            makeID: UUID.init
        )

        _ = await appStore.send(.startFocus)

        #expect(appStore.sessionState.activeIntent?.kind == .focus)
        #expect(appStore.sessionState.presenceTransitions.isEmpty)
    }
}

private enum InjectedSnapshotFailure: Error {
    case saveFailed
}

private final class OneShotPresenceFailingSnapshotStore:
    SessionSnapshotStoring,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var snapshot: SessionSnapshot?
    private var shouldFailNextSave = false

    func load() throws -> SessionSnapshot? {
        lock.withLock {
            snapshot
        }
    }

    func save(_ snapshot: SessionSnapshot) throws {
        try lock.withLock {
            if shouldFailNextSave {
                shouldFailNextSave = false
                throw InjectedSnapshotFailure.saveFailed
            }
            self.snapshot = snapshot
        }
    }

    func failNextSave() {
        lock.withLock {
            shouldFailNextSave = true
        }
    }
}

private struct Fixture {
    let scopeID = UUID()
    let workday: WorkdayInstance
    let state: SessionState
    private let base = Date(timeIntervalSince1970: 1_753_776_000)

    init() {
        let workdayID = UUID()
        let logicalID = UUID()
        workday = WorkdayInstance(
            id: workdayID,
            logicalWorkdayID: logicalID,
            ruleID: UUID(),
            ruleRevision: 0,
            lineageSegment: 0,
            localDayKey: "2026-07-29",
            startAt: Date(timeIntervalSince1970: 1_753_776_000),
            endAt: Date(timeIntervalSince1970: 1_753_779_600),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
        state = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: logicalID,
            workdayInstances: [workday],
            currentWorkdayInstanceID: workdayID,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            presenceTransitions: [
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: workdayID,
                    at: Date(timeIntervalSince1970: 1_753_776_100),
                    bucket: .activeUse
                ),
            ],
            commandResultsByID: [:]
        )
    }

    func date(_ seconds: TimeInterval) -> Date {
        base.addingTimeInterval(seconds)
    }

    func reading(at seconds: TimeInterval) -> ClockReading {
        ClockReading(
            wallTime: date(seconds),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: seconds
            )
        )
    }

    func snapshot(
        state: SessionState? = nil,
        lifecycle: SessionProcessLifecycle,
        lastObservedAt: Date
    ) -> SessionSnapshot {
        let seconds = lastObservedAt.timeIntervalSince(base)
        let observation = reading(at: seconds)
        return SessionSnapshot(
            state: state ?? self.state,
            lastDurableObservation: observation,
            greatestTrustedWallTime: observation.wallTime,
            processLifecycle: lifecycle,
            timeZoneIdentifier: "America/Vancouver"
        )
    }
}

private func temporaryLocation() -> URL {
    FileManager.default.temporaryDirectory
        .appending(
            path: "gentle-loop-history-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        .appending(
            path: "session-v1.json",
            directoryHint: .notDirectory
        )
}
