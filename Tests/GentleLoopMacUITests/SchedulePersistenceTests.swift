import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Schedule persistence")
struct SchedulePersistenceTests {
    @Test("Schedule occurrence state round-trips in current schema")
    func scheduleStateRoundTrips() throws {
        let fixture = makeFixture()
        var state = fixture.state
        state.pendingScheduleOccurrence =
            PendingScheduleOccurrence(
                occurrence: fixture.occurrence,
                revision: 3,
                reason: .protectionBlocked,
                eligibleAt:
                    fixture.occurrence.graceEndsAt,
                totalProtectionDeferredDuration: 300
            )
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        let snapshot = SessionSnapshot(
            state: state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let store = FileSessionSnapshotStore(url: location)

        try store.save(snapshot)
        let loaded = try #require(try store.load())

        #expect(SessionSnapshot.currentSchemaVersion == 6)
        #expect(loaded == snapshot)
        #expect(
            loaded.state.pendingScheduleOccurrence?.occurrence.id
                == fixture.occurrence.id
        )
        #expect(
            loaded.state.pendingScheduleOccurrence?.revision == 3
        )
        #expect(
            loaded.state.pendingScheduleOccurrence?
                .totalProtectionDeferredDuration == 300
        )
    }

    @Test("Schema four pending schedules migrate protection defaults")
    func schemaFourPendingScheduleMigrates() throws {
        let fixture = makeFixture()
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
        var state = try #require(
            root["state"] as? [String: Any]
        )
        var pending = try #require(
            state["pendingScheduleOccurrence"]
                as? [String: Any]
        )
        pending.removeValue(forKey: "revision")
        pending.removeValue(
            forKey: "totalProtectionDeferredDuration"
        )
        state["pendingScheduleOccurrence"] = pending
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
            loaded.state.pendingScheduleOccurrence?.revision == 0
        )
        #expect(
            loaded.state.pendingScheduleOccurrence?
                .totalProtectionDeferredDuration == 0
        )
    }

    @Test("A schema-two snapshot migrates with safe schedule defaults")
    func schemaTwoMigrates() throws {
        let fixture = makeFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var legacyState = fixture.state
        legacyState.pendingScheduleOccurrence = nil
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
        var root = try #require(
            JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        )
        root["schemaVersion"] = 2
        var state = try #require(root["state"] as? [String: Any])
        for key in [
            "pendingScheduleOccurrence",
            "activeScheduleOccurrence",
            "completedScheduleOccurrences",
            "lastScheduleEvaluationAt",
        ] {
            state.removeValue(forKey: key)
        }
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
        #expect(loaded.state.pendingScheduleOccurrence == nil)
        #expect(loaded.state.activeScheduleOccurrence == nil)
        #expect(loaded.state.completedScheduleOccurrences.isEmpty)
        #expect(loaded.state.lastScheduleEvaluationAt == nil)
    }

    @Test("An active scheduled intent must match its occurrence")
    func mismatchedActiveOccurrenceIsRejected() {
        let fixture = makeFixture()
        let otherOccurrence = ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: UUID(),
                ruleRevision: 0,
                logicalLocalDate: "1970-01-03"
            ),
            kind: .focus,
            startPolicy: .autoStart,
            scheduledStartAt:
                fixture.occurrence.scheduledStartAt,
            scheduledEndAt:
                fixture.occurrence.scheduledEndAt,
            graceEndsAt: fixture.occurrence.graceEndsAt,
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -28_800
        )
        var state = fixture.state
        state.pendingScheduleOccurrence = nil
        state.activeScheduleOccurrence = otherOccurrence
        state.activeIntent = scheduledIntent(
            occurrence: fixture.occurrence,
            reading: fixture.reading
        )

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try FileSessionSnapshotStore(
                url: temporaryLocation()
            ).save(SessionSnapshot(
                state: state,
                lastDurableObservation: fixture.reading,
                greatestTrustedWallTime: fixture.reading.wallTime,
                processLifecycle: .running,
                timeZoneIdentifier: "America/Vancouver"
            ))
        }
    }

    @Test("An extended scheduled rest remains a valid active occurrence")
    func extendedScheduledRestRoundTrips() throws {
        let fixture = makeFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var state = fixture.state
        state.pendingScheduleOccurrence = nil
        state.activeScheduleOccurrence = fixture.occurrence
        state.activeIntent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .schedule,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: fixture.reading.wallTime,
                continuousStartedAt:
                    fixture.reading.continuousTime,
                plannedDuration: 900
            ),
            workdayInstanceID: nil,
            routineOccurrenceID: nil,
            scheduleOccurrenceID: fixture.occurrence.id,
            totalExtendedDuration: 300
        )
        let snapshot = SessionSnapshot(
            state: state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let store = FileSessionSnapshotStore(url: location)

        try store.save(snapshot)
        let loaded = try #require(try store.load())

        #expect(
            loaded.state.activeIntent?.totalExtendedDuration == 300
        )
        #expect(
            loaded.state.activeScheduleOccurrence?.id
                == fixture.occurrence.id
        )
    }

    @Test("A completed logical slot cannot also remain pending")
    func completedLogicalSlotRejectsAliasedPendingRevision() {
        let fixture = makeFixture()
        var state = fixture.state
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: priorRevision(of: fixture.occurrence),
                endedAt: fixture.reading.wallTime,
                reason: .skipped
            ),
        ]

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try FileSessionSnapshotStore(
                url: temporaryLocation()
            ).save(SessionSnapshot(
                state: state,
                lastDurableObservation: fixture.reading,
                greatestTrustedWallTime: fixture.reading.wallTime,
                processLifecycle: .orderlyShutdown,
                timeZoneIdentifier: "America/Vancouver"
            ))
        }
    }

    @Test("A completed logical slot cannot also remain active")
    func completedLogicalSlotRejectsAliasedActiveRevision() {
        let fixture = makeFixture()
        var state = fixture.state
        state.pendingScheduleOccurrence = nil
        state.activeScheduleOccurrence = fixture.occurrence
        state.activeIntent = scheduledIntent(
            occurrence: fixture.occurrence,
            reading: fixture.reading
        )
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: priorRevision(of: fixture.occurrence),
                endedAt: fixture.reading.wallTime,
                reason: .skipped
            ),
        ]

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try FileSessionSnapshotStore(
                url: temporaryLocation()
            ).save(SessionSnapshot(
                state: state,
                lastDurableObservation: fixture.reading,
                greatestTrustedWallTime: fixture.reading.wallTime,
                processLifecycle: .orderlyShutdown,
                timeZoneIdentifier: "America/Vancouver"
            ))
        }
    }

    @Test("Relaunch rejects a persisted completed and pending slot alias")
    func relaunchRejectsPersistedPendingSlotAlias() throws {
        let fixture = makeFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var state = fixture.state
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: priorRevision(of: fixture.occurrence),
                endedAt: fixture.reading.wallTime,
                reason: .skipped
            ),
        ]
        try writeRawSnapshot(
            state: state,
            fixture: fixture,
            to: location
        )

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try FileSessionSnapshotStore(url: location).load()
        }
    }

    @Test("Relaunch rejects a persisted completed and active slot alias")
    func relaunchRejectsPersistedActiveSlotAlias() throws {
        let fixture = makeFixture()
        let location = temporaryLocation()
        defer {
            try? FileManager.default.removeItem(
                at: location.deletingLastPathComponent()
            )
        }
        var state = fixture.state
        state.pendingScheduleOccurrence = nil
        state.activeScheduleOccurrence = fixture.occurrence
        state.activeIntent = scheduledIntent(
            occurrence: fixture.occurrence,
            reading: fixture.reading
        )
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: priorRevision(of: fixture.occurrence),
                endedAt: fixture.reading.wallTime,
                reason: .skipped
            ),
        ]
        try writeRawSnapshot(
            state: state,
            fixture: fixture,
            to: location
        )

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try FileSessionSnapshotStore(url: location).load()
        }
    }

    @Test("An unclean launch terminalizes a pending schedule occurrence")
    func uncleanLaunchClosesPendingSchedule() throws {
        let fixture = makeFixture()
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
            wallTime: fixture.reading.wallTime.addingTimeInterval(60),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 10
            )
        )

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: store,
            initialState: emptyState(),
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        #expect(
            coordinator.launchState.pendingScheduleOccurrence == nil
        )
        #expect(
            coordinator.launchState.completedScheduleOccurrences.last?
                .occurrence.id == fixture.occurrence.id
        )
        #expect(
            coordinator.launchState.completedScheduleOccurrences.last?
                .reason == .uncleanExit
        )
    }

    @Test("An orderly relaunch preserves a pending schedule occurrence")
    func orderlyLaunchPreservesPendingSchedule() throws {
        let fixture = makeFixture()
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
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let launchReading = ClockReading(
            wallTime: fixture.reading.wallTime.addingTimeInterval(60),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 10
            )
        )

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: store,
            initialState: emptyState(),
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )

        #expect(
            coordinator.launchState.pendingScheduleOccurrence?
                .occurrence.id == fixture.occurrence.id
        )
        #expect(
            coordinator.launchState.completedScheduleOccurrences.isEmpty
        )
    }

    @Test("A current snapshot missing a schedule key is rejected")
    func missingCurrentScheduleKeyIsRejected() throws {
        let fixture = makeFixture()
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
        var root = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: location)
            ) as? [String: Any]
        )
        var state = try #require(root["state"] as? [String: Any])
        state.removeValue(forKey: "completedScheduleOccurrences")
        root["state"] = state
        try JSONSerialization.data(withJSONObject: root)
            .write(to: location, options: .atomic)

        #expect(throws: SessionSnapshotStoreError.invalidSnapshot) {
            try store.load()
        }
    }

    private func makeFixture() -> (
        state: SessionState,
        reading: ClockReading,
        occurrence: ScheduleOccurrence
    ) {
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 200_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000720"
                )!,
                seconds: 1_000
            )
        )
        let occurrence = ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000721"
                )!,
                ruleRevision: 2,
                logicalLocalDate: "1970-01-03"
            ),
            kind: .rest,
            startPolicy: .notify,
            scheduledStartAt: reading.wallTime,
            scheduledEndAt:
                reading.wallTime.addingTimeInterval(600),
            graceEndsAt:
                reading.wallTime.addingTimeInterval(300),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -28_800
        )
        var state = emptyState()
        state.pendingScheduleOccurrence = PendingScheduleOccurrence(
            occurrence: occurrence,
            reason: .awaitingConfirmation,
            eligibleAt: reading.wallTime
        )
        state.lastScheduleEvaluationAt = reading.wallTime
        return (state, reading, occurrence)
    }

    private func scheduledIntent(
        occurrence: ScheduleOccurrence,
        reading: ClockReading
    ) -> Intent {
        Intent(
            id: UUID(),
            kind: occurrence.kind.intentKind,
            source: .schedule,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime,
                continuousStartedAt: reading.continuousTime,
                plannedDuration: 600
            ),
            workdayInstanceID: nil,
            routineOccurrenceID: nil,
            scheduleOccurrenceID: occurrence.id
        )
    }

    private func priorRevision(
        of occurrence: ScheduleOccurrence
    ) -> ScheduleOccurrence {
        ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: occurrence.id.ruleID,
                ruleRevision: occurrence.id.ruleRevision - 1,
                logicalLocalDate: occurrence.id.logicalLocalDate
            ),
            kind: occurrence.kind,
            startPolicy: occurrence.startPolicy,
            scheduledStartAt: occurrence.scheduledStartAt,
            scheduledEndAt: occurrence.scheduledEndAt,
            graceEndsAt: occurrence.graceEndsAt,
            timeZoneIdentifier: occurrence.timeZoneIdentifier,
            utcOffsetAtStart: occurrence.utcOffsetAtStart
        )
    }

    private func writeRawSnapshot(
        state: SessionState,
        fixture: (
            state: SessionState,
            reading: ClockReading,
            occurrence: ScheduleOccurrence
        ),
        to location: URL
    ) throws {
        try FileManager.default.createDirectory(
            at: location.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(SessionSnapshot(
            state: state,
            lastDurableObservation: fixture.reading,
            greatestTrustedWallTime: fixture.reading.wallTime,
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: "America/Vancouver"
        )).write(to: location, options: .atomic)
    }

    private func emptyState() -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
    }

    private func temporaryLocation() -> URL {
        FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-schedule-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
            .appending(
                path: "session-v1.json",
                directoryHint: .notDirectory
            )
    }
}
