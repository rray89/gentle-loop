import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("G2 crash recovery after history clear", .serialized)
struct CrashHistoryRecoveryTests {
    @Test("The service rejects unsafe recovery observations before any write and accepts a newer real observation",
          arguments: [-1_800.0, 0.0, 1_800.0], [false, true])
    func reopenAfterClear(observationOffset: TimeInterval, presenceOnly: Bool) throws {
        let f = try CrashHistoryFixture(observationOffset: observationOffset, presenceOnly: presenceOnly)
        defer { f.remove() }
        let original = try #require(try f.sessionStore().load())
        let beforePreview = try f.bytes()
        let preview = try f.service.preview(at: f.now)
        #expect(preview.retention.historyClearedBefore == f.cutoff)
        #expect(try f.bytes() == beforePreview, "Preview/cancel must not persist a recovery observation")
        #expect(try f.sessionStore().load() == original)
        if observationOffset <= 0 {
            #expect(throws: M3HistoryRetentionError.stalePreview) { _ = try f.service.commit(preview) }
            #expect(try f.bytes() == beforePreview)
            #expect(try f.sessionStore().load() == original)
            return
        }
        _ = try f.service.commit(preview)
        let cleared = try #require(try f.sessionStore().load())
        #expect(cleared.processLifecycle == .running)
        #expect(cleared.lastDurableObservation == original.lastDurableObservation)
        #expect(cleared.greatestTrustedWallTime == original.greatestTrustedWallTime)
        #expect(cleared.state.activeIntent == original.state.activeIntent)
        #expect(cleared.state.completedIntents.isEmpty)

        // Detach the ordinary storage handles only. No process kill, app
        // launch, orderly session marker, or invented observation is involved.
        try f.reopenStorage()
        let launch = ClockReading(wallTime: f.now.addingTimeInterval(60),
            continuousTime: .init(scopeID: UUID(), seconds: 1))
        let coordinator = try SessionPersistenceCoordinator.open(fileStore: f.sessionStore(),
            initialState: cleared.state, launchReading: launch, timeZoneIdentifier: "GMT", makeID: UUID.init)
        let saved = try #require(try f.sessionStore().load())
        #expect(coordinator.launchState.activeIntent == nil)
        #expect(saved.lastDurableObservation == launch)
        if observationOffset <= 0 {
            #expect(coordinator.launchState.completedIntents.isEmpty)
            #expect(try f.repository.loadSnapshot().actualIntervals.isEmpty)
        } else if !presenceOnly {
            let ended = try #require(coordinator.launchState.completedIntents.first)
            #expect(ended.intent.id == f.activeID)
            #expect(ended.endedAt == original.lastDurableObservation.wallTime)
            #expect(ended.reason == .uncleanExit)
            #expect(try f.repository.loadSnapshot().actualIntervals.first?.endedAt == ended.endedAt)
        }
        #expect(!M3HistoryRetention.containsEligibleSessionHistory(coordinator.launchState, cutoff: f.cutoff))
        #expect(try f.repository.loadSnapshot().retentionState?.historyClearedBefore == f.cutoff)
    }

    #if DEBUG
    @Test("Confirm checkpoints a real newer observation once, requires re-preview, and permits immediate unclean reopen",
          arguments: [-1_800.0, 0.0], [false, true])
    @MainActor
    func appConfirmationCheckpointsBeforeClear(observationOffset: TimeInterval, presenceOnly: Bool) async throws {
        let f = try CrashHistoryFixture(observationOffset: observationOffset, lifecycle: .orderlyShutdown,
            presenceOnly: presenceOnly)
        defer { f.remove() }
        let original = try #require(try f.sessionStore().load())
        let clock = CrashHistoryClock(original.lastDurableObservation)
        let persistence = try SessionPersistenceCoordinator.open(fileStore: f.sessionStore(),
            initialState: original.state, launchReading: clock.reading, timeZoneIdentifier: "GMT", makeID: UUID.init)
        let runningState: SessionState
        if presenceOnly {
            // The ordinary launch closes its previous presence bucket. A real
            // current observation opens it again before the later quiet gap.
            let workday = try #require(original.state.workdayInstances.first)
            runningState = try await persistence.recordPresence(.activeUse, workdayInstanceID: workday.id,
                at: clock.reading, id: UUID())
        } else { runningState = persistence.launchState }
        let configuration = try #require(try M3GentleLoopConfigurationStore(repository: f.repository).load())
        let app = GentleLoopAppStore(sessionState: runningState, sessionPersistence: persistence,
            timeline: try TodayTimelineSeedFactory.empty(at: clock.reading.wallTime, timeZone: .gmt), timeZone: .gmt,
            dataStoreURL: f.root, clock: { clock.reading }, configuration: configuration,
            configurationStore: M3GentleLoopConfigurationStore(repository: f.repository),
            onboardingProgress: .completed(configuration: configuration, launchAtLoginEnabled: false),
            m3Repository: f.repository, makeID: UUID.init)
        clock.advance(to: f.now)
        let model = app.makeHistorySettingsModel(), beforePreview = try f.bytes()
        await model.openPreview(); try #require(model.preview != nil)
        model.cancel()
        #expect(try f.bytes() == beforePreview)
        #expect(try f.sessionStore().load()?.lastDurableObservation == original.lastDurableObservation)
        await model.openPreview(); await model.confirm()
        #expect(model.result == nil && !model.requiresRecovery)
        #expect(model.error?.contains("changed") == true)
        #expect(try f.sessionStore().load()?.lastDurableObservation == clock.reading)
        #expect(clock.reading.wallTime > f.cutoff)
        #expect(try f.repository.loadSnapshot().retentionState == nil)

        await model.openPreview(); try #require(model.preview != nil)
        await model.confirm()
        try #require(model.result != nil, Comment(rawValue: model.error ?? "clear did not finish"))
        f.service.replaceRepository(try #require(app.historyRepositoryForTesting))
        #expect(try f.sessionStore().load()?.lastDurableObservation == clock.reading)
        #expect(try f.sessionStore().load()?.processLifecycle == .running)
        app.beginOrderlySubmissionDrain()
        try f.reopenStorage()
        let launch = ClockReading(wallTime: f.now.addingTimeInterval(60),
            continuousTime: .init(scopeID: UUID(), seconds: 1))
        let recovered = try SessionPersistenceCoordinator.open(fileStore: f.sessionStore(),
            initialState: app.sessionState, launchReading: launch, timeZoneIdentifier: "GMT", makeID: UUID.init)
        if presenceOnly {
            #expect(recovered.launchState.presenceTransitions.last?.bucket == .unknown)
            #expect(try f.repository.loadSnapshot().actualIntervals.isEmpty)
        } else {
            let closed = try #require(recovered.launchState.completedIntents.first)
            #expect(closed.intent.id == f.activeID)
            #expect(closed.endedAt == clock.reading.wallTime)
            #expect(closed.reason == .uncleanExit)
            #expect(try f.repository.loadSnapshot().actualIntervals.count == 1)
        }
        #expect(!M3HistoryRetention.containsEligibleSessionHistory(recovered.launchState, cutoff: f.cutoff))
        #expect(try f.repository.loadSnapshot().retentionState?.historyClearedBefore == f.cutoff)
    }
    #endif
}

#if DEBUG
@MainActor
private final class CrashHistoryClock {
    var reading: ClockReading
    init(_ reading: ClockReading) { self.reading = reading }
    func advance(to date: Date) {
        reading = .init(wallTime: date, continuousTime: .init(scopeID: reading.continuousTime.scopeID,
            seconds: reading.continuousTime.seconds + date.timeIntervalSince(reading.wallTime)))
    }
}
#endif

private final class CrashHistoryFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-crash-history-\(UUID().uuidString)")
    let cutoff = ISO8601DateFormatter().date(from: "2026-11-23T00:00:00Z")!
    let now = ISO8601DateFormatter().date(from: "2026-11-24T12:00:00Z")!
    let activeID = UUID()
    let service: M3HistoryRetention
    var repository: CoreDataM3DataRepository { service.repository }

    init(observationOffset: TimeInterval, lifecycle: SessionProcessLifecycle = .running,
         presenceOnly: Bool = false) throws {
        let owner = try #require(try StorageRootAdmission.join(at: root, role: .application))
        try M3RetentionCopyRegistry.createProductionFresh(admission: owner)
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now,
            fallbackTimeZone: .gmt, makeID: UUID.init, admission: owner).repository
        var configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        configuration.workdayCalendar = .init(anchorTimeZoneIdentifier: "GMT", baselineRules: configuration.workdayRules)
        let scope = UUID(), start = cutoff.addingTimeInterval(-3_600)
        let active = Intent(id: activeID, kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: start, continuousStartedAt: .init(scopeID: scope, seconds: 0),
                plannedDuration: 3 * 86_400))
        let observation = ClockReading(wallTime: cutoff.addingTimeInterval(observationOffset),
            continuousTime: .init(scopeID: scope, seconds: 3_600 + observationOffset))
        let old = CompletedIntent(intent: .init(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: cutoff.addingTimeInterval(-7_200),
                continuousStartedAt: .init(scopeID: scope, seconds: -3_600), plannedDuration: 600)),
            endedAt: cutoff.addingTimeInterval(-6_600), reason: .completed)
        var state = SessionState(activeIntent: presenceOnly ? nil : active, automation: .running, completedIntents: [old],
            routineCompletedFocusCount: 0, commandResultsByID: [:])
        if presenceOnly {
            let workday = WorkdayInstance(id: UUID(), logicalWorkdayID: UUID(), ruleID: UUID(),
                ruleRevision: 0, lineageSegment: 0, localDayKey: "2026-11-22",
                startAt: cutoff.addingTimeInterval(-7_200), endAt: cutoff.addingTimeInterval(28_800),
                timeZoneIdentifier: "GMT", utcOffsetAtStart: 0)
            state.workdayInstances = [workday]
            state.presenceTransitions = [.init(id: UUID(), workdayInstanceID: workday.id,
                at: start, bucket: .activeUse)]
        }
        state.historyRetentionPolicy = .forever
        let session = SessionSnapshot(state: state, lastDurableObservation: observation,
            greatestTrustedWallTime: observation.wallTime, processLifecycle: lifecycle, timeZoneIdentifier: "GMT")
        try repository.install(.init(plannedOccurrences: [], actualIntervals: M3SessionSnapshotStore.actuals(from: session),
            runtime: .init(deviceID: UUID(), configuration: JSONEncoder().encode(configuration),
                session: JSONEncoder().encode(session),
                onboarding: JSONEncoder().encode(OnboardingProgress.completed(configuration: configuration,
                    launchAtLoginEnabled: false)), activeExecutionID: presenceOnly ? nil : activeID), quarantine: []))
        service = M3HistoryRetention(repository: repository,
            ownership: try M3ProductionHistoryOwnership(admission: owner))
    }

    func sessionStore() throws -> M3SessionSnapshotStore { try .init(repository: repository) }

    func reopenStorage() throws {
        try repository.shutdown()
        try repository.rootAdmission?.close()
        let owner = try #require(try StorageRootAdmission.join(at: root, role: .application))
        do {
            service.replaceRepository(try M3DataBootstrap.open(dataRootURL: root, now: now,
                fallbackTimeZone: .gmt, makeID: UUID.init, admission: owner).repository)
        } catch { try? owner.close(); throw error }
    }

    func bytes() throws -> [String: Data] {
        let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        var result: [String: Data] = [:]
        for case let url as URL in entries where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result[String(url.path.dropFirst(root.path.count))] = try Data(contentsOf: url)
        }
        return result
    }

    func remove() {
        try? repository.shutdown(); try? repository.rootAdmission?.close()
        try? FileManager.default.removeItem(at: root)
    }
}
