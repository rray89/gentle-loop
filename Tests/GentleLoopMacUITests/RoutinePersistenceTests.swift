import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Routine persistence")
struct RoutinePersistenceTests {
    @Test("Routine workday and pending occurrence round-trip atomically")
    func routineStateRoundTrips() throws {
        let fixture = makeRoutineFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let store = FileSessionSnapshotStore(url: location)
        let snapshot = SessionSnapshot(
            state: fixture.state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )

        try store.save(snapshot)
        let loaded = try #require(try store.load())

        #expect(loaded == snapshot)
        #expect(
            loaded.state.pendingRoutineRest?.id
                == fixture.occurrenceID
        )
        #expect(
            loaded.state.currentWorkdayInstanceID
                == fixture.workdayID
        )
    }

    @Test("A schema-one snapshot migrates with safe routine defaults")
    func schemaOneSnapshotMigrates() throws {
        let fixture = makeRoutineFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let legacyState = SessionState(
            activeIntent: nil,
            automation: .paused(until: .indefinitely),
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )
        let current = SessionSnapshot(
            state: legacyState,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: "America/Vancouver"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(current)
        var object = try #require(
            JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        )
        object["schemaVersion"] = 1
        var state = try #require(object["state"] as? [String: Any])
        for key in [
            "routineCadenceSequence",
            "workdayInstances",
            "currentWorkdayInstanceID",
            "pendingRoutineRest",
            "activeRoutineRest",
            "completedRoutineOccurrences",
        ] {
            state.removeValue(forKey: key)
        }
        object["state"] = state
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        try FileManager.default.createDirectory(
            at: location.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try legacyData.write(to: location, options: .atomic)

        let loaded = try #require(
            try FileSessionSnapshotStore(url: location).load()
        )

        #expect(
            loaded.schemaVersion
                == SessionSnapshot.currentSchemaVersion
        )
        #expect(loaded.state.routineCompletedFocusCount == 2)
        #expect(loaded.state.routineCadenceSequence == 0)
        #expect(loaded.state.workdayInstances.isEmpty)
        #expect(loaded.state.pendingRoutineRest == nil)
    }

    @Test("Schema four routine state migrates new protection metadata")
    func schemaFourRoutineProtectionMigrates() throws {
        let fixture = makeRoutineFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let snapshot = SessionSnapshot(
            state: fixture.state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(snapshot)
        var root = try #require(
            JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        )
        root["schemaVersion"] = 4
        var state = try #require(root["state"] as? [String: Any])
        state.removeValue(forKey: "protectionSuppression")
        var pending = try #require(
            state["pendingRoutineRest"] as? [String: Any]
        )
        pending.removeValue(forKey: "pendingProtectionConfidence")
        state["pendingRoutineRest"] = pending
        root["state"] = state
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
        #expect(
            loaded.state.pendingRoutineRest?
                .pendingProtectionConfidence == nil
        )
        #expect(loaded.state.protectionSuppression == nil)
    }

    @Test("An orphaned active routine occurrence is rejected")
    func orphanedActiveOccurrenceIsRejected() {
        let fixture = makeRoutineFixture()
        var invalidState = fixture.state
        invalidState.pendingRoutineRest = nil
        invalidState.activeRoutineRest = fixture.state.pendingRoutineRest
        let snapshot = SessionSnapshot(
            state: invalidState,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let store = FileSessionSnapshotStore(url: temporaryLocation())

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try store.save(snapshot)
        }
    }

    @Test("An unclean launch closes a pending-only routine occurrence")
    func uncleanLaunchClosesPendingOccurrence() throws {
        let fixture = makeRoutineFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let store = FileSessionSnapshotStore(url: location)
        try store.save(SessionSnapshot(
            state: fixture.state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let launchReading = ClockReading(
            wallTime: fixture.reading.wallTime.addingTimeInterval(600),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 10
            )
        )

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: store,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        #expect(coordinator.launchState.pendingRoutineRest == nil)
        #expect(
            coordinator.launchState.completedRoutineOccurrences.last?
                .occurrence.id == fixture.occurrenceID
        )
        #expect(
            coordinator.launchState.completedRoutineOccurrences.last?
                .endedAt == fixture.reading.wallTime
        )
        #expect(
            coordinator.launchState.completedRoutineOccurrences.last?
                .reason == .uncleanExit
        )
    }

    @Test("An unclean launch preserves a protected routine deadline")
    func uncleanLaunchPreservesProtectedPendingOccurrence() throws {
        let fixture = makeRoutineFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var state = fixture.state
        let pending = try #require(state.pendingRoutineRest)
        state.pendingRoutineRest = pending.awaitingProtection(.blocked)
        let store = FileSessionSnapshotStore(url: location)
        try store.save(SessionSnapshot(
            state: state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let launchReading = ClockReading(
            wallTime: fixture.reading.wallTime.addingTimeInterval(120),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 10
            )
        )

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: store,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        #expect(
            coordinator.launchState.pendingRoutineRest
                == state.pendingRoutineRest
        )
        #expect(
            coordinator.launchState.completedRoutineOccurrences.isEmpty
        )
    }

    @Test("A current-schema snapshot missing a routine key is rejected")
    func missingCurrentRoutineKeyIsRejected() throws {
        let fixture = makeRoutineFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let store = FileSessionSnapshotStore(url: location)
        try store.save(SessionSnapshot(
            state: fixture.state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let data = try Data(contentsOf: location)
        var root = try #require(
            JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        )
        var state = try #require(root["state"] as? [String: Any])
        state.removeValue(forKey: "routineLogicalWorkdayID")
        root["state"] = state
        try JSONSerialization.data(withJSONObject: root)
            .write(to: location, options: .atomic)

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try store.load()
        }
    }

    @Test("A completed rest intent must match its routine outcome")
    func mismatchedRoutineOutcomeIsRejected() {
        let fixture = makeRoutineFixture()
        let occurrence = fixture.state.pendingRoutineRest!
        let intent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt:
                    fixture.reading.wallTime.addingTimeInterval(-60),
                continuousStartedAt:
                    fixture.reading.continuousTime,
                plannedDuration: occurrence.plannedDuration
            ),
            workdayInstanceID: fixture.workdayID,
            routineOccurrenceID: occurrence.id
        )
        var invalidState = fixture.state
        invalidState.pendingRoutineRest = nil
        invalidState.completedIntents = [
            CompletedIntent(
                intent: intent,
                endedAt: fixture.reading.wallTime,
                reason: .endedEarly
            ),
        ]
        invalidState.completedRoutineOccurrences = [
            CompletedRoutineOccurrence(
                occurrence: occurrence,
                endedAt: fixture.reading.wallTime,
                reason: .completed
            ),
        ]
        let store = FileSessionSnapshotStore(url: temporaryLocation())

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try store.save(SessionSnapshot(
                state: invalidState,
                lastDurableObservation: fixture.reading,
                greatestTrustedWallTime: fixture.reading.wallTime,
                processLifecycle: .running,
                timeZoneIdentifier: "America/Vancouver"
            ))
        }
    }

    private func makeRoutineFixture() -> (
        state: SessionState,
        reading: ClockReading,
        workdayID: UUID,
        occurrenceID: UUID
    ) {
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 200_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000701"
                )!,
                seconds: 1_000
            )
        )
        let workdayID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000702"
        )!
        let logicalID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000703"
        )!
        let occurrenceID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000704"
        )!
        let match = WorkWindowMatch(
            ruleID: UUID(
                uuidString: "00000000-0000-0000-0000-000000000705"
            )!,
            ruleRevision: 4,
            localDayKey: "1970-01-03",
            startAt: reading.wallTime.addingTimeInterval(-3_600),
            endAt: reading.wallTime.addingTimeInterval(3_600),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -28_800
        )
        let instance = WorkdayInstance(
            id: workdayID,
            logicalWorkdayID: logicalID,
            match: match
        )
        let pending = RoutineRestOccurrence(
            id: occurrenceID,
            revision: 1,
            workdayInstanceID: workdayID,
            logicalWorkdayID: logicalID,
            cadenceSequence: 2,
            kind: .short,
            plannedDuration: 600,
            scheduledStartAt: reading.wallTime.addingTimeInterval(300),
            latestStartAt: reading.wallTime.addingTimeInterval(600),
            totalSnoozedDuration: 300,
            totalExtendedDuration: 0
        )
        return (
            state: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 2,
                routineCadenceSequence: 2,
                routineLogicalWorkdayID: logicalID,
                workdayInstances: [instance],
                currentWorkdayInstanceID: workdayID,
                pendingRoutineRest: pending,
                activeRoutineRest: nil,
                completedRoutineOccurrences: [],
                commandResultsByID: [:]
            ),
            reading: reading,
            workdayID: workdayID,
            occurrenceID: occurrenceID
        )
    }

    private func temporaryLocation() -> URL {
        FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-routine-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
            .appending(
                path: "session.json",
                directoryHint: .notDirectory
            )
    }
}
