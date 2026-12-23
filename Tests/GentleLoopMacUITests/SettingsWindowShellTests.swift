import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Settings window shell")
struct SettingsWindowShellTests {
    @Test("Settings use a fixed sidebar and scrolling detail")
    func settingsViewStructure() throws {
        let source = try source(
            at: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/GentleLoopSettingsView.swift"
        )

        #expect(!source.contains("TabView"))
        #expect(source.contains("private var sidebar: some View"))
        #expect(source.contains(".listStyle(.sidebar)"))
        #expect(source.contains("private var detailArea: some View"))

        let detail = try #require(
            source.range(of: "private var detailArea: some View")
        )
        let content = try #require(
            source.range(of: "@ViewBuilder\n    private var pageContent")
        )
        let detailBody = source[detail.lowerBound ..< content.lowerBound]
        let header = try #require(detailBody.range(of: "pageHeader"))
        let scrollingContent = try #require(
            detailBody.range(of: "pageContent")
        )
        #expect(header.lowerBound < scrollingContent.lowerBound)
        #expect(!detailBody.contains("ScrollView"))
        #expect(detailBody.contains(
            ".scrollPosition($detailScrollPosition)"
        ))
        #expect(source.contains(
            ".onKeyPress(keys: [.pageUp, .pageDown])"
        ))
    }

    @Test("The settings pages remain sidebar destinations")
    func sidebarDestinations() throws {
        let source = try source(
            at: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/GentleLoopSettingsView.swift"
        )

        for destination in [
            "settings.general",
            "schedule.title",
            "settings.appearance",
            "settings.protection",
            "settings.support",
        ] {
            #expect(source.contains(destination))
        }
        #expect(source.contains("@State private var selection:"))
        #expect(source.contains("selection: sidebarSelection"))
    }

    @Test("Configuration controls auto-save without a global save footer")
    func immediatePersistenceStructure() throws {
        let source = try source(
            at: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/GentleLoopSettingsView.swift"
        )

        #expect(!source.contains("Text(L10n.string(\"settings.save\"))"))
        #expect(!source.contains("saveSection"))
        #expect(!source.contains("AccessibilityID.settingsSave"))
        #expect(!source.contains("AccessibilityID.settingsProtectionSave"))
        #expect(source.contains(".onChange(of: draft.cadence)"))
        #expect(source.contains(".onChange(of: draft.workdays)"))
        #expect(source.contains(".onChange(of: draft.breakExperience)"))
        #expect(source.contains(
            ".onChange(of: draft.interruptionProtection)"
        ))
        #expect(source.contains(
            "try await store.updateConfiguration(configuration)"
        ))
        #expect(source.contains("autosave.flush()"))
        #expect(source.contains(".accessibilityAddTraits(.updatesFrequently)"))
        #expect(source.contains(".accessibilityLabel("))
    }

    @Test("Settings scene is resizable and keeps standard restoration")
    func settingsSceneConfiguration() throws {
        let source = try source(
            at: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
        )
        let settingsStart = try #require(source.range(of:
            "        Window(\n"
                + "            GentleLoopLocalization.string("
                + "\"settings.title\")"
        ))
        let remainder = source[settingsStart.upperBound...]
        let bodyEnd = try #require(remainder.range(of: "\n    }\n"))
        let nextWindow = remainder.range(of: "\n        Window(")
        // Inspect Settings and all its modifiers, not a later sibling scene
        // such as Temporal Lab, which intentionally disables restoration.
        let settingsEnd = min(
            nextWindow?.lowerBound ?? bodyEnd.lowerBound,
            bodyEnd.lowerBound
        )
        let settingsScene = source[settingsStart.lowerBound..<settingsEnd]

        #expect(settingsScene.contains("Window("))
        #expect(settingsScene.contains(
            "GentleLoopSettingsWindowMetrics"
        ))
        #expect(settingsScene.contains(
            ".windowResizability(.contentMinSize)"
        ))
        #expect(!settingsScene.contains(".restorationBehavior(.disabled)"))
    }

    @Test("Existing settings entry points open the named window")
    func settingsEntryPoints() throws {
        let source = try source(
            at: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
        )

        #expect(!source.contains("@Environment(\\.openSettings)"))
        #expect(source.contains("openWindow(id: \"settings\")"))
        #expect(source.contains(
            "CommandGroup(replacing: .appSettings)"
        ))
        #expect(source.contains(
            ".keyboardShortcut(\",\", modifiers: .command)"
        ))
    }

    @Test("Settings window has a practical minimum and larger default")
    func settingsWindowMetrics() {
        let minimum = GentleLoopSettingsWindowMetrics.minimumContentSize
        let defaultSize = GentleLoopSettingsWindowMetrics.defaultContentSize

        #expect(minimum.width >= 700)
        #expect(minimum.height >= 480)
        #expect(defaultSize.width > minimum.width)
        #expect(defaultSize.height > minimum.height)
    }

    @Test("Page keys move by a viewport and clamp to content bounds")
    func pageKeyTargets() {
        #expect(GentleLoopSettingsScrollPaging.targetY(
            currentY: 0,
            contentHeight: 2_000,
            containerHeight: 500,
            direction: .down
        ) == 450)
        #expect(GentleLoopSettingsScrollPaging.targetY(
            currentY: 1_400,
            contentHeight: 2_000,
            containerHeight: 500,
            direction: .down
        ) == 1_500)
        #expect(GentleLoopSettingsScrollPaging.targetY(
            currentY: 1_000,
            contentHeight: 2_000,
            containerHeight: 500,
            direction: .up
        ) == 550)
        #expect(GentleLoopSettingsScrollPaging.targetY(
            currentY: 200,
            contentHeight: 300,
            containerHeight: 500,
            direction: .down
        ) == 0)
    }

    @Test("Closing during a write flushes the newest draft in order")
    @MainActor
    func closeFlushSerializesNewestDraft() async {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = initial
        var writes: [GentleLoopConfiguration] = []
        var firstWriteStarted = false
        var resumeFirstWrite: CheckedContinuation<Void, Never>?
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { current },
            persist: { candidate in
                writes.append(candidate)
                if writes.count == 1 {
                    firstWriteStarted = true
                    await withCheckedContinuation { continuation in
                        resumeFirstWrite = continuation
                    }
                }
                guard candidate.isValidSuccessor(of: current) else {
                    throw GentleLoopConfigurationApplicationError.conflict
                }
                current = candidate
            },
            sleep: { _ in }
        )

        var firstDraft = GentleLoopConfigurationDraft(initial)
        firstDraft.cadence.focusMinutes += 5
        coordinator.submit(draft: firstDraft, domain: .cadence)
        await waitUntil { firstWriteStarted }

        var newestDraft = GentleLoopConfigurationDraft(initial)
        newestDraft.cadence.shortRestMinutes += 5
        coordinator.submit(draft: newestDraft, domain: .cadence)
        coordinator.flush()
        resumeFirstWrite?.resume()
        await coordinator.waitUntilIdle()

        #expect(writes.count == 2)
        #expect(current.revision == initial.revision + 2)
        #expect(
            current.routineCadence.focusDuration
                == TimeInterval(newestDraft.cadence.focusMinutes * 60)
        )
        #expect(
            current.routineCadence.shortRestDuration
                == TimeInterval(
                    newestDraft.cadence.shortRestMinutes * 60
                )
        )
        #expect(coordinator.status == .saved)
    }

    @Test("A concurrent configuration conflict rebases and retries")
    @MainActor
    func conflictRebasesLatestDraft() async throws {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var externalDraft = GentleLoopConfigurationDraft(initial)
        externalDraft.interruptionProtection.idleThresholdMinutes += 1
        let external = try externalDraft.configuration()
        var current = initial
        var attempts = 0
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { current },
            persist: { candidate in
                attempts += 1
                if attempts == 1 {
                    current = external
                    throw GentleLoopConfigurationApplicationError.conflict
                }
                guard candidate.isValidSuccessor(of: current) else {
                    throw GentleLoopConfigurationApplicationError.conflict
                }
                current = candidate
            },
            sleep: { _ in }
        )

        var settingsDraft = GentleLoopConfigurationDraft(initial)
        settingsDraft.cadence.headsUpSeconds += 5
        coordinator.submit(draft: settingsDraft, domain: .cadence)
        coordinator.flush()
        await coordinator.waitUntilIdle()

        #expect(attempts == 2)
        #expect(current.revision == initial.revision + 2)
        #expect(
            current.interruptionProtection.idleThreshold
                == external.interruptionProtection.idleThreshold
        )
        #expect(
            current.routineCadence.headsUpDuration
                == TimeInterval(settingsDraft.cadence.headsUpSeconds)
        )
        #expect(coordinator.status == .saved)
    }

    @Test("Clearing transient feedback never hides a save error")
    @MainActor
    func transientFeedbackPreservesErrors() async {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { initial },
            persist: { _ in
                throw GentleLoopConfigurationApplicationError.conflict
            },
            sleep: { _ in }
        )
        var draft = GentleLoopConfigurationDraft(initial)
        draft.cadence.focusMinutes += 5

        coordinator.submit(draft: draft, domain: .cadence)
        coordinator.flush()
        await coordinator.waitUntilIdle()
        guard case .error = coordinator.status else {
            Issue.record("Expected a persistent save error")
            return
        }

        coordinator.clearSettledStatus()

        guard case .error = coordinator.status else {
            Issue.record("Transient cleanup hid the save error")
            return
        }
        #expect(coordinator.failedDomains == [.cadence])
    }

    #if DEBUG
    // This case tests the Debug-only failure injection control itself.
    @Test("Internal save-state fixtures expose validation and storage failures")
    @MainActor
    func internalSaveFailureFixtures() async {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var persistCalls = 0
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { initial },
            persist: { _ in persistCalls += 1 },
            sleep: { _ in }
        )
        let draft = GentleLoopConfigurationDraft(initial)

        coordinator.injectNextFailure(.validation)
        coordinator.submit(draft: draft, domain: .cadence)
        coordinator.flush()
        await coordinator.waitUntilIdle()
        #expect(
            coordinator.status
                == .error("settings.error.invalid_cadence")
        )

        coordinator.injectNextFailure(.storage)
        coordinator.submit(draft: draft, domain: .cadence)
        coordinator.flush()
        await coordinator.waitUntilIdle()
        #expect(
            coordinator.status
                == .error("settings.error.save_failed")
        )
        #expect(persistCalls == 0)
    }

    #endif

    @Test("The global save error is concise while details stay inline")
    func conciseGlobalSaveError() {
        #expect(
            GentleLoopSettingsAutosavePresentation.headerMessage(
                destination: "General",
                failureTitle: "Couldn’t Save"
            ) == "Couldn’t Save · General"
        )
    }

    @Test("A failed domain is retried with the next edited domain")
    @MainActor
    func failedDomainRetriesAcrossPages() async {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = initial
        var attempts = 0
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { current },
            persist: { candidate in
                attempts += 1
                if attempts == 1 {
                    throw GentleLoopConfigurationApplicationError
                        .runtimeReconciliationFailed
                }
                current = candidate
            },
            sleep: { _ in }
        )
        var failedDraft = GentleLoopConfigurationDraft(initial)
        failedDraft.cadence.focusMinutes += 5
        coordinator.submit(draft: failedDraft, domain: .cadence)
        coordinator.flush()
        await coordinator.waitUntilIdle()

        var nextDraft = failedDraft
        nextDraft.breakExperience.soundEnabled.toggle()
        coordinator.submit(
            draft: nextDraft,
            domain: .breakExperience
        )
        coordinator.flush()
        await coordinator.waitUntilIdle()

        #expect(attempts == 2)
        #expect(
            current.routineCadence.focusDuration
                == TimeInterval(nextDraft.cadence.focusMinutes * 60)
        )
        #expect(
            current.breakExperience.soundEnabled
                == nextDraft.breakExperience.soundEnabled
        )
        #expect(coordinator.status == .saved)
    }

    @Test("An overlapping page edit absorbs a save that fails in flight")
    @MainActor
    func overlappingEditAbsorbsInFlightFailure() async {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = initial
        var attempts = 0
        var resumeFirst: CheckedContinuation<Void, Never>?
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { current },
            persist: { candidate in
                attempts += 1
                if attempts == 1 {
                    await withCheckedContinuation { continuation in
                        resumeFirst = continuation
                    }
                    throw GentleLoopConfigurationApplicationError
                        .runtimeReconciliationFailed
                }
                current = candidate
            },
            sleep: { _ in }
        )
        var firstDraft = GentleLoopConfigurationDraft(initial)
        firstDraft.cadence.focusMinutes += 5
        coordinator.submit(draft: firstDraft, domain: .cadence)
        coordinator.flush()
        await waitUntil { resumeFirst != nil }

        var overlappingDraft = firstDraft
        overlappingDraft.breakExperience.soundEnabled.toggle()
        coordinator.submit(
            draft: overlappingDraft,
            domain: .breakExperience
        )
        coordinator.flush()
        resumeFirst?.resume()
        await coordinator.waitUntilIdle()

        #expect(attempts == 2)
        #expect(
            current.routineCadence.focusDuration
                == TimeInterval(overlappingDraft.cadence.focusMinutes * 60)
        )
        #expect(
            current.breakExperience.soundEnabled
                == overlappingDraft.breakExperience.soundEnabled
        )
        #expect(coordinator.status == .saved)
    }

    @Test("Navigation suppresses success from an in-flight prior page save")
    @MainActor
    func navigationSuppressesStaleSuccess() async {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = initial
        var resumeWrite: CheckedContinuation<Void, Never>?
        let coordinator = GentleLoopSettingsAutosaveCoordinator(
            debounceDuration: .zero,
            currentConfiguration: { current },
            persist: { candidate in
                await withCheckedContinuation { continuation in
                    resumeWrite = continuation
                }
                current = candidate
            },
            sleep: { _ in }
        )
        var draft = GentleLoopConfigurationDraft(initial)
        draft.cadence.focusMinutes += 5
        coordinator.submit(draft: draft, domain: .cadence)
        coordinator.flush()
        await waitUntil { resumeWrite != nil }

        coordinator.suppressSettledFeedback()
        resumeWrite?.resume()
        await coordinator.waitUntilIdle()

        #expect(coordinator.status == .idle)
        #expect(current != initial)
    }

    @Test("Orderly termination drains Settings before store shutdown")
    func orderlyTerminationDrainsAutosave() throws {
        let appSource = try source(
            at: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
        )
        let drain = "await GentleLoopSettingsAutosaveShutdown.flushAndWait()"
        let shutdown = "await store?.prepareForOrderlyShutdown()"
        let drainRange = try #require(appSource.range(of: drain))
        let shutdownRange = try #require(appSource.range(of: shutdown))
        #expect(drainRange.lowerBound < shutdownRange.lowerBound)
    }

    @Test("Menu-bar Quit drains autosave before dispatching termination")
    @MainActor
    func menuBarQuitDrainsBeforeStoreAction() async {
        var events: [String] = []

        _ = await GentleLoopAutosaveAwareActionDispatcher.send(
            .quit,
            flushAutosave: { events.append("flush") },
            sendToStore: { action in
                events.append(action == .quit ? "quit" : "other")
                return [.terminate]
            }
        )

        #expect(events == ["flush", "quit"])
    }

    @Test("Reset drains pending Settings writes before clearing data")
    func resetDrainsAutosave() throws {
        let source = try source(
            at: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/GentleLoopSettingsView.swift"
        )
        let drain = "await autosave.flushAndWait()"
        let reset = "let effects = await store.send(.resetGentleLoop)"
        let drainRange = try #require(source.range(of: drain))
        let resetRange = try #require(source.range(of: reset))
        #expect(drainRange.lowerBound < resetRange.lowerBound)
    }

    private func source(at relativePath: String) throws -> String {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: repositoryRoot.appending(path: relativePath),
            encoding: .utf8
        )
    }

    @MainActor
    private func waitUntil(
        _ condition: () -> Bool
    ) async {
        for _ in 0 ..< 1_000 {
            if condition() {
                return
            }
            await Task.yield()
        }
        Issue.record("Timed out waiting for the autosave test condition")
    }
}
