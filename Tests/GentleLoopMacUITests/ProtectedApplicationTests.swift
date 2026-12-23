import AppKit
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Protected application selection")
struct ProtectedApplicationTests {
    @Test("The picker starts in Applications and accepts one app package")
    @MainActor
    func pickerBoundary() {
        let panel = ProtectedApplicationPicker.policy
        #expect(panel.directoryURL.path == "/Applications")
        #expect(panel.allowedContentTypes.map(\.identifier) == ["com.apple.application-bundle"])
        #expect(panel.canChooseFiles)
        #expect(!panel.canChooseDirectories)
        #expect(!panel.allowsMultipleSelection)
        #expect(!panel.treatsFilePackagesAsDirectories)
        #expect(!panel.canCreateDirectories)
    }

    @Test("Explicit selection reads identity and name without launching an app")
    func identityRead() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let url = try fixture.app("Ordinary", identifier: "test.ordinary")
        let selection = try ProtectedApplicationIdentityReader.read(at: url)
        #expect(selection.bundleIdentifier == "test.ordinary")
        #expect(selection.displayName == "Ordinary")
        #expect(selection.iconReference == selection.bundleIdentifier)
    }

    @Test("Missing or blank display names fall back to the selected app name")
    func missingName() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let url = try fixture.app("Fallback", identifier: "test.fallback", displayName: "  ")
        #expect(try ProtectedApplicationIdentityReader.read(at: url).displayName == "Fallback")
    }

    @Test("Non-apps, missing identities and missing executables are rejected")
    func invalidApplications() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let noIdentity = try fixture.app("No Identity", identifier: "")
        let noExecutable = try fixture.app("No Executable", identifier: "test.noexec")
        try FileManager.default.removeItem(at: noExecutable.appendingPathComponent("Contents/MacOS/fixture"))
        let nonApp = fixture.root.appendingPathComponent("Document.txt")
        try Data("not an app".utf8).write(to: nonApp)
        for url in [nonApp, noIdentity, noExecutable, fixture.root] {
            #expect(throws: ProtectedApplicationSelectionError.invalidApplication) {
                try ProtectedApplicationIdentityReader.read(at: url)
            }
        }
    }

    @Test("Gentle Loop cannot be selected after renaming or changing ID capitalization",
          arguments: ["com.gentleloop.mac", "COM.GENTLELOOP.MAC", "Com.GentleLoop.Mac"])
    func rejectsSelf(identifier: String) throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let url = try fixture.app("Renamed Copy", identifier: identifier)
        #expect(throws: ProtectedApplicationSelectionError.gentleLoop) {
            try ProtectedApplicationIdentityReader.read(at: url)
        }
        #expect(throws: ProtectedApplicationSelectionError.gentleLoop) {
            try ProtectedApplicationSelectionEditor.adding(
                .init(bundleIdentifier: identifier, displayName: "Renamed"), to: []
            )
        }
    }

    @Test("Same-bundle copies share one entry while beta identities stay distinct")
    func duplicateIdentity() throws {
        let original = selection("test.editor", name: "Editor")
        let copy = selection("test.editor", name: "Renamed Editor")
        let beta = selection("test.editor.beta", name: "Editor")
        let list = try ProtectedApplicationSelectionEditor.adding(original, to: [])
        #expect(throws: ProtectedApplicationSelectionError.duplicate) {
            try ProtectedApplicationSelectionEditor.adding(copy, to: list)
        }
        #expect(try ProtectedApplicationSelectionEditor.adding(beta, to: list) == [original, beta])
    }

    @Test("Case variants share one selection, icon reference and removal identity")
    func caseInsensitiveSelectionIdentity() throws {
        let original = selection("Test.Editor", name: "Editor")
        let copy = selection("TEST.EDITOR", name: "Another Copy")
        let beta = selection("test.editor.beta", name: "Beta")
        #expect(original.bundleIdentifier == "Test.Editor")
        #expect(original.id == "test.editor")
        #expect(copy.id == original.id)
        #expect(copy.iconReference == original.iconReference)
        let list = try ProtectedApplicationSelectionEditor.adding(original, to: [])
        #expect(throws: ProtectedApplicationSelectionError.duplicate) {
            try ProtectedApplicationSelectionEditor.adding(copy, to: list)
        }
        let withBeta = try ProtectedApplicationSelectionEditor.adding(beta, to: list)
        #expect(ProtectedApplicationSelectionEditor.removing(
            bundleIdentifier: "TEST.EDITOR", from: withBeta
        ) == [beta])
    }

    @Test("Capitalization-only reinstall keeps availability and queries the canonical identity")
    @MainActor
    func capitalizationOnlyReinstall() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let url = try fixture.app("Editor", identifier: "Test.Editor")
        let selected = try ProtectedApplicationIdentityReader.read(at: url)
        var queriedIdentities: [String] = []
        var iconReads = 0
        let catalog = ProtectedApplicationCatalog(
            applicationURL: { queriedIdentities.append($0); return url },
            readIcon: { _ in iconReads += 1; return nil }
        )
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == true)
        try FileManager.default.removeItem(at: url)
        _ = try fixture.app("Editor", identifier: "TEST.EDITOR")
        let reinstalled = try #require(catalog.presentations(for: [selected]).first)
        #expect(reinstalled.isAvailable)
        #expect(reinstalled.selection == selected)
        #expect(queriedIdentities == ["test.editor", "test.editor"])
        #expect(iconReads == 2)
    }

    @Test("Decoded selection metadata retains spelling while validation uses canonical identity")
    func decodedCanonicalIdentity() throws {
        var configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        configuration.protectedApplications = [selection("Test.Editor")]
        let decoded = try FileGentleLoopConfigurationStore.decodeConfiguration(
            from: JSONEncoder().encode(configuration)
        )
        #expect(decoded.protectedApplications.first?.bundleIdentifier == "Test.Editor")
        #expect(decoded.protectedApplications.first?.id == "test.editor")
        #expect(throws: ProtectedApplicationSelectionError.duplicate) {
            try ProtectedApplicationSelectionEditor.adding(
                selection("TEST.EDITOR"), to: decoded.protectedApplications
            )
        }
        for invalid in [
            [selection("Test.Editor"), selection("TEST.EDITOR")],
            [selection("COM.GENTLELOOP.MAC")],
        ] {
            configuration.protectedApplications = invalid
            #expect(throws: GentleLoopConfigurationStoreError.invalidConfiguration) {
                try FileGentleLoopConfigurationStore.decodeConfiguration(
                    from: JSONEncoder().encode(configuration)
                )
            }
        }
    }

    @Test("Move, copy and reinstall resolve by identity rather than saved path")
    @MainActor
    func movementAndRecovery() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let firstURL = try fixture.app("Editor", identifier: "test.editor")
        let selected = try ProtectedApplicationIdentityReader.read(at: firstURL)
        var resolvedURL: URL? = firstURL
        var iconReads: [URL] = []
        let catalog = ProtectedApplicationCatalog(
            applicationURL: { _ in resolvedURL },
            readIcon: { iconReads.append($0); return nil }
        )
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == true)
        let movedURL = fixture.root.appendingPathComponent("Moved Editor.app")
        try FileManager.default.moveItem(at: firstURL, to: movedURL)
        // A stale Launch Services result must never imply availability.
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == false)
        resolvedURL = movedURL
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == true)
        let copyURL = fixture.root.appendingPathComponent("Second Copy.app")
        try FileManager.default.copyItem(at: movedURL, to: copyURL)
        resolvedURL = copyURL
        #expect(catalog.presentations(for: [selected]).first?.selection == selected)
        try FileManager.default.removeItem(at: copyURL)
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == false)
        resolvedURL = try fixture.app("Reinstalled", identifier: "test.editor")
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == true)
        #expect(iconReads == [firstURL, movedURL, copyURL, resolvedURL!])
    }

    @Test("Unavailable external selections are retained and recovery queries only chosen identities")
    @MainActor
    func unavailableAndPrivacy() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let selected = selection("test.external", name: "External Editor")
        var queries: [String] = []
        var resolvedURL: URL?
        var iconReads = 0
        let catalog = ProtectedApplicationCatalog(
            applicationURL: { queries.append($0); return resolvedURL },
            readIcon: { _ in iconReads += 1; return nil }
        )
        #expect(catalog.presentations(for: []).isEmpty)
        #expect(queries.isEmpty)
        let unavailable = try #require(catalog.presentations(for: [selected]).first)
        #expect(unavailable.selection == selected)
        #expect(!unavailable.isAvailable)
        #expect(iconReads == 0)
        resolvedURL = try fixture.app("External", identifier: "test.external")
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == true)
        #expect(queries == ["test.external", "test.external"])
        #expect(iconReads == 1)
        // A different application at a stale registered path is not this app.
        resolvedURL = try fixture.app("Replacement", identifier: "test.different")
        #expect(catalog.presentations(for: [selected]).first?.isAvailable == false)
        #expect(iconReads == 1)
    }

    @Test("Configuration stores only identity and display name, never locations or access grants")
    func storedPrivacyFields() throws {
        var configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        configuration.protectedApplications = [selection("test.browser", name: "Browser")]
        let json = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(configuration)
        ) as? [String: Any])
        let list = try #require(json["protectedApplications"] as? [[String: Any]])
        #expect(Set(list[0].keys) == ["bundleIdentifier", "displayName"])
        #expect(list[0]["bundleIdentifier"] as? String == "test.browser")
        #expect(configuration.interruptionProtection == .recommended)
    }

    @Test("Old configuration decodes with an empty selection and unchanged runtime exclusions")
    func oldConfigurationCompatibility() throws {
        var old = GentleLoopConfiguration.fresh(makeID: UUID.init)
        old.interruptionProtection = InterruptionProtectionConfiguration(
            idleThreshold: 7 * 60, excludedBundleIdentifiers: ["test.legacy"]
        )
        var json = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(old)
        ) as? [String: Any])
        json.removeValue(forKey: "protectedApplications")
        let decoded = try JSONDecoder().decode(
            GentleLoopConfiguration.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.protectedApplications.isEmpty)
        #expect(decoded.interruptionProtection == old.interruptionProtection)
        #expect(decoded.schemaVersion == 3)
    }

    @Test("Configuration rejects duplicate identities and Gentle Loop in persisted selections")
    func rejectsInvalidConfiguration() throws {
        for list in [
            [selection("test.editor"), selection("test.editor")],
            [selection("com.gentleloop.mac")],
            [selection("test.invalid id")],
        ] {
            var configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
            configuration.protectedApplications = list
            #expect(throws: GentleLoopConfigurationValidationError.invalidProtectionConfiguration) {
                try configuration.validate()
            }
        }
    }

    @Test("Add, close repository, reopen, remove and reopen use the existing M3 store")
    func repositoryRelaunchFlow() throws {
        let fixture = try ApplicationFixture()
        defer { fixture.remove() }
        let storeURL = fixture.root.appendingPathComponent("data.sqlite")
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [],
            runtime: M3RuntimeState(deviceID: UUID(), configuration: try JSONEncoder().encode(initial), session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: []
        ))
        var draft = GentleLoopConfigurationDraft(initial)
        draft.protectedApplications = [selection("Test.Editor", name: "Saved Name")]
        try M3GentleLoopConfigurationStore(repository: repository).save(draft.configuration())
        try repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: storeURL)
        let stored = try #require(try M3GentleLoopConfigurationStore(repository: reopened).load())
        #expect(stored.protectedApplications == draft.protectedApplications)
        #expect(stored.protectedApplications.first?.id == "test.editor")
        #expect(stored.interruptionProtection == initial.interruptionProtection)
        var removal = GentleLoopConfigurationDraft(stored)
        removal.protectedApplications = ProtectedApplicationSelectionEditor.removing(
            bundleIdentifier: "TEST.EDITOR", from: stored.protectedApplications
        )
        try M3GentleLoopConfigurationStore(repository: reopened).save(removal.configuration())
        try reopened.shutdown()
        let final = try CoreDataM3DataRepository.open(storeURL: storeURL)
        #expect(try M3GentleLoopConfigurationStore(repository: final).load()?.protectedApplications.isEmpty == true)
        #expect(CoreDataM3DataRepository.schemaVersion == 2)
        try final.shutdown()
    }

    @Test("Selection edits rebase without overwriting independently changed runtime settings")
    func draftRebase() throws {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var selected = GentleLoopConfigurationDraft(initial)
        selected.protectedApplications = [selection("test.editor")]
        var concurrent = GentleLoopConfigurationDraft(initial)
        concurrent.cadence.focusMinutes = 45
        let updated = try concurrent.configuration()
        let rebased = try selected.rebasingCadenceEdits(from: initial, onto: updated).configuration()
        #expect(rebased.protectedApplications == selected.protectedApplications)
        #expect(rebased.routineCadence == updated.routineCadence)
        #expect(rebased.interruptionProtection == initial.interruptionProtection)
    }

    @Test("Settings has no running-app list, activity controls or enforcement toggle")
    func settingsPrivacyBoundary() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent(
            "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/GentleLoopSettingsView.swift"
        ), encoding: .utf8)
        #expect(!view.contains("availableProtectionApplications"))
        #expect(!view.contains("refreshProtectionApplications"))
        #expect(!view.contains("settings.protection.idle"))
        #expect(!view.contains("settings.protection.conditional"))
        let content = try String(contentsOf: root.appendingPathComponent(
            "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/ProtectedApplicationsSection.swift"
        ), encoding: .utf8)
        #expect(content.contains("settings.protected_apps.not_active"))
        #expect(content.contains("settings.protected_apps.browser"))
        #expect(!content.contains("Toggle("))
    }

    private func selection(_ id: String, name: String = "Editor") -> ProtectedApplicationSelection {
        ProtectedApplicationSelection(bundleIdentifier: id, displayName: name)
    }
}

private struct ApplicationFixture {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gentle-loop-protected-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func app(_ name: String, identifier: String, displayName: String? = nil) throws -> URL {
        let url = root.appendingPathComponent(name + ".app", isDirectory: true)
        let executable = url.appendingPathComponent("Contents/MacOS/fixture")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        // This inert text is never launched. The reader checks executable metadata.
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let plist = [
            "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": "fixture",
            "CFBundleDisplayName": displayName ?? name,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
