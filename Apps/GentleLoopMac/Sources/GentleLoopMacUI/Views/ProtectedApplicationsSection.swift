import SwiftUI

/// The real Settings content accepts explicit values, so tests never need the
/// user's store or a separate imitation of the selection interface.
struct ProtectedApplicationsSection: View {
    @Binding var selections: [ProtectedApplicationSelection]
    var catalog = ProtectedApplicationCatalog()

    @State private var presentations: [ProtectedApplicationPresentation] = []
    @State private var selectionFeedbackKey: String?
    @State private var isChoosing = false
    @Environment(\.scenePhase) private var scenePhase

    private struct RefreshKey: Equatable {
        let selections: [ProtectedApplicationSelection]
        let isActive: Bool
    }

    var body: some View {
        Section {
            Label(L10n.string("settings.protected_apps.selection_only"), systemImage: "info.circle")
                .font(.headline)
            Text(L10n.string("settings.protected_apps.not_active"))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("gl.settings.protected-apps.selection-only")
        }

        Section {
            if selections.isEmpty {
                Text(L10n.string("settings.protected_apps.empty"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(selections) { selection in
                    applicationRow(selection)
                }
            }
            Button(L10n.string("settings.protected_apps.add")) {
                isChoosing = true
                selectionFeedbackKey = nil
                ProtectedApplicationPicker.choose { result in
                    isChoosing = false
                    guard let result else { return }
                    do {
                        selections = try ProtectedApplicationSelectionEditor.adding(
                            result.get(), to: selections
                        )
                    } catch {
                        selectionFeedbackKey =
                            (error as? ProtectedApplicationSelectionError)?.messageKey
                                ?? "settings.protected_apps.invalid"
                    }
                }
            }
            .disabled(isChoosing)
            .accessibilityIdentifier("gl.settings.protected-apps.add")
            if let selectionFeedbackKey {
                Label(L10n.string(selectionFeedbackKey), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("gl.settings.protected-apps.feedback")
            }
        } header: {
            Text(L10n.string("settings.protected_apps.title"))
        } footer: {
            Text(L10n.string("settings.protected_apps.identity"))
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: RefreshKey(selections: selections, isActive: scenePhase == .active)) {
            refreshAvailability()
            guard scenePhase == .active else { return }
            // The visible page checks only selected identities. This also
            // notices a moved/reinstalled app or a returning external volume.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                refreshAvailability()
            }
        }

        Section(L10n.string("settings.protected_apps.browser_title")) {
            Text(L10n.string("settings.protected_apps.browser"))
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.string("settings.protected_apps.privacy"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func applicationRow(_ selection: ProtectedApplicationSelection) -> some View {
        let presentation = presentations.first { $0.id == selection.id }
        return HStack(alignment: .top, spacing: 12) {
            Group {
                if let icon = presentation?.icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "app.dashed")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(selection.displayName)
                    .fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                Text(selection.bundleIdentifier)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text(L10n.string(presentation?.isAvailable == true
                    ? "settings.protected_apps.available"
                    : "settings.protected_apps.unavailable"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if presentation?.isAvailable != true {
                    Text(L10n.string("settings.protected_apps.unavailable_detail"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button(L10n.string("settings.protection.remove")) {
                selections = ProtectedApplicationSelectionEditor.removing(
                    bundleIdentifier: selection.bundleIdentifier,
                    from: selections
                )
                selectionFeedbackKey = nil
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.string("settings.protection.remove") + " " + selection.displayName)
            .accessibilityIdentifier("gl.settings.protected-apps.remove." + selection.id)
        }
        .padding(.vertical, 4)
    }

    private func refreshAvailability() {
        presentations = catalog.presentations(for: selections)
    }
}
