import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Session persistence")
@MainActor
struct SessionPersistenceTests {
    @Test("Live state resides in the app-specific Application Support child")
    func liveDataStoreRootUsesApplicationSupportChild() {
        let applicationSupport = URL(
            fileURLWithPath: "/Users/founder/Library/Application Support",
            isDirectory: true
        )

        let result = LiveDataStoreRoot.resolve(
            applicationSupportDirectory: applicationSupport
        )

        #expect(
            result
                == applicationSupport.appending(
                    path: "Gentle Loop",
                    directoryHint: .isDirectory
                )
        )
    }

    @Test("A durable snapshot round-trips through the atomic file store")
    func durableSnapshotRoundTrips() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-persistence-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appending(
            path: "session-v1.json",
            directoryHint: .notDirectory
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000501"
        )!
        let observation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 50_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 5_000
            )
        )
        let snapshot = SessionSnapshot(
            state: SessionState(
                activeIntent: nil,
                automation: .paused(until: .indefinitely),
                completedIntents: [],
                routineCompletedFocusCount: 2,
                commandResultsByID: [
                    UUID(
                        uuidString:
                            "00000000-0000-0000-0000-000000000502"
                    )!: .rejected(.accessSuspended),
                ]
            ),
            lastDurableObservation: observation,
            greatestTrustedWallTime: observation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let store = FileSessionSnapshotStore(url: url)

        try store.save(snapshot)

        #expect(try store.load() == snapshot)
    }

    @Test("A corrupted primary snapshot falls back to last-known-good state")
    func corruptedPrimaryFallsBackToBackup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-backup-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appending(path: "session-v1.json")
        let store = FileSessionSnapshotStore(url: url)
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000503"
        )!
        let firstObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 51_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 6_000
            )
        )
        let initial = SessionSnapshot(
            state: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 1,
                commandResultsByID: [:]
            ),
            lastDurableObservation: firstObservation,
            greatestTrustedWallTime: firstObservation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let secondObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 51_060),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 6_060
            )
        )
        let replacement = SessionSnapshot(
            state: SessionState(
                activeIntent: nil,
                automation: .paused(until: .indefinitely),
                completedIntents: [],
                routineCompletedFocusCount: 2,
                commandResultsByID: [:]
            ),
            lastDurableObservation: secondObservation,
            greatestTrustedWallTime: secondObservation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        try store.save(initial)
        try store.save(replacement)
        try Data("{not-json".utf8).write(to: url, options: .atomic)

        #expect(try store.load() == initial)
    }

    @Test("A newer primary schema is never replaced by an older backup")
    func newerPrimarySchemaDoesNotFallBack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-schema-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appending(path: "session-v1.json")
        let store = FileSessionSnapshotStore(url: url)
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000504"
        )!
        let observation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 52_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 7_000
            )
        )
        let snapshot = SessionSnapshot(
            state: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            lastDurableObservation: observation,
            greatestTrustedWallTime: observation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        try store.save(snapshot)
        try store.save(snapshot)
        let currentData = try Data(contentsOf: url)
        let currentJSON = try #require(
            String(data: currentData, encoding: .utf8)
        )
        let currentVersion = SessionSnapshot.currentSchemaVersion
        let newerVersion = currentVersion + 1
        let newerJSON = currentJSON
            .replacingOccurrences(
                of: "\"schemaVersion\":\(currentVersion)",
                with: "\"schemaVersion\":\(newerVersion)"
            )
            .replacingOccurrences(
                of: "\"running\":{}",
                with: "\"futureAutomation\":{}"
            )
        try Data(newerJSON.utf8).write(to: url, options: .atomic)

        #expect(
            throws: SessionSnapshotStoreError
                .unsupportedSchemaVersion(newerVersion)
        ) {
            try store.load()
        }
    }

    @Test("A decodable snapshot with invalid state falls back to valid backup")
    func semanticallyInvalidPrimaryFallsBackToBackup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-semantic-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appending(path: "session-v1.json")
        let store = FileSessionSnapshotStore(url: url)
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000505"
        )!
        let firstObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 53_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 8_000
            )
        )
        let backup = SessionSnapshot(
            state: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 1,
                commandResultsByID: [:]
            ),
            lastDurableObservation: firstObservation,
            greatestTrustedWallTime: firstObservation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let secondObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 53_060),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 8_060
            )
        )
        let primary = SessionSnapshot(
            state: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 2,
                commandResultsByID: [:]
            ),
            lastDurableObservation: secondObservation,
            greatestTrustedWallTime: secondObservation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        try store.save(backup)
        try store.save(primary)
        let currentData = try Data(contentsOf: url)
        let currentJSON = try #require(
            String(data: currentData, encoding: .utf8)
        )
        let invalidJSON = currentJSON.replacingOccurrences(
            of: "\"routineCompletedFocusCount\":2",
            with: "\"routineCompletedFocusCount\":-1"
        )
        try Data(invalidJSON.utf8).write(to: url, options: .atomic)

        #expect(try store.load() == backup)
    }

    @Test("An unclean launch closes the old intent at its durable observation")
    func uncleanLaunchClosesAtDurableObservation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-recovery-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let priorScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000510"
        )!
        let newScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000511"
        )!
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000512"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: priorScopeID,
                    seconds: 100
                ),
                plannedDuration: 3_000
            )
        )
        let durableObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 10_240),
            continuousTime: ContinuousClockReading(
                scopeID: priorScopeID,
                seconds: 340
            )
        )
        try fileStore.save(SessionSnapshot(
            state: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 2,
                commandResultsByID: [:]
            ),
            lastDurableObservation: durableObservation,
            greatestTrustedWallTime: durableObservation.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 12_000),
            continuousTime: ContinuousClockReading(
                scopeID: newScopeID,
                seconds: 20
            )
        )
        let recoveryCommandID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000513"
        )!

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: { recoveryCommandID }
        )

        #expect(coordinator.launchState.activeIntent == nil)
        #expect(coordinator.launchState.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: durableObservation.wallTime,
                reason: .uncleanExit
            ),
        ])
        #expect(coordinator.launchState.routineCompletedFocusCount == 2)
        #expect(
            coordinator.launchState.commandResultsByID
                == [recoveryCommandID: .applied]
        )
        let loadedSnapshot = try fileStore.load()
        let recoveredSnapshot = try #require(loadedSnapshot)
        #expect(recoveredSnapshot.state == coordinator.launchState)
        #expect(recoveredSnapshot.processLifecycle == .running)
        #expect(
            recoveredSnapshot.lastDurableObservation == launchReading
        )
        #expect(
            recoveredSnapshot.greatestTrustedWallTime
                == launchReading.wallTime
        )
    }

    @Test("An orderly relaunch preserves and reanchors an unfinished intent")
    func orderlyRelaunchReanchorsUnfinishedIntent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-orderly-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let priorScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000520"
        )!
        let newScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000521"
        )!
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000522"
            )!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: priorScopeID,
                    seconds: 100
                ),
                plannedDuration: 3_000
            )
        )
        let shutdownObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 10_240),
            continuousTime: ContinuousClockReading(
                scopeID: priorScopeID,
                seconds: 340
            )
        )
        try fileStore.save(SessionSnapshot(
            state: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 1,
                commandResultsByID: [:]
            ),
            lastDurableObservation: shutdownObservation,
            greatestTrustedWallTime: shutdownObservation.wallTime,
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 10_400),
            continuousTime: ContinuousClockReading(
                scopeID: newScopeID,
                seconds: 20
            )
        )

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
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

        let recoveredIntent = try #require(
            coordinator.launchState.activeIntent
        )
        #expect(recoveredIntent.id == intent.id)
        #expect(recoveredIntent.kind == intent.kind)
        #expect(recoveredIntent.source == intent.source)
        #expect(recoveredIntent.startedAt == intent.startedAt)
        #expect(recoveredIntent.plannedEnd == intent.plannedEnd)
        #expect(
            recoveredIntent.authoritativeRemainingDuration(
                at: launchReading
            ) == 2_600
        )
        #expect(coordinator.launchState.completedIntents.isEmpty)
    }

    @Test("A command atomically commits state and trusted clock metadata")
    func commandCommitsStateAndClockMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-command-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000530"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 20_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 100
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let commandReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 20_060),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 160
            )
        )
        let commandID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000531"
        )!
        let intentID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000532"
        )!

        let reduction = try await coordinator.process(SessionCommand(
            id: commandID,
            clock: commandReading,
            action: .startManualIntent(
                id: intentID,
                kind: .focus,
                duration: 3_000
            )
        ))

        #expect(reduction.result == .applied)
        #expect(reduction.state.activeIntent?.id == intentID)
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.state == reduction.state)
        #expect(
            persisted.state.commandResultsByID
                == [commandID: .applied]
        )
        #expect(persisted.lastDurableObservation == commandReading)
        #expect(
            persisted.greatestTrustedWallTime
                == commandReading.wallTime
        )
        #expect(persisted.processLifecycle == .running)
    }

    @Test("A checkpoint advances durable observation without changing state")
    func checkpointAdvancesOnlyDurableMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-checkpoint-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000540"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 30_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 200
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .paused(until: .indefinitely),
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let checkpointReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 30_060),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 260
            )
        )

        try await coordinator.checkpoint(
            at: checkpointReading,
            timeZoneIdentifier: "America/Toronto"
        )

        #expect(coordinator.launchState == initial)
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.state == initial)
        #expect(persisted.lastDurableObservation == checkpointReading)
        #expect(
            persisted.greatestTrustedWallTime
                == checkpointReading.wallTime
        )
        #expect(persisted.timeZoneIdentifier == "America/Toronto")
        #expect(persisted.processLifecycle == .running)
    }

    @Test("A delayed access cutoff never rolls durable time backward")
    func delayedAccessCutoffPreservesDurableObservation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-access-cutoff-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000548"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 35_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 250
            )
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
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
        let laterReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 35_120),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 370
            )
        )
        try await coordinator.checkpoint(
            at: laterReading,
            timeZoneIdentifier: "America/Vancouver"
        )
        let cutoffReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 35_060),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 310
            )
        )

        let reduction = try await coordinator.process(SessionCommand(
            id: UUID(),
            clock: cutoffReading,
            action: .restrictAccess(reason: .entitlementExpired)
        ))

        #expect(reduction.result == .applied)
        #expect(
            reduction.state.automation
                == .suspendedForAccess
        )
        #expect(
            await coordinator.lastDurableObservation
                == laterReading
        )
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.lastDurableObservation == laterReading)
        #expect(
            persisted.greatestTrustedWallTime
                == laterReading.wallTime
        )
    }

    @Test("Orderly shutdown commits its observation and lifecycle marker")
    func orderlyShutdownCommitsLifecycleMarker() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-shutdown-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000550"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 40_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 300
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let shutdownReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 40_030),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 330
            )
        )

        try await coordinator.markOrderlyShutdown(
            at: shutdownReading,
            timeZoneIdentifier: "America/Vancouver",
            transitionID: UUID()
        )

        #expect(coordinator.launchState == initial)
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.lastDurableObservation == shutdownReading)
        #expect(
            persisted.greatestTrustedWallTime
                == shutdownReading.wallTime
        )
        #expect(persisted.processLifecycle == .orderlyShutdown)
    }

    @Test("An orderly relaunch below wall high-water closes as discontinuity")
    func orderlyRelaunchAfterRollbackClosesAsDiscontinuity() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-rollback-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let priorScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000560"
        )!
        let newScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000561"
        )!
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000562"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 50_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: priorScopeID,
                    seconds: 400
                ),
                plannedDuration: 3_000
            )
        )
        let durableObservation = ClockReading(
            wallTime: Date(timeIntervalSince1970: 50_240),
            continuousTime: ContinuousClockReading(
                scopeID: priorScopeID,
                seconds: 640
            )
        )
        try fileStore.save(SessionSnapshot(
            state: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 1,
                commandResultsByID: [:]
            ),
            lastDurableObservation: durableObservation,
            greatestTrustedWallTime: durableObservation.wallTime,
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: "America/Vancouver"
        ))
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 49_000),
            continuousTime: ContinuousClockReading(
                scopeID: newScopeID,
                seconds: 20
            )
        )
        let recoveryCommandID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000563"
        )!

        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: { recoveryCommandID }
        )

        #expect(coordinator.launchState.activeIntent == nil)
        #expect(coordinator.launchState.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: durableObservation.wallTime,
                reason: .clockDiscontinuity
            ),
        ])
        #expect(
            coordinator.launchState.commandResultsByID
                == [recoveryCommandID: .applied]
        )
    }

    @Test("A failed atomic commit never publishes the reduced state")
    func failedCommitLeavesStateUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-commit-failure-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000570"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 60_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 500
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        try FileManager.default.removeItem(at: directory)
        try Data("occupied".utf8).write(to: directory)
        let command = SessionCommand(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000571"
            )!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 60_010),
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 510
                )
            ),
            action: .startManualIntent(
                id: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000572"
                )!,
                kind: .focus,
                duration: 3_000
            )
        )

        do {
            _ = try await coordinator.process(command)
            Issue.record("Expected the atomic commit to fail")
        } catch let error as SessionPersistenceCoordinatorError {
            #expect(error == .commitFailed)
        }

        let coordinatorState = await coordinator.state
        let durableObservation =
            await coordinator.lastDurableObservation
        let greatestTrustedWallTime =
            await coordinator.greatestTrustedWallTime
        #expect(coordinatorState == initial)
        #expect(
            durableObservation == launchReading
        )
        #expect(
            greatestTrustedWallTime
                == launchReading.wallTime
        )
    }

    @Test("A rejected command cannot replace trusted recovery metadata")
    func rejectedCommandPreservesTrustedRecoveryMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-rejected-clock-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let activeScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000573"
        )!
        let rejectedScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000574"
        )!
        let relaunchScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000575"
        )!
        let initialReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 61_000),
            continuousTime: ContinuousClockReading(
                scopeID: activeScopeID,
                seconds: 500
            )
        )
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000576"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: initialReading.wallTime
                    .addingTimeInterval(-60),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: activeScopeID,
                    seconds: 440
                ),
                plannedDuration: 3_000
            )
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: initialReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let rejection = try await coordinator.process(SessionCommand(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000577"
            )!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 62_000),
                continuousTime: ContinuousClockReading(
                    scopeID: rejectedScopeID,
                    seconds: 10
                )
            ),
            action: .endCurrentIntent
        ))

        #expect(
            rejection.result
                == .rejected(.continuousClockScopeMismatch)
        )
        let loadedRejectedSnapshot = try fileStore.load()
        let rejectedSnapshot = try #require(
            loadedRejectedSnapshot
        )
        #expect(
            rejectedSnapshot.lastDurableObservation == initialReading
        )
        #expect(
            rejectedSnapshot.greatestTrustedWallTime
                == initialReading.wallTime
        )

        let recovered = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: ClockReading(
                wallTime: Date(timeIntervalSince1970: 63_000),
                continuousTime: ContinuousClockReading(
                    scopeID: relaunchScopeID,
                    seconds: 5
                )
            ),
            timeZoneIdentifier: "America/Vancouver",
            makeID: {
                UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000578"
                )!
            }
        )

        #expect(recovered.launchState.activeIntent == nil)
        #expect(
            recovered.launchState.completedIntents.last?.reason
                == .uncleanExit
        )
        #expect(
            recovered.launchState.completedIntents.last?.endedAt
                == initialReading.wallTime
        )
    }

    @Test("A replayed command cannot advance trusted recovery metadata")
    func replayedCommandPreservesTrustedRecoveryMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-replayed-clock-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let activeScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000579"
        )!
        let replayScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-00000000057a"
        )!
        let initialReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 64_000),
            continuousTime: ContinuousClockReading(
                scopeID: activeScopeID,
                seconds: 500
            )
        )
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-00000000057b"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: initialReading.wallTime,
                continuousStartedAt: initialReading.continuousTime,
                plannedDuration: 3_000
            )
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: initialReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let commandID = UUID(
            uuidString: "00000000-0000-0000-0000-00000000057c"
        )!
        let firstReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 64_060),
            continuousTime: ContinuousClockReading(
                scopeID: activeScopeID,
                seconds: 560
            )
        )
        let first = try await coordinator.process(SessionCommand(
            id: commandID,
            clock: firstReading,
            action: .reconcileDeadline(presence: .active)
        ))
        let replay = try await coordinator.process(SessionCommand(
            id: commandID,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 70_000),
                continuousTime: ContinuousClockReading(
                    scopeID: replayScopeID,
                    seconds: 10
                )
            ),
            action: .endCurrentIntent
        ))

        #expect(first.disposition == .executed)
        #expect(replay.disposition == .replayed)
        #expect(replay.state.activeIntent?.id == intent.id)
        let loadedSnapshot = try fileStore.load()
        let snapshot = try #require(loadedSnapshot)
        #expect(snapshot.lastDurableObservation == firstReading)
        #expect(
            snapshot.greatestTrustedWallTime
                == firstReading.wallTime
        )
    }

    @Test("A shared app-store action commits through persistent state")
    func appStoreActionUsesPersistentCoordinator() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-app-store-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let snapshotURL = directory.appending(path: "session-v1.json")
        let fileStore = FileSessionSnapshotStore(url: snapshotURL)
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000580"
        )!
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 70_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 600
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: reading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let timeline = try TodayTimelineSeedFactory.empty(
            at: reading.wallTime,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!
        )
        let intentID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000581"
        )!
        let commandID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000582"
        )!
        var ids = [intentID, commandID]
        let store = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: timeline,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            dataStoreURL: directory,
            clock: { reading },
            makeID: { ids.removeFirst() }
        )

        let effects = await store.send(.startFocus)
        #expect(effects.isEmpty)

        #expect(store.sessionState.activeIntent?.id == intentID)
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.state == store.sessionState)
        #expect(
            persisted.state.commandResultsByID
                == [commandID: .applied]
        )
        #expect(store.dataStoreURL == directory)
    }

    @Test("Runtime synchronization checkpoints an unchanged active intent")
    func runtimeSynchronizationCheckpointsActiveIntent() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-runtime-checkpoint-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000590"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 80_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 700
            )
        )
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000591"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: launchReading.wallTime,
                continuousStartedAt: launchReading.continuousTime,
                plannedDuration: 3_000
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let timeline = try TodayTimelineSeedFactory.empty(
            at: launchReading.wallTime,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!
        )
        var currentReading = launchReading
        let store = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: timeline,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            dataStoreURL: directory,
            clock: { currentReading },
            makeID: UUID.init
        )
        let checkpointReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 80_060),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 760
            )
        )
        currentReading = checkpointReading

        await store.synchronizeRuntime()

        #expect(store.sessionState == initial)
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.state == initial)
        #expect(persisted.lastDurableObservation == checkpointReading)
    }

    @Test("A failed deadline commit cannot be followed by a newer checkpoint")
    func failedDeadlineCommitStopsCheckpoint() async throws {
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005a1"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 91_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        )
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-0000000005a2"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: launchReading.wallTime,
                continuousStartedAt: launchReading.continuousTime,
                plannedDuration: 60
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let snapshotStore = ScriptedSessionSnapshotStore(
            failingSaveCalls: [2]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: snapshotStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let deadlineReading = ClockReading(
            wallTime: launchReading.wallTime.addingTimeInterval(60),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_060
            )
        )
        let timeline = try TodayTimelineSeedFactory.empty(
            at: launchReading.wallTime,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!
        )
        let store = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: timeline,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            clock: { deadlineReading },
            makeID: UUID.init
        )

        await store.synchronizeRuntime()

        #expect(snapshotStore.saveCallCount == 2)
        let persisted = try #require(snapshotStore.snapshot)
        #expect(persisted.state == initial)
        #expect(persisted.lastDurableObservation == launchReading)
        #expect(persisted.processLifecycle == .running)
        #expect(store.sessionState == initial)
    }

    @Test("A failed shutdown reconciliation leaves recovery marked unclean")
    func failedShutdownReconciliationStaysRunning() async throws {
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005a3"
        )!
        let launchReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 92_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 2_000
            )
        )
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-0000000005a4"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: launchReading.wallTime,
                continuousStartedAt: launchReading.continuousTime,
                plannedDuration: 3_000
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let snapshotStore = ScriptedSessionSnapshotStore(
            failingSaveCalls: [2]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: snapshotStore,
            initialState: initial,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let discontinuousReading = ClockReading(
            wallTime: launchReading.wallTime.addingTimeInterval(600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 2_010
            )
        )
        let timeline = try TodayTimelineSeedFactory.empty(
            at: launchReading.wallTime,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!
        )
        let store = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: timeline,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            clock: { discontinuousReading },
            makeID: UUID.init
        )

        await store.prepareForOrderlyShutdown()

        #expect(snapshotStore.saveCallCount == 2)
        let persisted = try #require(snapshotStore.snapshot)
        #expect(persisted.state == initial)
        #expect(persisted.lastDurableObservation == launchReading)
        #expect(persisted.processLifecycle == .running)
        #expect(store.sessionState == initial)
    }

    @Test("Termination preparation drains an action entering persistence")
    func terminationPreparationDrainsQueuedAction() async throws {
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005a5"
        )!
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 93_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 3_000
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let snapshotStore = BlockingSessionSnapshotStore(
            blockingSaveCall: 2
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: snapshotStore,
            initialState: initial,
            launchReading: reading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let timeline = try TodayTimelineSeedFactory.empty(
            at: reading.wallTime,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!
        )
        let store = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: timeline,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            clock: { reading },
            makeID: UUID.init
        )
        let actionTask = Task { @MainActor in
            await store.send(.startFocus)
        }
        await snapshotStore.waitUntilBlocked()

        let lifecycle = SystemAppLifecycleMonitor()
        lifecycle.onTerminationRequested = {
            store.requestOrderlyTermination()
        }
        let shutdownCompleted = DispatchSemaphore(value: 0)
        lifecycle.onOrderlyShutdown = {
            await store.prepareForOrderlyShutdown()
            shutdownCompleted.signal()
        }
        let terminationCompleted = DispatchSemaphore(value: 0)
        let reply = lifecycle.beginTermination(
            mode: .cancelAndRetry
        ) {
            terminationCompleted.signal()
        }
        #expect(reply == .terminateCancel)

        snapshotStore.releaseBlockedSave()
        let effects = await actionTask.value
        // The termination reply can also come from the five-second watchdog.
        // Join the injected persistence work independently before reading its result.
        await waitForSemaphore(shutdownCompleted)
        await waitForSemaphore(terminationCompleted)

        #expect(effects.isEmpty)
        let persisted = try #require(snapshotStore.snapshot)
        #expect(persisted.processLifecycle == .orderlyShutdown)
        #expect(persisted.state.activeIntent?.kind == .focus)
        #expect(persisted.state == store.sessionState)
        #expect(
            lifecycle.beginTermination(
                mode: .cancelAndRetry
            ) {} == .terminateNow
        )
    }

    @Test("An orderly marker cannot be overwritten by a later checkpoint")
    func checkpointAfterOrderlyShutdownIsRejected() async throws {
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005a6"
        )!
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 94_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 4_000
            )
        )
        let snapshotStore = ScriptedSessionSnapshotStore(
            failingSaveCalls: []
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: snapshotStore,
            initialState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            launchReading: reading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        try await coordinator.markOrderlyShutdown(
            at: reading,
            timeZoneIdentifier: "America/Vancouver",
            transitionID: UUID()
        )

        do {
            try await coordinator.checkpoint(
                at: ClockReading(
                    wallTime: reading.wallTime.addingTimeInterval(60),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 4_060
                    )
                ),
                timeZoneIdentifier: "America/Vancouver"
            )
            Issue.record("Expected a post-shutdown checkpoint to fail")
        } catch let error as SessionPersistenceCoordinatorError {
            #expect(error == .alreadyShutDown)
        }

        #expect(snapshotStore.saveCallCount == 2)
        #expect(
            snapshotStore.snapshot?.processLifecycle
                == .orderlyShutdown
        )
    }

    @Test("Quit persists orderly shutdown before emitting termination")
    func quitPersistsOrderlyShutdown() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-quit-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let fileStore = FileSessionSnapshotStore(
            url: directory.appending(path: "session-v1.json")
        )
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005a0"
        )!
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 90_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 800
            )
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: fileStore,
            initialState: initial,
            launchReading: reading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: UUID.init
        )
        let timeline = try TodayTimelineSeedFactory.empty(
            at: reading.wallTime,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!
        )
        let store = GentleLoopAppStore(
            sessionState: coordinator.launchState,
            sessionPersistence: coordinator,
            timeline: timeline,
            timeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            dataStoreURL: directory,
            clock: { reading },
            makeID: UUID.init
        )

        let effects = await store.send(.quit)

        #expect(effects == [.terminate])
        let loadedSnapshot = try fileStore.load()
        let persisted = try #require(loadedSnapshot)
        #expect(persisted.processLifecycle == .orderlyShutdown)
        #expect(persisted.lastDurableObservation == reading)
    }
}

private final class ScriptedSessionSnapshotStore:
    SessionSnapshotStoring,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let failingSaveCalls: Set<Int>
    private var storedSnapshot: SessionSnapshot?
    private var storedSaveCallCount = 0

    init(failingSaveCalls: Set<Int>) {
        self.failingSaveCalls = failingSaveCalls
    }

    var snapshot: SessionSnapshot? {
        lock.withLock {
            storedSnapshot
        }
    }

    var saveCallCount: Int {
        lock.withLock {
            storedSaveCallCount
        }
    }

    func load() throws -> SessionSnapshot? {
        lock.withLock {
            storedSnapshot
        }
    }

    func save(_ snapshot: SessionSnapshot) throws {
        try lock.withLock {
            storedSaveCallCount += 1
            if failingSaveCalls.contains(storedSaveCallCount) {
                throw ScriptedStoreError.requestedFailure
            }
            storedSnapshot = snapshot
        }
    }
}

private enum ScriptedStoreError: Error {
    case requestedFailure
}

private final class BlockingSessionSnapshotStore:
    SessionSnapshotStoring,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let blockingSaveCall: Int
    private let blocked = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private var storedSnapshot: SessionSnapshot?
    private var saveCallCount = 0

    init(blockingSaveCall: Int) {
        self.blockingSaveCall = blockingSaveCall
    }

    var snapshot: SessionSnapshot? {
        lock.withLock {
            storedSnapshot
        }
    }

    func load() throws -> SessionSnapshot? {
        snapshot
    }

    func save(_ snapshot: SessionSnapshot) throws {
        let shouldBlock = lock.withLock {
            saveCallCount += 1
            return saveCallCount == blockingSaveCall
        }
        if shouldBlock {
            blocked.signal()
            release.wait()
        }
        lock.withLock {
            storedSnapshot = snapshot
        }
    }

    func waitUntilBlocked() async {
        await waitForSemaphore(blocked)
    }

    func releaseBlockedSave() {
        release.signal()
    }
}

private func waitForSemaphore(_ semaphore: DispatchSemaphore) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            semaphore.wait()
            continuation.resume()
        }
    }
}
