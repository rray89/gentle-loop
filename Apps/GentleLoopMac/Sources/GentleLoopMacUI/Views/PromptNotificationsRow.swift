import AppKit
import SwiftUI

/// Settings, Schedule, Reminders: the permission for the notification that
/// replaces a prompt card which cannot be shown. A hint, never a requirement.
struct PromptNotificationsRow: View {
    let notifications: ScheduledPromptNotifications
    @Environment(\.openURL) private var openURL

    private static let systemSettings = URL(
        string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
    )!

    var body: some View {
        LabeledContent("Backup notifications") {
            switch notifications.permission {
            case .unknown:
                EmptyView()
            case .allowed:
                Text("Allowed")
            case .notRequested:
                Button("Allow…") {
                    Task { await notifications.requestPermission() }
                }
            case .denied:
                Button("Open Notification Settings…") { openURL(Self.systemSettings) }
            }
        }
        .accessibilityIdentifier("settings.schedule.prompt-notifications")
        .task { await notifications.refresh() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification
        )) { _ in
            Task { await notifications.refresh() }
        }
        Text("Sent only when a prompt cannot be shown on screen. Prompts themselves need no permission.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
