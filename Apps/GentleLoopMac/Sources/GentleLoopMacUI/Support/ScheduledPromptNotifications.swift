import Foundation
import Observation
import UserNotifications

/// The macOS notification calls the fallback needs. Tests inject a double:
/// the system center does not exist outside an app bundle.
@MainActor
protocol ScheduledPromptNotificationServing: AnyObject {
    func permission() async -> ScheduledPromptNotifications.Permission
    func requestPermission() async
    func add(id: String, title: String, body: String, hasActions: Bool) async throws
    func remove(id: String)
}

/// System notifications for a scheduled prompt whose card could not be shown,
/// for example with no usable display. The card is the normal route and needs
/// no permission; this one works only once the person allows it in Settings.
@MainActor
@Observable
public final class ScheduledPromptNotifications {
    enum Permission: Equatable, Sendable { case unknown, notRequested, denied, allowed }

    static let categoryIdentifier = "gentle-loop.scheduled-prompt"
    static let startActionIdentifier = "gentle-loop.scheduled-prompt.start"
    static let skipActionIdentifier = "gentle-loop.scheduled-prompt.skip"
    static let identifierPrefix = "gentle-loop.scheduled-prompt:"

    /// As macOS last reported it; `refresh` reads it again.
    private(set) var permission = Permission.unknown
    @ObservationIgnored private let center: any ScheduledPromptNotificationServing
    /// The prompt whose notification is out, for its Start and Skip.
    @ObservationIgnored private var current: ScheduledPromptContent?

    public convenience init(center: UNUserNotificationCenter = .current()) {
        self.init(center: SystemScheduledPromptNotificationCenter(center: center))
    }

    init(center: any ScheduledPromptNotificationServing) {
        self.center = center
    }

    public func refresh() async {
        permission = await center.permission()
    }

    /// Asks macOS once; only the person's click in Settings calls this.
    func requestPermission() async {
        await center.requestPermission()
        await refresh()
    }

    /// `.accepted` means the request was handed to macOS, which may still
    /// hold it back (Focus Mode, for example). The delivery is recorded at
    /// once, so a request macOS refuses a moment later stays `.accepted`.
    func deliver(_ content: ScheduledPromptContent) -> M3NativeDeliveryResult.Notification {
        switch permission {
        case .unknown:
            Task { await refresh() }
            return .failed
        case .notRequested: return .permissionNotRequested
        case .denied: return .denied
        case .allowed: break
        }
        current = content
        Task {
            do {
                try await center.add(
                    id: Self.identifierPrefix + content.id, title: content.title,
                    body: content.subtitle, hasActions: content.hasActions
                )
            } catch {
                // Most likely turned off since it was last read: the next
                // delivery then records the real answer.
                if current?.id == content.id { current = nil }
                await refresh()
                return
            }
            // Withdrawn or replaced while macOS was taking the request.
            if current?.id != content.id { center.remove(id: Self.identifierPrefix + content.id) }
        }
        return .accepted
    }

    func remove(id: String) {
        guard current?.id == id else { return }
        current = nil
        center.remove(id: Self.identifierPrefix + id)
    }

    /// A click on the notification. Start and Skip act only while the prompt
    /// they belong to is still the current one; anything else does nothing.
    public func respond(requestIdentifier: String, actionIdentifier: String) {
        guard let content = current, content.hasActions,
              requestIdentifier == Self.identifierPrefix + content.id
        else { return }
        switch actionIdentifier {
        case Self.startActionIdentifier:
            remove(id: content.id)
            content.onStart()
        case Self.skipActionIdentifier:
            remove(id: content.id)
            content.onSkip()
        default:
            break
        }
    }

    static func category() -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [
                UNNotificationAction(identifier: startActionIdentifier, title: "Start", options: []),
                UNNotificationAction(identifier: skipActionIdentifier, title: "Skip", options: []),
            ],
            intentIdentifiers: []
        )
    }
}

@MainActor
private final class SystemScheduledPromptNotificationCenter: ScheduledPromptNotificationServing {
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter) {
        self.center = center
    }

    func permission() async -> ScheduledPromptNotifications.Permission {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: .allowed
        case .denied: .denied
        case .notDetermined: .notRequested
        @unknown default: .unknown
        }
    }

    func requestPermission() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func add(id: String, title: String, body: String, hasActions: Bool) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if hasActions {
            content.categoryIdentifier = ScheduledPromptNotifications.categoryIdentifier
            content.sound = .default
        }
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    func remove(id: String) {
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
}
