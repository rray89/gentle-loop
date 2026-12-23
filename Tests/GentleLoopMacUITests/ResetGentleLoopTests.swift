import Foundation
import Testing

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

@Suite("Reset Gentle Loop")
@MainActor
struct ResetGentleLoopTests {
    @Test(
        "Reset clears local product data and rejects a late runtime wake"
    )
    func resetClearsProductData() async throws {
        let fixture = try ResetFixture()
        let planDate = SelectedDayPlanDate(
            year: 2026,
            month: 8,
            day: 10
        )
        let planStore = FileSelectedDayPlanStore(
            rootURL: try #require(fixture.store.dataStoreURL).appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            )
        )
        let planService = PlanCommandService(
            store: planStore,
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: SelectedDayPlanWorkday(
                    isEnabled: true,
                    startMinute: 9 * 60,
                    endMinute: 20 * 60
                )
            )
        )
        _ = try planService.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .focus,
                startMinute: 9 * 60,
                endMinute: 10 * 60,
                note: "Reset me"
            )],
            for: planDate,
            expectedRevision: 0,
            within: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        await fixture.diagnostics.record(
            LocalDiagnosticEvent(
                category: .lifecycle,
                reason: .launchRecovery
            )
        )
        await fixture.store.startRuntime()
        #expect(fixture.store.breakPresentation() != nil)
        #expect(
            await fixture.notifications.lastBatch()?.isEmpty == false
        )

        let effects = await fixture.store.send(.resetGentleLoop)

        #expect(effects == [.openOnboarding])
        #expect(AppPresentationPolicy.window(for: effects[0]) == .onboarding)
        #expect(
            AppPresentationPolicy.mainWindowLaunchBehavior(
                isOnboardingComplete:
                    fixture.store.onboardingProgress.isCompleted,
                fixtureHost: nil
            ) == .suppressed
        )
        #expect(fixture.store.sessionState.activeIntent == nil)
        #expect(fixture.store.sessionState.completedIntents.isEmpty)
        #expect(fixture.store.sessionState.workdayInstances.isEmpty)
        #expect(fixture.store.sessionState.commandResultsByID.isEmpty)
        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
        #expect(fixture.store.configuration.scheduleRules.isEmpty)
        #expect(
            fixture.store.configuration.interruptionProtection
                .excludedBundleIdentifiers.isEmpty
        )
        #expect(
            fixture.store.configuration.workdayRules
                .allSatisfy { !$0.enabled }
        )
        #expect(!fixture.store.onboardingProgress.isCompleted)
        #expect(
            fixture.store.onboardingProgress.currentStep == .value
        )
        // Finish Setup resumes the paused automation, as after a first
        // launch.
        #expect(
            fixture.store.onboardingProgress
                .shouldResumeAutomationOnCompletion
        )
        #expect(!fixture.store.launchAtLoginEnabled)
        #expect(fixture.store.breakPresentation() == nil)
        #expect(await fixture.notifications.lastBatch() == [])
        #expect(
            !ResetRecoveryCoordinator.isPending(
                in: fixture.store.dataStoreURL
            )
        )
        #expect(try planStore.load(for: planDate) == nil)

        let persistedSession = try #require(
            try fixture.sessionStore.load()
        )
        #expect(persistedSession.state == fixture.store.sessionState)
        #expect(
            try fixture.configurationStore.load()
                == fixture.store.configuration
        )
        #expect(
            try fixture.onboardingStore.load()
                == fixture.store.onboardingProgress
        )
        #expect(
            try FileGentleLoopConfigurationStore(
                url: fixture.backupURL(
                    for: fixture.configurationStore.url
                )
            ).load() == fixture.store.configuration
        )
        #expect(
            try FileOnboardingProgressStore(
                url: fixture.backupURL(
                    for: fixture.onboardingStore.url
                )
            ).load() == fixture.store.onboardingProgress
        )
        #expect(
            try FileSessionSnapshotStore(
                url: fixture.backupURL(
                    for: fixture.sessionStore.url
                )
            ).load()?.state == fixture.store.sessionState
        )

        let entitlementPrimary = try String(
            contentsOf: fixture.entitlementStore.url,
            encoding: .utf8
        )
        #expect(!entitlementPrimary.contains("cached-before-reset"))
        let entitlementBackupURL = fixture.backupURL(
            for: fixture.entitlementStore.url
        )
        if FileManager.default.fileExists(
            atPath: entitlementBackupURL.path
        ) {
            let entitlementBackup = try String(
                contentsOf: entitlementBackupURL,
                encoding: .utf8
            )
            #expect(!entitlementBackup.contains("cached-before-reset"))
        }
        #expect(
            !FileManager.default.fileExists(
                atPath: fixture.diagnosticsURL.path
            )
        )

        let resetState = fixture.store.sessionState
        await fixture.runtime.fireIgnoringCancellation(at: 0)
        #expect(fixture.store.sessionState == resetState)
    }

    @Test("A persistence failure never publishes a successful reset")
    func failedResetKeepsCurrentAppState() async throws {
        var configuration = GentleLoopConfiguration.fresh(
            makeID: UUID.init
        )
        configuration.interruptionProtection = .recommended.excluding(
            bundleIdentifier: "com.example.editor"
        )
        let progress = OnboardingProgress.completed(
            configuration: configuration,
            launchAtLoginEnabled: true
        )
        let session = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let launchAtLogin = ResetLaunchAtLoginManager(isEnabled: true)
        let now = Date(timeIntervalSince1970: 1_785_321_600)
        let store = GentleLoopAppStore(
            sessionState: session,
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: TimeZone(secondsFromGMT: 0)!
            ),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: {
                ClockReading(
                    wallTime: now,
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(),
                        seconds: 100
                    )
                )
            },
            configuration: configuration,
            configurationStore: FailingResetConfigurationStore(
                configuration: configuration
            ),
            onboardingProgress: progress,
            launchAtLoginManager: launchAtLogin,
            makeID: UUID.init
        )

        let effects = await store.send(.resetGentleLoop)

        #expect(effects.isEmpty)
        #expect(store.sessionState == session)
        #expect(store.configuration == configuration)
        #expect(store.onboardingProgress == progress)
        #expect(store.launchAtLoginEnabled)
        #expect(launchAtLogin.isEnabled)
    }

    @Test("Notification cancellation is required before reset mutates data")
    func notificationFailureStopsReset() async throws {
        let fixture = try ResetFixture(
            notificationSchedulerOverride:
                ThrowingResetNotificationScheduler()
        )
        await fixture.diagnostics.record(
            LocalDiagnosticEvent(
                category: .lifecycle,
                reason: .launchRecovery
            )
        )
        let priorIntentID = fixture.store.sessionState.activeIntent?.id
        let priorHistoryCount =
            fixture.store.sessionState.completedIntents.count
        let priorConfiguration = fixture.store.configuration
        let priorOnboarding = fixture.store.onboardingProgress

        let effects = await fixture.store.send(.resetGentleLoop)

        #expect(effects.isEmpty)
        #expect(
            fixture.store.sessionState.activeIntent?.id
                == priorIntentID
        )
        #expect(
            fixture.store.sessionState.completedIntents.count
                == priorHistoryCount
        )
        #expect(fixture.store.sessionState.automation == .running)
        #expect(fixture.store.configuration == priorConfiguration)
        #expect(fixture.store.onboardingProgress == priorOnboarding)
        #expect(fixture.store.launchAtLoginEnabled)
        #expect(
            try fixture.sessionStore.load()?.state
                == fixture.store.sessionState
        )
        #expect(
            try fixture.configurationStore.load()
                == priorConfiguration
        )
        #expect(
            try fixture.onboardingStore.load() == priorOnboarding
        )
        #expect(
            await fixture.diagnostics.supportExportPreview()
                .contains("launchRecovery")
        )
        #expect(
            !ResetRecoveryCoordinator.isPending(
                in: fixture.store.dataStoreURL
            )
        )
    }

    @Test("A late reset failure restores every earlier reset phase")
    func lateFailureRollsBackReset() async throws {
        let fixture = try ResetFixture(
            blocksEntitlementClear: true
        )
        await fixture.diagnostics.record(
            LocalDiagnosticEvent(
                category: .lifecycle,
                reason: .launchRecovery
            )
        )
        await fixture.store.startRuntime()
        let priorIntentID = fixture.store.sessionState.activeIntent?.id
        let priorHistoryCount =
            fixture.store.sessionState.completedIntents.count
        let priorConfiguration = fixture.store.configuration
        let priorOnboarding = fixture.store.onboardingProgress

        let effects = await fixture.store.send(.resetGentleLoop)

        #expect(effects.isEmpty)
        #expect(
            fixture.store.sessionState.activeIntent?.id
                == priorIntentID
        )
        #expect(
            fixture.store.sessionState.completedIntents.count
                == priorHistoryCount
        )
        #expect(fixture.store.sessionState.automation == .running)
        #expect(fixture.store.configuration == priorConfiguration)
        #expect(fixture.store.onboardingProgress == priorOnboarding)
        #expect(fixture.store.launchAtLoginEnabled)
        #expect(
            try fixture.sessionStore.load()?.state
                == fixture.store.sessionState
        )
        #expect(
            try fixture.configurationStore.load()
                == priorConfiguration
        )
        #expect(
            try fixture.onboardingStore.load() == priorOnboarding
        )
        #expect(
            await fixture.diagnostics.supportExportPreview()
                .contains("launchRecovery")
        )
        #expect(
            await fixture.notifications.lastBatch()?.isEmpty == false
        )
        #expect(
            !ResetRecoveryCoordinator.isPending(
                in: fixture.store.dataStoreURL
            )
        )
    }

    @Test("Incomplete rollback quarantines stale in-memory state")
    func incompleteRollbackRequiresRelaunch() async throws {
        let sessionWrites = ResetSessionWriteRecorder()
        let fixture = try ResetFixture(
            sessionStoreWrapper: {
                RecordingResetSessionStore(
                    backing: $0,
                    recorder: sessionWrites
                )
            },
            configurationStoreWrapper: {
                FailingRollbackConfigurationStore(backing: $0)
            }
        )
        await fixture.store.startRuntime()

        let effects = await fixture.store.send(.resetGentleLoop)
        let quarantinedState = fixture.store.sessionState

        #expect(effects.isEmpty)
        #expect(fixture.store.resetRecoveryPending)
        #expect(fixture.store.resetRecoveryRequiresRelaunch)
        #expect(
            ResetRecoveryCoordinator.isPending(
                in: fixture.store.dataStoreURL
            )
        )
        #expect(await fixture.notifications.lastBatch() == [])

        #expect(
            (await fixture.store.send(.endCurrentPhase)).isEmpty
        )
        await fixture.store.synchronizeRuntime()
        await fixture.runtime.fireIgnoringCancellation(at: 0)
        #expect(fixture.store.sessionState == quarantinedState)

        var configurationWasRejected = false
        do {
            try await fixture.store.updateConfiguration(
                fixture.store.configuration
            )
        } catch {
            configurationWasRejected = true
        }
        #expect(configurationWasRejected)
        #expect(
            await fixture.store.completePendingResetRecovery()
                == false
        )
        #expect(
            ResetRecoveryCoordinator.isPending(
                in: fixture.store.dataStoreURL
            )
        )

        let writesBeforeQuit = sessionWrites.total
        let sessionBeforeQuit = fixture.store.sessionState
        let markerURL = try #require(
            fixture.store.dataStoreURL?.appending(
                path: ResetRecoveryCoordinator.markerFilename,
                directoryHint: .notDirectory
            )
        )
        let markerBeforeQuit = try Data(contentsOf: markerURL)

        #expect(
            await fixture.store.send(.quit) == [.terminate]
        )
        #expect(sessionWrites.total == writesBeforeQuit)
        #expect(fixture.store.sessionState == sessionBeforeQuit)
        #expect(try Data(contentsOf: markerURL) == markerBeforeQuit)
    }

    @Test("Launch completes a reset interrupted after its marker")
    func launchRecoversMarkerOnlyReset() async throws {
        try await verifyRestartRecovery(crashAfter: nil)
    }

    @Test(
        "Launch completes a reset interrupted after every durable phase",
        arguments: ResetRecoveryPhase.allCases
    )
    func launchRecoversEveryResetPhase(
        phase: ResetRecoveryPhase
    ) async throws {
        try await verifyRestartRecovery(crashAfter: phase)
    }

    @Test("Finish Setup after a Reset begins the first focus, as on a fresh install")
    func finishAfterResetBeginsFirstFocus() async throws {
        // Monday 09:30 in Vancouver: inside the recommended Monday–Friday
        // 9:00–20:00 that setup offers after the Reset.
        let fixture = try ResetFixture()
        await fixture.store.startRuntime()
        #expect(
            await fixture.store.send(.resetGentleLoop) == [.openOnboarding]
        )
        // Reset waits paused until setup finishes.
        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("Setup reopened after a Reset's setup finished keeps a pause the user chose since")
    func reopenedSetupAfterResetKeepsPause() async throws {
        let fixture = try ResetFixture()
        await fixture.store.startRuntime()
        #expect(
            await fixture.store.send(.resetGentleLoop) == [.openOnboarding]
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        try await fixture.store.completeOnboarding(progress)
        #expect(fixture.store.sessionState.automation == .running)

        // Finishing setup consumed the Reset's resume request.
        let stored = try #require(try fixture.onboardingStore.load())
        let storedJSON = String(
            decoding: try JSONEncoder().encode(stored),
            as: UTF8.self
        )
        #expect(!storedJSON.contains("resumeAutomationOnCompletion"))

        _ = await fixture.store.send(.pauseReminders)
        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )

        // The Window menu opens setup again on the finished draft.
        let reopened = fixture.store.onboardingProgress
        #expect(await fixture.store.onboardingFirstFocus(for: reopened) == nil)
        try await fixture.store.completeOnboarding(reopened)

        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
    }

    @Test("A failed resume write after a Reset leaves setup unfinished, and Finish Setup can be tried again")
    func failedResumeKeepsSetupRetryable() async throws {
        let failure = SessionWriteFailure()
        let fixture = try ResetFixture(
            sessionStoreWrapper: {
                FailingSessionStore(backing: $0, failure: failure)
            }
        )
        await fixture.store.startRuntime()
        #expect(
            await fixture.store.send(.resetGentleLoop) == [.openOnboarding]
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        failure.arm()
        await #expect(throws: GentleLoopConfigurationApplicationError.runtimeReconciliationFailed) {
            try await fixture.store.completeOnboarding(progress)
        }
        #expect(!fixture.store.onboardingProgress.isCompleted)
        #expect(!(try #require(try fixture.onboardingStore.load())).isCompleted)
        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.onboardingProgress.isCompleted)
        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A failed write of the first focus after setup is retried within a second")
    func failedFirstFocusIsRetriedSoon() async throws {
        let failure = SessionWriteFailure {
            $0.state.activeIntent?.source == .routine
        }
        let fixture = try ResetFixture(
            sessionStoreWrapper: {
                FailingSessionStore(backing: $0, failure: failure)
            }
        )
        await fixture.store.startRuntime()
        #expect(
            await fixture.store.send(.resetGentleLoop) == [.openOnboarding]
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        failure.arm()
        try await fixture.store.completeOnboarding(progress)

        // Setup finished and automation resumed; the focus write failed.
        #expect(fixture.store.onboardingProgress.isCompleted)
        #expect(fixture.store.sessionState.automation == .running)
        #expect(fixture.store.sessionState.activeIntent == nil)

        // The runtime tries again within a second, and the focus begins.
        let retry = try #require(fixture.runtime.delays.last)
        #expect(retry <= 1)
        await fixture.runtime.fireIgnoringCancellation(
            at: fixture.runtime.delays.count - 1
        )
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("Reset remains available during interrupted onboarding")
    func resetDuringOnboarding() async throws {
        let configuration = GentleLoopConfiguration.fresh(
            makeID: UUID.init
        )
        var progress = OnboardingProgress.fresh(
            configuration: configuration,
            launchAtLoginEnabled: false
        )
        progress.moveForward()
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_785_321_600),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 100
            )
        )
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .paused(until: .indefinitely),
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: reading.wallTime,
                timeZone: TimeZone(secondsFromGMT: 0)!
            ),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { reading },
            configuration: configuration,
            onboardingProgress: progress,
            makeID: UUID.init
        )

        let effects = await store.send(.resetGentleLoop)

        #expect(effects == [.openOnboarding])
        #expect(store.onboardingProgress.currentStep == .value)
        #expect(!store.onboardingProgress.isCompleted)
    }

    private func verifyRestartRecovery(
        crashAfter phase: ResetRecoveryPhase?
    ) async throws {
        let fixture = try ResetFixture()
        let directory = try #require(fixture.store.dataStoreURL)
        await fixture.diagnostics.record(
            LocalDiagnosticEvent(
                category: .lifecycle,
                reason: .launchRecovery
            )
        )
        let freshConfiguration = GentleLoopConfiguration.fresh(
            makeID: UUID.init
        )
        // As a build before `OnboardingProgress.afterReset` wrote it.
        let freshOnboarding = OnboardingProgress.fresh(
            configuration: freshConfiguration,
            launchAtLoginEnabled: false
        )
        let planDate = SelectedDayPlanDate(
            year: 2026,
            month: 8,
            day: 10
        )
        let planStore = FileSelectedDayPlanStore(
            rootURL: directory.appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            )
        )
        _ = try PlanCommandService(
            store: planStore,
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: SelectedDayPlanWorkday(
                    isEnabled: true,
                    startMinute: 9 * 60,
                    endMinute: 20 * 60
                )
            )
        ).save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(),
                kind: .rest,
                startMinute: 12 * 60,
                endMinute: 12 * 60 + 30,
                note: "Remove on recovery"
            )],
            for: planDate,
            expectedRevision: 0,
            within: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        try ResetRecoveryCoordinator.begin(
            in: directory,
            configuration: freshConfiguration,
            onboardingProgress: freshOnboarding
        )
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let restartReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_785_408_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 200
            )
        )
        if let phase {
            _ = try ResetRecoveryCoordinator.resumeIfNeeded(
                in: directory,
                at: restartReading,
                timeZoneIdentifier: timeZone.identifier,
                launchAtLoginManager:
                    ResetLaunchAtLoginManager(isEnabled: true),
                through: phase
            )
        }

        let launchAtLogin = ResetLaunchAtLoginManager(
            isEnabled: true
        )
        let notifications = ResetNotificationScheduler()
        let icon = RecordedIconPreference(.intervals)
        let bootstrap = try AppBootstrap.make(
            configuration: .live,
            liveClock: { restartReading },
            liveTimeZone: timeZone,
            liveDataStoreURL: directory,
            liveScheduleNotificationScheduler: notifications,
            liveLaunchAtLoginManager: launchAtLogin,
            liveIconPreference: icon.preference,
            makeID: UUID.init
        )
        #expect(bootstrap.store.iconPreference === icon.preference)

        #expect(
            bootstrap.store.configuration == freshConfiguration
        )
        // Recovery still resumes automation at Finish Setup.
        #expect(
            bootstrap.store.onboardingProgress
                == .afterReset(configuration: freshConfiguration)
        )
        #expect(
            bootstrap.store.sessionState.activeIntent == nil
        )
        #expect(
            bootstrap.store.sessionState.completedIntents.isEmpty
        )
        #expect(
            bootstrap.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
        #expect(!launchAtLogin.isEnabled)
        #expect(
            try FileEntitlementLedgerStore(
                url: directory.appending(
                    path: "entitlement-v1.json",
                    directoryHint: .notDirectory
                )
            ).load() == .empty
        )
        #expect(
            !FileManager.default.fileExists(
                atPath: directory.appending(
                    path: "diagnostics-v1.json",
                    directoryHint: .notDirectory
                ).path
            )
        )
        #expect(ResetRecoveryCoordinator.isPending(in: directory))
        #expect(try planStore.load(for: planDate) == nil)

        await bootstrap.store.startRuntime()

        #expect(await notifications.lastBatch() == [])
        #expect(
            !ResetRecoveryCoordinator.isPending(in: directory)
        )
        // The resumed completion removes the icon choice and updates the
        // live selection.
        #expect(icon.preference.style == .rhythmRing)
        #expect(icon.stored == nil)
        #expect(icon.removals >= 1)
    }

    @Test("A committed reset removes the device icon choice")
    func successfulResetRestoresDefaultIcon() async throws {
        let icon = RecordedIconPreference(.intervals)
        let fixture = try ResetFixture(iconPreference: icon.preference)
        await fixture.store.startRuntime()

        let effects = await fixture.store.send(.resetGentleLoop)

        #expect(effects == [.openOnboarding])
        #expect(fixture.store.iconPreference.style == .rhythmRing)
        #expect(icon.stored == nil)
        #expect(icon.removals == 1)
    }

    @Test("A rolled-back reset keeps the device icon choice")
    func rolledBackResetKeepsIcon() async throws {
        let icon = RecordedIconPreference(.intervals)
        let fixture = try ResetFixture(
            blocksEntitlementClear: true,
            iconPreference: icon.preference
        )
        await fixture.store.startRuntime()

        #expect((await fixture.store.send(.resetGentleLoop)).isEmpty)
        #expect(!ResetRecoveryCoordinator.isPending(in: fixture.store.dataStoreURL))
        #expect(icon.preference.style == .intervals)
        #expect(icon.stored == "intervals")
        #expect(icon.removals == 0)
    }

    @Test("A failed reset awaiting relaunch keeps the icon choice in this process")
    func quarantinedResetKeepsIcon() async throws {
        let icon = RecordedIconPreference(.intervals)
        let fixture = try ResetFixture(
            configurationStoreWrapper: {
                FailingRollbackConfigurationStore(backing: $0)
            },
            iconPreference: icon.preference
        )
        await fixture.store.startRuntime()

        #expect((await fixture.store.send(.resetGentleLoop)).isEmpty)
        #expect(fixture.store.resetRecoveryRequiresRelaunch)
        #expect(await fixture.store.completePendingResetRecovery() == false)
        #expect(icon.preference.style == .intervals)
        #expect(icon.removals == 0)
    }

    @Test("Clear History keeps the device icon choice")
    func clearHistoryKeepsIcon() async throws {
        let icon = RecordedIconPreference(.intervals)
        let fixture = try ResetFixture(iconPreference: icon.preference)
        await fixture.store.startRuntime()
        #expect(!fixture.store.sessionState.completedIntents.isEmpty)

        _ = await fixture.store.send(.deleteHistory)

        #expect(fixture.store.sessionState.completedIntents.isEmpty)
        #expect(icon.preference.style == .intervals)
        #expect(icon.stored == "intervals")
        #expect(icon.removals == 0)
    }
}

/// An in-memory icon preference that records storage effects, so reset tests
/// never read or write the real defaults domain.
@MainActor
private final class RecordedIconPreference {
    private(set) var stored: String?
    private(set) var removals = 0
    private(set) var preference: GentleLoopIconPreference!

    init(_ initial: GentleLoopIconStyle) {
        stored = initial.rawValue
        preference = GentleLoopIconPreference(
            load: { [unowned self] in self.stored },
            save: { [unowned self] in self.stored = $0 },
            remove: { [unowned self] in
                self.stored = nil
                self.removals += 1
            }
        )
    }
}

@MainActor
private struct ResetFixture {
    let store: GentleLoopAppStore
    let sessionStore: FileSessionSnapshotStore
    let configurationStore: FileGentleLoopConfigurationStore
    let onboardingStore: FileOnboardingProgressStore
    let entitlementStore: FileEntitlementLedgerStore
    let diagnostics: LocalDiagnostics
    let diagnosticsURL: URL
    let notifications: ResetNotificationScheduler
    let runtime: LeakyRuntimeWakeScheduler

    init(
        notificationSchedulerOverride:
            (any ScheduleNotificationScheduling)? = nil,
        sessionStoreWrapper:
            ((FileSessionSnapshotStore)
                -> any SessionSnapshotStoring)? = nil,
        configurationStoreWrapper:
            ((FileGentleLoopConfigurationStore)
                -> any GentleLoopConfigurationStoring)? = nil,
        // A folder in the old access file's place, so Reset's last
        // rollback-capable step fails.
        blocksEntitlementClear: Bool = false,
        iconPreference: GentleLoopIconPreference? = nil
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-reset-\(UUID())",
                directoryHint: .isDirectory
            )
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let now = try Self.localDate(
            "2026-07-27T09:30:00",
            timeZone: timeZone
        )
        let scopeID = UUID()
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 10_000
            )
        )
        let activeRest = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: now.addingTimeInterval(-60),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 9_940
                ),
                plannedDuration: 10 * 60
            )
        )
        let priorFocus = Intent(
            id: UUID(),
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: now.addingTimeInterval(-2_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 8_000
                ),
                plannedDuration: 20 * 60
            )
        )
        let sessionState = SessionState(
            activeIntent: activeRest,
            automation: .running,
            completedIntents: [
                CompletedIntent(
                    intent: priorFocus,
                    endedAt: now.addingTimeInterval(-800),
                    reason: .completed
                ),
            ],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )
        sessionStore = FileSessionSnapshotStore(
            url: directory.appending(
                path: "session-v1.json",
                directoryHint: .notDirectory
            )
        )
        let snapshot = SessionSnapshot(
            state: sessionState,
            lastDurableObservation: reading,
            greatestTrustedWallTime: now,
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: timeZone.identifier
        )
        try sessionStore.save(snapshot)
        try sessionStore.save(snapshot)
        let persistence = try SessionPersistenceCoordinator.open(
            fileStore: sessionStoreWrapper?(sessionStore)
                ?? sessionStore,
            initialState: sessionState,
            launchReading: reading,
            timeZoneIdentifier: timeZone.identifier,
            makeID: UUID.init
        )

        let schedule = ScheduleRule(
            id: UUID(),
            revision: 0,
            kind: .rest,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 15, minute: 0),
            duration: 10 * 60,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 10 * 60,
            timeZoneMode: .floatingLocal
        )
        var configuration = GentleLoopConfiguration.fresh(
            makeID: UUID.init
        )
        configuration.workdayRules = configuration.workdayRules.map {
            rule in
            WorkdayRule(
                id: rule.id,
                revision: rule.revision,
                weekday: rule.weekday,
                enabled: rule.weekday == .monday,
                localStartTime: rule.localStartTime,
                localEndTime: rule.localEndTime
            )
        }
        configuration.scheduleRules = [schedule]
        configuration.interruptionProtection =
            .recommended.excluding(
                bundleIdentifier: "com.example.editor"
            )
        configuration.breakExperience =
            BreakExperienceConfiguration(
                enforcementStyle: .immersive,
                soundEnabled: true,
                displaySelection: .mainDisplay
            )
        try configuration.validate()
        configurationStore = FileGentleLoopConfigurationStore(
            url: directory.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        )
        try configurationStore.save(configuration)
        try configurationStore.save(configuration)

        let onboarding = OnboardingProgress.completed(
            configuration: configuration,
            launchAtLoginEnabled: true
        )
        onboardingStore = FileOnboardingProgressStore(
            url: directory.appending(
                path: "onboarding-v1.json",
                directoryHint: .notDirectory
            )
        )
        try onboardingStore.save(onboarding)
        try onboardingStore.save(onboarding)

        let partition = EntitlementPartitionID(
            environment: .sandbox,
            appTransactionID: "reset-fixture"
        )
        let cachedEvidence = Self.evidence(
            partition: partition,
            transactionID: 41,
            digest: "cached-before-reset",
            at: now.addingTimeInterval(-100)
        )
        let ledger = EntitlementLedger(
            partitions: [
                EntitlementPartitionRecord(
                    id: partition,
                    evidence: [cachedEvidence],
                    fullUnlockResolvedAbsent: false,
                    lastVerifiedAt: now.addingTimeInterval(-90)
                ),
            ],
            greatestTrustedWallTime: now.addingTimeInterval(-90)
        )
        entitlementStore = FileEntitlementLedgerStore(
            url: directory.appending(
                path: "entitlement-v1.json",
                directoryHint: .notDirectory
            )
        )
        try entitlementStore.save(ledger)
        try entitlementStore.save(ledger)
        if blocksEntitlementClear {
            try FileManager.default.removeItem(at: entitlementStore.url)
            try FileManager.default.createDirectory(
                at: entitlementStore.url,
                withIntermediateDirectories: false
            )
        }

        diagnosticsURL = directory.appending(
            path: "diagnostics-v1.json",
            directoryHint: .notDirectory
        )
        diagnostics = LocalDiagnostics(
            storage: FileLocalDiagnosticsStorage(
                url: diagnosticsURL
            ),
            now: { now }
        )
        notifications = ResetNotificationScheduler()
        runtime = LeakyRuntimeWakeScheduler()
        let launchAtLogin = ResetLaunchAtLoginManager(
            isEnabled: true
        )
        store = GentleLoopAppStore(
            sessionState: persistence.launchState,
            sessionPersistence: persistence,
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            dataStoreURL: directory,
            clock: { reading },
            configuration: configuration,
            configurationStore:
                configurationStoreWrapper?(configurationStore)
                    ?? configurationStore,
            onboardingProgress: onboarding,
            onboardingProgressStore: onboardingStore,
            launchAtLoginManager: launchAtLogin,
            scheduleNotificationScheduler:
                notificationSchedulerOverride ?? notifications,
            runtimeScheduler: runtime,
            breakPresentationIntentID: activeRest.id,
            diagnostics: diagnostics,
            iconPreference: iconPreference,
            makeID: UUID.init
        )
    }

    func backupURL(for url: URL) -> URL {
        url.deletingPathExtension()
            .appendingPathExtension("backup.json")
    }

    private static func localDate(
        _ value: String,
        timeZone: TimeZone
    ) throws -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return try #require(formatter.date(from: value))
    }

    private static func evidence(
        partition: EntitlementPartitionID,
        transactionID: UInt64,
        digest: String,
        at date: Date
    ) -> VerifiedEntitlementEvidence {
        VerifiedEntitlementEvidence(
            partitionID: partition,
            transactionID: transactionID,
            originalID: 42,
            productID: EntitlementProduct.fullUnlock.productID,
            originalPurchaseDate: date,
            purchaseDate: date,
            signedDate: date,
            revocationDate: nil,
            ownership: .purchased,
            digest: digest
        )
    }
}

private final class ResetSessionWriteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var total: Int {
        lock.withLock {
            count
        }
    }

    func record() {
        lock.withLock {
            count += 1
        }
    }
}

private struct RecordingResetSessionStore:
    SessionSnapshotStoring
{
    let backing: FileSessionSnapshotStore
    let recorder: ResetSessionWriteRecorder

    func load() throws -> SessionSnapshot? {
        try backing.load()
    }

    func save(_ snapshot: SessionSnapshot) throws {
        recorder.record()
        try backing.save(snapshot)
    }

    func replaceForReset(_ snapshot: SessionSnapshot) throws {
        recorder.record()
        try backing.replaceForReset(snapshot)
    }
}

/// Once armed, fails the next session write it matches: by default one
/// that would set automation running.
private final class SessionWriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private let matches: @Sendable (SessionSnapshot) -> Bool

    init(
        matching matches: @escaping @Sendable (SessionSnapshot) -> Bool = {
            $0.state.automation == .running
        }
    ) {
        self.matches = matches
    }

    func arm() { lock.withLock { armed = true } }

    func shouldFail(_ snapshot: SessionSnapshot) -> Bool {
        lock.withLock {
            guard armed, matches(snapshot) else {
                return false
            }
            armed = false
            return true
        }
    }
}

private struct FailingSessionStore: SessionSnapshotStoring {
    let backing: FileSessionSnapshotStore
    let failure: SessionWriteFailure

    func load() throws -> SessionSnapshot? {
        try backing.load()
    }

    func save(_ snapshot: SessionSnapshot) throws {
        if failure.shouldFail(snapshot) {
            throw CocoaError(.fileWriteUnknown)
        }
        try backing.save(snapshot)
    }

    func replaceForReset(_ snapshot: SessionSnapshot) throws {
        try backing.replaceForReset(snapshot)
    }
}

private actor ResetNotificationScheduler:
    ScheduleNotificationScheduling
{
    private var batches: [[ScheduleNotificationRequest]] = []

    func replacePending(
        with requests: [ScheduleNotificationRequest],
        now _: Date
    ) {
        batches.append(requests)
    }

    func lastBatch() -> [ScheduleNotificationRequest]? {
        batches.last
    }
}

private actor ThrowingResetNotificationScheduler:
    ScheduleNotificationScheduling
{
    func replacePending(
        with _: [ScheduleNotificationRequest],
        now _: Date
    ) throws {
        throw ResetTestError.requestedFailure
    }
}

@MainActor
private final class LeakyRuntimeWakeScheduler:
    RuntimeWakeScheduling
{
    private var actions: [@MainActor () async -> Void] = []
    private(set) var delays: [TimeInterval] = []

    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        actions.append(action)
        delays.append(delay)
        return ResetRuntimeWakeCancellation()
    }

    func fireIgnoringCancellation(at index: Int) async {
        await actions[index]()
    }
}

@MainActor
private final class ResetRuntimeWakeCancellation:
    RuntimeWakeCancellation
{
    func cancel() {}
}

@MainActor
private final class ResetLaunchAtLoginManager:
    LaunchAtLoginManaging
{
    private(set) var isEnabled: Bool

    init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    func setEnabled(_ enabled: Bool) throws {
        isEnabled = enabled
    }
}

private struct FailingResetConfigurationStore:
    GentleLoopConfigurationStoring
{
    let configuration: GentleLoopConfiguration

    func load() throws -> GentleLoopConfiguration? {
        configuration
    }

    func save(_ configuration: GentleLoopConfiguration) throws {}

    func replaceForReset(
        _ configuration: GentleLoopConfiguration
    ) throws {
        throw ResetTestError.requestedFailure
    }
}

private struct FailingRollbackConfigurationStore:
    GentleLoopConfigurationStoring
{
    let backing: FileGentleLoopConfigurationStore

    func load() throws -> GentleLoopConfiguration? {
        try backing.load()
    }

    func save(
        _ configuration: GentleLoopConfiguration
    ) throws {
        try backing.save(configuration)
    }

    func replaceForReset(
        _ configuration: GentleLoopConfiguration
    ) throws {
        throw ResetTestError.requestedFailure
    }
}

private enum ResetTestError: Error {
    case requestedFailure
}
