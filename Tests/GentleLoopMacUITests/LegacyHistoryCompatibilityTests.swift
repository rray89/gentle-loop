import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("G2 legacy history compatibility", .serialized)
@MainActor
struct LegacyHistoryCompatibilityTests {
    @Test("Existing roots prune the saved finite preference and typed Actual, preserving backup scope after reopen")
    func existingFiniteRetention() async throws {
        let f = try LegacyCompatibilityFixture(policy: .thirtyDays)
        defer { f.remove() }
        let app = try f.open()
        #expect(app.permitsLegacyHistoryManagement)
        #expect(app.insights().permitsLegacyHistoryManagement)
        #expect(app.makeHistorySettingsModel().legacyHistoryManagement)
        #expect(app.sessionState.historyRetentionPolicy == .thirtyDays)
        #expect(app.sessionState.completedIntents.map(\.intent.id) == [f.recentID])
        #expect(Set(try f.repository(app).loadSnapshot().actualIntervals.map(\.executionID))
            == [f.recentID, f.typedRecentID])
        #expect(try Data(contentsOf: f.backupURL) == f.backupBytes)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: StorageRootAdmission.namespace).path))
        await app.prepareForOrderlyShutdown()

        let reopened = try f.open()
        #expect(reopened.sessionState.historyRetentionPolicy == .thirtyDays)
        #expect(reopened.sessionState.completedIntents.map(\.intent.id) == [f.recentID])
        #expect(Set(try f.repository(reopened).loadSnapshot().actualIntervals.map(\.executionID))
            == [f.recentID, f.typedRecentID])
        #expect(try Data(contentsOf: f.backupURL) == f.backupBytes)
        await reopened.prepareForOrderlyShutdown()
    }

    @Test("Existing Insights actions retain their original policy and manual-delete semantics, without clearing backups or other entities")
    func existingControlsAndScope() async throws {
        let f = try LegacyCompatibilityFixture(policy: .forever, active: true)
        defer { f.remove() }
        let app = try f.open(), repository = try f.repository(app)
        #expect(app.sessionState.completedIntents.count == 2)
        _ = await app.send(.setHistoryRetention(.ninetyDays))
        #expect(app.insights().retentionPolicy == .ninetyDays)
        #expect(app.sessionState.completedIntents.map(\.intent.id) == [f.recentID])
        #expect(Set(try repository.loadSnapshot().actualIntervals.map(\.executionID))
            == Set([f.recentID, f.typedRecentID] + [f.activeID].compactMap { $0 }))
        try #require(app.sessionState.activeIntent != nil)
        f.advance(by: 60)
        let before = try repository.loadSnapshot()
        _ = await app.send(.deleteHistory)
        let cleared = try repository.loadSnapshot()
        #expect(app.sessionState.activeIntent == nil)
        #expect(app.sessionState.completedIntents.isEmpty)
        #expect(app.sessionState.presenceTransitions.isEmpty)
        #expect(app.sessionState.automation == .paused(until: .indefinitely))
        #expect(app.sessionState.historyDeletionAt == f.reading.wallTime)
        #expect(app.sessionState.historyRetentionPolicy == .ninetyDays)
        #expect(cleared.actualIntervals.isEmpty)
        #expect(cleared.plannedOccurrences == before.plannedOccurrences)
        #expect(cleared.planDocuments == before.planDocuments)
        #expect(cleared.lifecycleIntervals == before.lifecycleIntervals)
        #expect(cleared.actionEvents == before.actionEvents)
        #expect(cleared.quarantine == before.quarantine)
        #expect(cleared.runtime?.configuration == before.runtime?.configuration)
        #expect(cleared.runtime?.onboarding == before.runtime?.onboarding)
        #expect(cleared.retentionState == nil)
        #expect(try Data(contentsOf: f.backupURL) == f.backupBytes)
        await app.prepareForOrderlyShutdown()

        let reopened = try f.open()
        #expect(reopened.sessionState.historyRetentionPolicy == .ninetyDays)
        #expect(reopened.sessionState.completedIntents.isEmpty)
        #expect(try f.repository(reopened).loadSnapshot().actualIntervals.isEmpty)
        #expect(try Data(contentsOf: f.backupURL) == f.backupBytes)
        await reopened.prepareForOrderlyShutdown()
    }

    @Test("Managed V3 never enables legacy deletion, including a pre-history root without catalog evidence", arguments: [false, true])
    func managedRootsDoNotFallBack(hasCatalog: Bool) async throws {
        let f = try LegacyCompatibilityFixture(policy: .thirtyDays, managed: true, hasCatalog: hasCatalog)
        defer { f.remove() }
        let app = try f.open(), repository = try f.repository(app)
        #expect(!app.permitsLegacyHistoryManagement)
        #expect(!app.insights().permitsLegacyHistoryManagement)
        #expect(!app.makeHistorySettingsModel().legacyHistoryManagement)
        #expect(app.makeHistorySettingsModel().isAvailable == hasCatalog)
        #expect(app.sessionState.completedIntents.count == 2)
        #expect(try repository.loadSnapshot().actualIntervals.count == 4)
        let before = try repository.loadSnapshot()
        _ = await app.send(.setHistoryRetention(.forever))
        _ = await app.send(.deleteHistory)
        #expect(try repository.loadSnapshot() == before)
        let persistence = try #require(f.activePersistence)
        await #expect(throws: M3HistoryRetentionError.contextUnavailable) {
            _ = try await persistence.process(SessionCommand(id: UUID(), clock: f.reading,
                action: .setHistoryRetention(.forever)))
        }
        var changed = app.sessionState
        changed.historyDeletionAt = f.reading.wallTime
        let deletion = SessionSnapshot(state: changed, lastDurableObservation: f.reading,
            greatestTrustedWallTime: f.reading.wallTime, processLifecycle: .running,
            timeZoneIdentifier: "GMT")
        let writer = try M3SessionSnapshotStore(repository: repository)
        #expect(!writer.permitsLegacyHistoryManagement)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) { try writer.save(deletion) }
        #expect(try repository.loadSnapshot() == before)
        await app.prepareForOrderlyShutdown()
    }

    @Test("An old JSON user keeps finite retention after migration while the actual migration backup remains unchanged")
    func jsonMigrationKeepsLegacyControls() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-legacy-json-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let f = LegacyCompatibilityFixture.sample(policy: .thirtyDays)
        let config = LegacyCompatibilityFixture.configuration()
        try FileGentleLoopConfigurationStore(url: root.appending(path: "configuration-v1.json")).save(config)
        try FileOnboardingProgressStore(url: root.appending(path: "onboarding-v1.json"))
            .save(.completed(configuration: config, launchAtLoginEnabled: false))
        let sourceURL = root.appending(path: "session-v1.json")
        try FileSessionSnapshotStore(url: sourceURL).save(f)
        let sourceBytes = try Data(contentsOf: sourceURL)
        let boot = try AppBootstrap.make(configuration: .live, liveClock: { f.lastDurableObservation },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!, liveDataStoreURL: root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
        let backupURL = try #require(boot.migrationReport?.backupURL).appending(path: "session-v1.json")
        #expect(boot.store.permitsLegacyHistoryManagement)
        #expect(boot.store.sessionState.historyRetentionPolicy == .thirtyDays)
        #expect(boot.store.sessionState.completedIntents.count == 1)
        _ = await boot.store.send(.deleteHistory)
        #expect(boot.store.sessionState.completedIntents.isEmpty)
        #expect(try Data(contentsOf: backupURL) == sourceBytes)
        await boot.store.prepareForOrderlyShutdown()
    }

    @Test("The same managed Settings model can preview after Workday setup without loading history at construction")
    func settingsRechecksCurrentWorkday() async throws {
        let f = try LegacyCompatibilityFixture(policy: .forever, managed: true, hasCatalog: true,
            trackingConfigured: false)
        defer { f.remove() }
        let app = try f.open()
        let model = app.makeHistorySettingsModel()
        #expect(model.isAvailable)
        await model.openPreview()
        #expect(model.preview == nil)
        #expect(model.error?.contains("Workday tracking time zone") == true)
        var draft = GentleLoopConfigurationDraft(app.configuration)
        let monday = try #require(draft.workdays.firstIndex { $0.weekday == .monday })
        draft.workdays[monday].enabled = true
        try await app.updateConfiguration(draft.configuration())
        await model.openPreview()
        #expect(model.error == nil)
        #expect(model.preview?.context.configurationRevision == app.configuration.revision)
        #expect(model.preview?.context.anchorTimeZoneIdentifier == "GMT")
        model.cancel()
        await app.prepareForOrderlyShutdown()
    }
}

@MainActor
private final class LegacyCompatibilityFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-legacy-retention-\(UUID().uuidString)")
    let oldID: UUID
    let recentID: UUID
    let typedOldID = UUID(), typedRecentID = UUID()
    let activeID: UUID?
    let backupBytes = Data("synthetic migration backup: retained independently of live history".utf8)
    var backupURL: URL { root.appending(path: "legacy-json-backups/synthetic-generation/session-v1.json") }
    var reading: ClockReading
    private var activeRepository: CoreDataM3DataRepository?
    private(set) var activePersistence: SessionPersistenceCoordinator?

    init(policy: HistoryRetentionPolicy, managed: Bool = false, hasCatalog: Bool = false,
         active: Bool = false, trackingConfigured: Bool = true) throws {
        let sample = Self.sample(policy: policy, active: active)
        oldID = sample.state.completedIntents[0].intent.id
        recentID = sample.state.completedIntents[1].intent.id
        activeID = sample.state.activeIntent?.id
        reading = sample.lastDurableObservation
        let admission: StorageRootAdmission?
        if managed {
            let joined = try #require(try StorageRootAdmission.join(at: root, role: .application))
            admission = joined
            if hasCatalog { try M3RetentionCopyRegistry.createProductionFresh(admission: joined) }
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            admission = nil
        }
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: reading.wallTime,
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: admission).repository
        defer { try? repository.shutdown(); try? admission?.close() }
        var config = Self.configuration()
        if !trackingConfigured { config.workdayCalendar = nil }
        let typed = [(typedOldID, 1.0), (typedRecentID, 190.0)].map { id, day in
            M3ActualInterval(executionID: id, kind: .focus, startedAt: Self.date(day).addingTimeInterval(120),
                endedAt: Self.date(day).addingTimeInterval(180), plannedOccurrenceID: nil,
                reasonCode: "nativeTransition")
        }
        try repository.install(M3DataSnapshot(plannedOccurrences: [],
            actualIntervals: try M3SessionSnapshotStore.actuals(from: sample) + typed,
            runtime: .init(deviceID: UUID(), configuration: try JSONEncoder().encode(config),
                session: try JSONEncoder().encode(sample),
                onboarding: try JSONEncoder().encode(OnboardingProgress.completed(configuration: config,
                    launchAtLoginEnabled: false)), activeExecutionID: activeID), quarantine: [],
            lifecycleIntervals: [.init(intervalID: UUID(), kind: .away, startedAt: Self.date(1),
                endedAt: Self.date(1).addingTimeInterval(60), reasonCode: "screenLocked")],
            actionEvents: managed ? []
                : [.init(eventID: UUID(), idempotencyKey: UUID(), occurredAt: Self.date(1), kind: "manualStart")]))
        if !managed {
            try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try backupBytes.write(to: backupURL)
        }
    }

    func open() throws -> GentleLoopAppStore {
        let zone = TimeZone(secondsFromGMT: 0)!
        let admission = try StorageRootAdmission.join(at: root, role: .application)
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: reading.wallTime,
            fallbackTimeZone: zone, makeID: UUID.init, admission: admission).repository
        activeRepository = repository
        let fileStore = try M3SessionSnapshotStore(repository: repository)
        let state = try #require(try fileStore.load()).state
        let persistence = try SessionPersistenceCoordinator.open(fileStore: fileStore,
            initialState: state, launchReading: reading, timeZoneIdentifier: "GMT", makeID: UUID.init)
        activePersistence = persistence
        let configurationStore = M3GentleLoopConfigurationStore(repository: repository)
        let configuration = try #require(try configurationStore.load())
        let onboardingStore = M3OnboardingProgressStore(repository: repository)
        return GentleLoopAppStore(sessionState: persistence.launchState, sessionPersistence: persistence,
            timeline: try TodayTimelineSeedFactory.empty(at: reading.wallTime, timeZone: zone), timeZone: zone,
            dataStoreURL: root, clock: { self.reading }, configuration: configuration,
            configurationStore: configurationStore, onboardingProgress: try onboardingStore.load(),
            onboardingProgressStore: onboardingStore,
            m3Repository: repository, makeID: UUID.init)
    }

    func repository(_ app: GentleLoopAppStore) throws -> CoreDataM3DataRepository {
        try #require(activeRepository)
    }

    func advance(by seconds: TimeInterval) {
        reading = .init(wallTime: reading.wallTime.addingTimeInterval(seconds),
            continuousTime: .init(scopeID: reading.continuousTime.scopeID,
                seconds: reading.continuousTime.seconds + seconds))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    static func date(_ day: Double) -> Date { Date(timeIntervalSince1970: 1_767_225_600 + day * 86_400) }

    static func configuration() -> GentleLoopConfiguration {
        var value = GentleLoopConfiguration.fresh(makeID: UUID.init)
        value.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: "GMT", baselineRules: value.workdayRules)
        return value
    }

    static func sample(policy: HistoryRetentionPolicy, active: Bool = false) -> SessionSnapshot {
        let scope = UUID()
        let completed = [1.0, 190.0].map { day in
            CompletedIntent(intent: Intent(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: .init(wallStartedAt: date(day),
                    continuousStartedAt: .init(scopeID: scope, seconds: day * 86_400), plannedDuration: 60)),
                endedAt: date(day).addingTimeInterval(60), reason: .completed)
        }
        let reading = ClockReading(wallTime: date(200), continuousTime: .init(scopeID: scope, seconds: 200 * 86_400))
        var state = SessionState(activeIntent: active ? Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: reading.wallTime.addingTimeInterval(-120),
                continuousStartedAt: .init(scopeID: scope, seconds: reading.continuousTime.seconds - 120),
                plannedDuration: 600)) : nil, automation: .running, completedIntents: completed,
            routineCompletedFocusCount: 0, commandResultsByID: [:])
        state.historyRetentionPolicy = policy
        return .init(state: state,
            lastDurableObservation: reading, greatestTrustedWallTime: reading.wallTime,
            processLifecycle: .orderlyShutdown, timeZoneIdentifier: "GMT")
    }
}
