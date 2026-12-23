import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Protected selection runtime boundary")
@MainActor
struct ProtectedApplicationRuntimeBoundaryTests {
    @Test("Selection-only add and remove leave runtime, wakes and notifications untouched")
    func selectionOnlyDoesNotReconcile() async throws {
        let rig = try Rig()
        await rig.store.startRuntime()
        _ = await rig.store.send(.startFocus)
        let state = rig.store.sessionState
        #expect(state.activeIntent != nil)
        let priorProtection = rig.store.currentProtectionEvaluation()
        let reads = rig.clockReads
        let notificationWrites = await rig.notifications.writes
        let wakeChanges = rig.scheduler.changes
        let initial = rig.store.configuration
        var draft = GentleLoopConfigurationDraft(initial)
        draft.protectedApplications = [selected]
        try await rig.store.updateConfiguration(draft.configuration())
        #expect(rig.store.configuration.protectedApplications == [selected])
        #expect(rig.store.sessionState == state)
        #expect(rig.clockReads == reads)
        #expect(await rig.notifications.writes == notificationWrites)
        #expect(rig.scheduler.changes == wakeChanges)
        #expect(rig.store.currentProtectionEvaluation() == priorProtection)
        #expect(rig.store.configuration.interruptionProtection == initial.interruptionProtection)

        draft = GentleLoopConfigurationDraft(rig.store.configuration)
        draft.protectedApplications = ProtectedApplicationSelectionEditor.removing(
            bundleIdentifier: "TEST.FRONTMOST", from: draft.protectedApplications
        )
        let readsBeforeRemove = rig.clockReads
        try await rig.store.updateConfiguration(draft.configuration())
        #expect(rig.store.configuration.protectedApplications.isEmpty)
        #expect(rig.store.sessionState == state)
        #expect(rig.clockReads == readsBeforeRemove)
        #expect(await rig.notifications.writes == notificationWrites)
        #expect(rig.scheduler.changes == wakeChanges)
    }

    @Test("A mixed selection and runtime edit still uses established reconciliation")
    func mixedEditStillReconciles() async throws {
        let rig = try Rig()
        await rig.store.startRuntime()
        _ = await rig.store.send(.startFocus)
        let reads = rig.clockReads
        let writes = await rig.notifications.writes
        let wakeChanges = rig.scheduler.changes
        var draft = GentleLoopConfigurationDraft(rig.store.configuration)
        draft.protectedApplications = [selected]
        draft.cadence.focusMinutes = 45
        try await rig.store.updateConfiguration(draft.configuration())
        #expect(rig.store.configuration.protectedApplications == [selected])
        #expect(rig.store.configuration.routineCadence.focusDuration == 45 * 60)
        #expect(rig.clockReads > reads)
        #expect(await rig.notifications.writes > writes)
        #expect(rig.scheduler.changes > wakeChanges)
    }

    @Test("Failed selection persistence preserves configuration and causes no runtime work")
    func failedPersistence() async throws {
        let rig = try Rig(configurationStore: FailingStore())
        await rig.store.startRuntime()
        _ = await rig.store.send(.startFocus)
        let initial = rig.store.configuration
        let state = rig.store.sessionState
        #expect(state.activeIntent != nil)
        let reads = rig.clockReads
        let writes = await rig.notifications.writes
        let wakeChanges = rig.scheduler.changes
        var draft = GentleLoopConfigurationDraft(initial)
        draft.protectedApplications = [selected]
        await #expect(throws: SaveError.failed) {
            try await rig.store.updateConfiguration(draft.configuration())
        }
        #expect(rig.store.configuration == initial)
        #expect(rig.store.sessionState == state)
        #expect(rig.clockReads == reads)
        #expect(await rig.notifications.writes == writes)
        #expect(rig.scheduler.changes == wakeChanges)
    }

    @Test("Autosave reports failed selections, then retries while preserving concurrent settings")
    func autosaveFailureAndConcurrentRebase() async throws {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = initial
        var shouldFail = true
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { current },
            persist: { candidate in
                if shouldFail { throw SaveError.failed }
                current = candidate
            },
            sleep: { _ in }
        )
        var draft = GentleLoopConfigurationDraft(initial)
        draft.protectedApplications = [selected]
        autosave.submit(draft: draft, domain: .protectedApplications)
        await autosave.flushAndWait()
        #expect(autosave.status == .error("settings.error.save_failed"))
        #expect(autosave.failedDomains == [.protectedApplications])
        #expect(current == initial)
        var otherEditor = GentleLoopConfigurationDraft(current)
        otherEditor.cadence.focusMinutes = 45
        current = try otherEditor.configuration()
        shouldFail = false
        autosave.submit(draft: draft, domain: .protectedApplications)
        await autosave.flushAndWait()
        #expect(autosave.status == .saved)
        #expect(current.protectedApplications == [selected])
        #expect(current.routineCadence.focusDuration == 45 * 60)
        #expect(current.interruptionProtection == initial.interruptionProtection)
    }

    private var selected: ProtectedApplicationSelection {
        .init(bundleIdentifier: "Test.Frontmost", displayName: "Frontmost Editor")
    }
}

private enum SaveError: Error { case failed }

private struct FailingStore: GentleLoopConfigurationStoring {
    func load() throws -> GentleLoopConfiguration? { nil }
    func save(_ configuration: GentleLoopConfiguration) throws { throw SaveError.failed }
}

private actor SelectionNotificationSpy: ScheduleNotificationScheduling {
    private(set) var writes = 0
    func replacePending(with requests: [ScheduleNotificationRequest], now: Date) async throws {
        writes += 1
    }
}

@MainActor
private final class SelectionWakeSpy: RuntimeWakeScheduling, RuntimeWakeCancellation {
    private(set) var changes = 0
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        changes += 1
        return self
    }
    func cancel() { changes += 1 }
}

@MainActor
private final class Rig {
    private(set) var store: GentleLoopAppStore!
    var clockReads = 0
    let notifications = SelectionNotificationSpy()
    let scheduler = SelectionWakeSpy()

    init(configurationStore: (any GentleLoopConfigurationStoring)? = nil) throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(scopeID: UUID(), seconds: 100)
        )
        let timeZone = TimeZone(secondsFromGMT: 0)!
        var configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        configuration.interruptionProtection = InterruptionProtectionConfiguration(
            idleThreshold: 7 * 60, excludedBundleIdentifiers: ["test.legacy"]
        )
        store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil, automation: .running, completedIntents: [],
                routineCompletedFocusCount: 0, commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: timeZone),
            timeZone: timeZone,
            clock: { [unowned self] in clockReads += 1; return reading },
            protectionInputs: {
                InterruptionProtectionInputs(frontmostBundleIdentifier: "test.frontmost", conditionalContext: nil)
            },
            configuration: configuration,
            configurationStore: configurationStore,
            scheduleNotificationScheduler: notifications,
            runtimeScheduler: scheduler,
            makeID: UUID.init
        )
    }
}
