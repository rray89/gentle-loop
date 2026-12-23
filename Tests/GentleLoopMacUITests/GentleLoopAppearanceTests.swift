import AppKit
import Foundation
import SwiftUI
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Appearance preferences", .serialized)
struct GentleLoopAppearanceTests {
    @Test("Existing configuration schemas default to System and Warm without a rewrite")
    func legacyConfigurationDefaultsToSystem() throws {
        let original = GentleLoopConfiguration.fresh(makeID: UUID.init)
        #expect(original.appearance == .system)
        #expect(original.iconPalette == .warm)
        let encoded = try JSONEncoder().encode(original)
        var object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "appearance")
        object.removeValue(forKey: "iconPalette")
        for schema in 1...GentleLoopConfiguration.currentSchemaVersion {
            object["schemaVersion"] = schema
            let data = try JSONSerialization.data(withJSONObject: object)
            let decoded = try JSONDecoder().decode(GentleLoopConfiguration.self, from: data)
            #expect(decoded.appearance == .system)
            #expect(decoded.iconPalette == .warm)
            #expect(decoded.revision == original.revision)
            #expect(decoded.workdayRules == original.workdayRules)
        }
        #expect(GentleLoopConfiguration.currentSchemaVersion == 3)
    }

    @Test("Both icon palettes survive the existing atomic configuration store")
    func iconPalettePersistenceRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-icon-palette-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "configuration-v1.json")
        let persistence = FileGentleLoopConfigurationStore(url: url)
        var current = GentleLoopConfiguration.fresh(makeID: UUID.init)
        try persistence.save(current)

        for palette in GentleLoopRetiredIconPalette.allCases {
            var draft = GentleLoopConfigurationDraft(current)
            draft.iconPalette = palette
            let candidate = try draft.configuration()
            try persistence.save(candidate)
            let reopened = try #require(
                try FileGentleLoopConfigurationStore(url: url).load()
            )
            #expect(reopened.iconPalette == palette)
            #expect(reopened.appearance == current.appearance)
            #expect(reopened.isValidSuccessor(of: current))
            current = reopened
        }
    }

    @Test("Cool icon palette saves through the Settings autosave coordinator")
    @MainActor
    func coolIconPaletteAutosaves() async throws {
        let base = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = base
        var persistedCandidates: [GentleLoopConfiguration] = []
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { current },
            persist: { candidate in
                persistedCandidates.append(candidate)
                current = candidate
            }
        )
        var draft = GentleLoopConfigurationDraft(base)
        draft.iconPalette = .cool

        autosave.submit(draft: draft, domain: .appearance)
        await autosave.flushAndWait()

        #expect(autosave.status == .saved)
        #expect(persistedCandidates.count == 1)
        #expect(current.iconPalette == .cool)
        #expect(current.appearance == base.appearance)
    }

    @Test("Every appearance survives the existing atomic configuration store")
    func persistenceRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-appearance-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "configuration-v1.json")
        let persistence = FileGentleLoopConfigurationStore(url: url)
        var current = GentleLoopConfiguration.fresh(makeID: UUID.init)
        current.breakExperience.soundEnabled = true
        try persistence.save(current)
        for appearance in [GentleLoopAppearance.dark, .light, .system] {
            var draft = GentleLoopConfigurationDraft(current)
            draft.appearance = appearance
            let candidate = try draft.configuration()
            #expect(candidate.revision == current.revision + 1)
            #expect(candidate.isValidSuccessor(of: current))
            try persistence.save(candidate)
            let reopened = try #require(try FileGentleLoopConfigurationStore(url: url).load())
            #expect(reopened == candidate)
            #expect(reopened.workdayRules == current.workdayRules)
            #expect(reopened.routineCadence == current.routineCadence)
            #expect(reopened.breakExperience == current.breakExperience)
            current = reopened
        }
    }

    @Test("Appearance reopens from the M3 configuration blob without a schema change")
    func m3PersistenceRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-appearance-m3-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "appearance.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: url)
        let original = GentleLoopConfiguration.fresh(makeID: UUID.init)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: UUID(), configuration: try JSONEncoder().encode(original),
                session: nil, onboarding: nil, activeExecutionID: nil
            ),
            quarantine: []
        ))
        let persistence = M3GentleLoopConfigurationStore(repository: repository)
        var draft = GentleLoopConfigurationDraft(original)
        draft.appearance = .dark
        let candidate = try draft.configuration()
        try persistence.save(candidate)
        try repository.shutdown()

        let reopened = try CoreDataM3DataRepository.open(storeURL: url)
        defer { try? reopened.shutdown() }
        let loaded = try M3GentleLoopConfigurationStore(repository: reopened).load()
        #expect(loaded == candidate)
        #expect(CoreDataM3DataRepository.schemaVersion == 2)
        #expect(try reopened.loadSnapshot().actualIntervals.isEmpty)
    }

    @Test("Independent Schedule and Settings drafts preserve appearance in either order")
    func draftRebasingPreservesIndependentEdits() throws {
        let base = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var appearanceDraft = GentleLoopConfigurationDraft(base)
        appearanceDraft.appearance = .dark
        appearanceDraft.iconPalette = .cool
        var scheduleDraft = GentleLoopConfigurationDraft(base)
        scheduleDraft.workdays[1].enabled = true
        let scheduleSaved = try scheduleDraft.configuration()
        let combined = try appearanceDraft.rebasingCadenceEdits(
            from: base, onto: scheduleSaved
        ).configuration()
        #expect(combined.appearance == .dark)
        #expect(combined.iconPalette == .cool)
        #expect(combined.workdayRules == scheduleSaved.workdayRules)

        let appearanceSaved = try appearanceDraft.configuration()
        let reverse = try scheduleDraft.rebasingScheduleEdits(
            from: base, onto: appearanceSaved
        ).configuration()
        #expect(reverse.appearance == .dark)
        #expect(reverse.iconPalette == .cool)
        #expect(reverse.workdayRules == combined.workdayRules)
        #expect(reverse.revision == combined.revision)
    }

    @Test("Appearance autosave retries against the latest unrelated configuration")
    @MainActor
    func conflictPreservesLatestSettings() async throws {
        let base = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var current = base
        var external = GentleLoopConfigurationDraft(base)
        external.cadence.focusMinutes = 45
        external.breakExperience.soundEnabled.toggle()
        external.workdays[1].enabled = true
        let externalSaved = try external.configuration()
        var attempts = 0
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { current },
            persist: { candidate in
                attempts += 1
                if attempts == 1 {
                    current = externalSaved
                    throw GentleLoopConfigurationApplicationError.conflict
                }
                #expect(candidate.isValidSuccessor(of: current))
                current = candidate
            }
        )
        var draft = GentleLoopConfigurationDraft(base)
        draft.appearance = .light
        draft.iconPalette = .cool
        autosave.submit(draft: draft, domain: .appearance)
        await autosave.flushAndWait()
        #expect(attempts == 2)
        #expect(current.appearance == .light)
        #expect(current.iconPalette == .cool)
        #expect(current.routineCadence == externalSaved.routineCadence)
        #expect(current.breakExperience == externalSaved.breakExperience)
        #expect(current.workdayRules == externalSaved.workdayRules)
        #expect(autosave.status == .saved)
    }

    @Test("A failed appearance save remains visible and retries with the next edit")
    @MainActor
    func failedSaveDoesNotClaimSavedOrApplyAppearance() async throws {
        let base = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let state = AppearanceState(base)
        var applied: [NSAppearance.Name?] = []
        let monitor = SystemAppearanceMonitor(
            readPreference: { state.configuration.appearance },
            apply: { applied.append($0?.name) }
        )
        var attempts = 0
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { state.configuration },
            persist: { candidate in
                attempts += 1
                if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
                state.configuration = candidate
            }
        )
        var draft = GentleLoopConfigurationDraft(base)
        draft.appearance = .dark
        draft.iconPalette = .cool
        autosave.submit(draft: draft, domain: .appearance)
        await autosave.flushAndWait()
        guard case .error = autosave.status else {
            Issue.record("Appearance storage failure was reported as saved")
            return
        }
        #expect(autosave.failedDomains == [.appearance])
        #expect(state.configuration == base)
        #expect(state.configuration.iconPalette == .warm)
        #expect(applied == [nil])
        autosave.clearSettledStatus()
        guard case .error = autosave.status else {
            Issue.record("Transient feedback cleanup hid the appearance error")
            return
        }
        draft.breakExperience.soundEnabled.toggle()
        autosave.submit(draft: draft, domain: .breakExperience)
        await autosave.flushAndWait()
        await waitUntil { applied.last == .some(.darkAqua) }
        #expect(autosave.status == .saved)
        #expect(state.configuration.appearance == .dark)
        #expect(state.configuration.iconPalette == .cool)
        #expect(state.configuration.breakExperience == draft.breakExperience)
        #expect(state.configuration.routineCadence == base.routineCadence)
        withExtendedLifetime(monitor) {}
    }

    @Test("A queued independent Settings save retains the committed Cool palette")
    @MainActor
    func queuedSettingsSaveRetainsCoolPalette() async throws {
        let state = AppearanceState(
            .fresh(makeID: UUID.init)
        )
        var firstWriteStarted = false
        var firstWriteRelease: CheckedContinuation<Void, Never>?
        var persistedCandidates: [GentleLoopConfiguration] = []
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { state.configuration },
            persist: { candidate in
                persistedCandidates.append(candidate)
                if persistedCandidates.count == 1 {
                    firstWriteStarted = true
                    await withCheckedContinuation { continuation in
                        firstWriteRelease = continuation
                    }
                }
                state.configuration = candidate
            }
        )
        defer {
            firstWriteRelease?.resume()
        }

        let base = state.configuration
        var draft = GentleLoopConfigurationDraft(base)
        draft.iconPalette = .cool
        autosave.submit(draft: draft, domain: .appearance)
        autosave.flush()
        await waitUntil { firstWriteStarted }

        draft.breakExperience.soundEnabled.toggle()
        autosave.submit(draft: draft, domain: .breakExperience)
        autosave.flush()

        let release = try #require(firstWriteRelease)
        firstWriteRelease = nil
        release.resume()
        await autosave.waitUntilIdle()

        #expect(persistedCandidates.count == 2)
        #expect(persistedCandidates.first?.iconPalette == .cool)
        #expect(state.configuration.iconPalette == .cool)
        #expect(state.configuration.breakExperience == draft.breakExperience)
        #expect(autosave.status == .saved)
    }

    @Test("Ordinary app updates reach open native hosts without changing macOS preferences")
    @MainActor
    func liveApplicationInheritance() async throws {
        let application = NSApplication.shared
        let priorAppearance = application.appearance
        let priorGlobalStyle = UserDefaults.standard.persistentDomain(
            forName: UserDefaults.globalDomain
        )?["AppleInterfaceStyle"] as? String
        defer { application.appearance = priorAppearance }
        let store = try makeStore()
        let monitor = SystemAppearanceMonitor(store: store)
        let firstWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        firstWindow.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Text("Appearance inheritance"))
        firstWindow.contentView = host
        let secondWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        secondWindow.isReleasedWhenClosed = false
        defer {
            firstWindow.close()
            secondWindow.close()
        }
        let session = store.sessionState
        #expect(application.appearance == nil)
        for (preference, name) in [
            (GentleLoopAppearance.dark, NSAppearance.Name.darkAqua),
            (.light, .aqua),
        ] {
            var draft = GentleLoopConfigurationDraft(store.configuration)
            draft.appearance = preference
            try await store.updateConfiguration(draft.configuration())
            await waitUntil {
                application.appearance?.name == name
                    && firstWindow.effectiveAppearance.name == name
                    && secondWindow.effectiveAppearance.name == name
                    && host.effectiveAppearance.name == name
            }
            #expect(firstWindow.effectiveAppearance.name == name)
            #expect(secondWindow.effectiveAppearance.name == name)
            #expect(host.effectiveAppearance.name == name)
            #expect(store.sessionState == session)
        }
        var draft = GentleLoopConfigurationDraft(store.configuration)
        draft.appearance = .system
        try await store.updateConfiguration(draft.configuration())
        await waitUntil { application.appearance == nil }
        #expect(firstWindow.appearance == nil)
        #expect(secondWindow.appearance == nil)
        #expect(UserDefaults.standard.persistentDomain(
            forName: UserDefaults.globalDomain
        )?["AppleInterfaceStyle"] as? String == priorGlobalStyle)
        withExtendedLifetime(monitor) {}
    }

    @Test("Explicit Debug fixture appearance wins, including explicit System",
          .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires Debug-only appearance overrides"))
    @MainActor
    func fixturePrecedence() async {
        let state = AppearanceState(.fresh(makeID: UUID.init))
        state.configuration.appearance = .dark
        var applied: [NSAppearance.Name?] = []
        let monitor = SystemAppearanceMonitor(
            readPreference: { state.configuration.appearance },
            fixtureAppearance: .system,
            apply: { applied.append($0?.name) }
        )
        #expect(applied == [nil])
        state.configuration.appearance = .light
        await waitUntil { applied.count == 2 }
        #expect(applied == [nil, nil])
        #expect(GentleLoopAppearance.resolved(
            preference: .light, fixtureAppearance: .dark
        ) == .dark)
        #expect(GentleLoopAppearance.resolved(
            preference: .dark, fixtureAppearance: .light
        ) == .light)
        #expect(GentleLoopAppearance.resolved(
            preference: .dark, fixtureAppearance: nil
        ) == .dark)
        withExtendedLifetime(monitor) {}
    }

    @MainActor
    private func makeStore() throws -> GentleLoopAppStore {
        let now = Date(timeIntervalSince1970: 1_788_800_000)
        let timeZone = TimeZone(secondsFromGMT: 0)!
        let reading = ClockReading(
            wallTime: now,
            continuousTime: .init(scopeID: UUID(), seconds: 100)
        )
        return GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil, automation: .running,
                completedIntents: [], routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: timeZone),
            timeZone: timeZone,
            clock: { reading },
            configuration: .fresh(makeID: UUID.init),
            makeID: UUID.init
        )
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1_000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out waiting for appearance propagation")
    }
}

@MainActor
@Observable
private final class AppearanceState {
    var configuration: GentleLoopConfiguration
    init(_ configuration: GentleLoopConfiguration) {
        self.configuration = configuration
    }
}
