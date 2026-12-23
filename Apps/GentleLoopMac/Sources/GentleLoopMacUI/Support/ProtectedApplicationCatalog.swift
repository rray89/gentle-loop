import AppKit
import UniformTypeIdentifiers

/// Reads application identity metadata only, immediately after an explicit pick
/// or when validating a Launch Services result for an already selected identity.
enum ProtectedApplicationIdentityReader {
    static func read(at url: URL) throws -> ProtectedApplicationSelection {
        guard url.isFileURL, url.pathExtension.lowercased() == "app" else {
            throw ProtectedApplicationSelectionError.invalidApplication
        }
        let infoURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let info = try? PropertyListSerialization.propertyList(
                from: data, format: nil
              ) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL",
              let identifier = info["CFBundleIdentifier"] as? String,
              ProtectedApplicationSelection.isValidBundleIdentifier(identifier),
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, executable != ".", executable != "..",
              !executable.contains("/"), !executable.contains("\\"),
              FileManager.default.isExecutableFile(atPath:
                url.appendingPathComponent("Contents/MacOS")
                    .appendingPathComponent(executable).path
              )
        else {
            throw ProtectedApplicationSelectionError.invalidApplication
        }
        let identity = ProtectedApplicationSelection.canonicalIdentity(identifier)
        let currentAppIdentity = Bundle.main.bundleIdentifier.map(
            ProtectedApplicationSelection.canonicalIdentity
        )
        guard !ProtectedApplicationSelection.isGentleLoop(identity),
              identity != currentAppIdentity
        else {
            throw ProtectedApplicationSelectionError.gentleLoop
        }
        let names = [
            info["CFBundleDisplayName"] as? String,
            info["CFBundleName"] as? String,
            url.deletingPathExtension().lastPathComponent,
            identifier,
        ]
        let name = names.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first {
                !$0.isEmpty && !$0.unicodeScalars.contains(
                    where: CharacterSet.controlCharacters.contains
                )
            } ?? identifier
        return ProtectedApplicationSelection(
            bundleIdentifier: identifier, displayName: name
        )
    }
}

struct ProtectedApplicationPresentation: Identifiable {
    let selection: ProtectedApplicationSelection
    let isAvailable: Bool
    let icon: NSImage?

    var id: String { selection.id }
}

@MainActor
struct ProtectedApplicationCatalog {
    var applicationURL: (String) -> URL? = {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
    }
    var readIdentity: (URL) throws -> ProtectedApplicationSelection = {
        try ProtectedApplicationIdentityReader.read(at: $0)
    }
    var readIcon: (URL) -> NSImage? = {
        NSWorkspace.shared.icon(forFile: $0.path)
    }

    /// Only the explicitly selected bundle identifiers are queried. A stale
    /// Launch Services path or an unmounted drive is Unavailable, not uninstalled.
    func presentations(
        for selections: [ProtectedApplicationSelection]
    ) -> [ProtectedApplicationPresentation] {
        selections.map { selection in
            guard let url = applicationURL(selection.id),
                  let current = try? readIdentity(url),
                  current.id == selection.id
            else {
                return ProtectedApplicationPresentation(
                    selection: selection, isAvailable: false, icon: nil
                )
            }
            return ProtectedApplicationPresentation(
                selection: selection, isAvailable: true, icon: readIcon(url)
            )
        }
    }
}

/// SwiftUI owns selections; AppKit provides the standard application picker.
@MainActor
enum ProtectedApplicationPicker {
    struct Policy {
        let directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let allowedContentTypes: [UTType] = [.applicationBundle]
        let allowsMultipleSelection = false
        let canChooseFiles = true
        let canChooseDirectories = false
        let treatsFilePackagesAsDirectories = false
        let canCreateDirectories = false
    }

    static let policy = Policy()

    static func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = L10n.string("settings.protected_apps.add")
        panel.prompt = L10n.string("settings.protected_apps.picker_add")
        panel.directoryURL = policy.directoryURL
        panel.allowedContentTypes = policy.allowedContentTypes
        panel.allowsMultipleSelection = policy.allowsMultipleSelection
        panel.canChooseFiles = policy.canChooseFiles
        panel.canChooseDirectories = policy.canChooseDirectories
        panel.treatsFilePackagesAsDirectories = policy.treatsFilePackagesAsDirectories
        panel.canCreateDirectories = policy.canCreateDirectories
        return panel
    }

    static func choose(
        completion: @escaping @MainActor (Result<ProtectedApplicationSelection, any Error>?) -> Void
    ) {
        let panel = makePanel()
        let finished: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else {
                completion(nil)
                return
            }
            // No bookmark or long-lived access is retained after metadata read.
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
            }
            completion(Result { try ProtectedApplicationIdentityReader.read(at: url) })
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finished)
        } else {
            panel.begin(completionHandler: finished)
        }
    }
}
