import AppKit
import OSLog
import UserNotifications

import GentleLoopCore

enum ApplicationTerminationMode: Hashable, Sendable {
    case cancelAndRetry
    case deferAndReply

    var initialReply: NSApplication.TerminateReply {
        switch self {
        case .cancelAndRetry:
            .terminateCancel
        case .deferAndReply:
            .terminateLater
        }
    }
}

@MainActor
public final class SystemAppLifecycleMonitor:
    NSObject,
    NSApplicationDelegate
{
    public static let launchActivationPolicy: NSApplication.ActivationPolicy =
        .regular

    public var onTerminationRequested: (() -> Void)?
    public var onOrderlyShutdown: (() async -> Void)?
    public var onDidFinishLaunching: (() -> Void)?
    public var onSelectedDayReminderAction:
        ((SelectedDayPlanTransitionAction, String?) -> Void)?
    /// A click on a scheduled prompt's notification: request, then action.
    public var onScheduledPromptResponse: ((String, String) -> Void)?

    private static let logger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "lifecycle"
    )

    private let shutdownGracePeriod: Duration
    private var terminationTask: Task<Void, Never>?
    private var shutdownWatchdogTask: Task<Void, Never>?
    private var completionByMode:
        [ApplicationTerminationMode: @MainActor () -> Void] = [:]
    private var terminationApproved = false

    public override init() {
        shutdownGracePeriod = .seconds(5)
        super.init()
    }

    init(shutdownGracePeriod: Duration) {
        self.shutdownGracePeriod = shutdownGracePeriod
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(Self.launchActivationPolicy)
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        SelectedDayPlanReminderNotificationFallback.registerCategory(
            with: center
        )
        onDidFinishLaunching?()
    }

    public func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        let currentEvent = NSAppleEventManager.shared().currentAppleEvent
        let mode = Self.terminationMode(
            eventClass: currentEvent?.eventClass,
            eventID: currentEvent?.eventID
        )
        switch mode {
        case .cancelAndRetry:
            return beginTermination(mode: mode) {
                sender.terminate(nil)
            }
        case .deferAndReply:
            return beginTermination(mode: mode) {
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
    }

    static func terminationMode(
        eventClass: AEEventClass?,
        eventID: AEEventID?
    ) -> ApplicationTerminationMode {
        if eventClass == kCoreEventClass,
           eventID == kAEQuitApplication
        {
            return .deferAndReply
        }
        return .cancelAndRetry
    }

    func beginTermination(
        mode: ApplicationTerminationMode,
        completion: @escaping @MainActor () -> Void
    ) -> NSApplication.TerminateReply {
        if terminationApproved {
            return .terminateNow
        }
        guard let onOrderlyShutdown else {
            return .terminateNow
        }

        if completionByMode[mode] == nil {
            completionByMode[mode] = completion
        }
        guard terminationTask == nil else {
            return mode.initialReply
        }

        onTerminationRequested?()
        terminationTask = Task { @MainActor [self] in
            await onOrderlyShutdown()
            guard !Task.isCancelled else {
                return
            }
            finishTerminationPreparation()
        }
        shutdownWatchdogTask = Task { @MainActor [self] in
            try? await Task.sleep(for: shutdownGracePeriod)
            guard !Task.isCancelled else {
                return
            }
            Self.logger.error(
                "Orderly shutdown exceeded the termination grace period"
            )
            finishTerminationPreparation()
        }
        return mode.initialReply
    }

    private func finishTerminationPreparation() {
        guard !terminationApproved else {
            return
        }
        terminationApproved = true
        let completions = completionByMode
        completionByMode.removeAll()
        terminationTask?.cancel()
        shutdownWatchdogTask?.cancel()
        terminationTask = nil
        shutdownWatchdogTask = nil

        completions[.deferAndReply]?()
        completions[.cancelAndRetry]?()
    }
}

extension SystemAppLifecycleMonitor: @preconcurrency UNUserNotificationCenterDelegate {
    /// macOS hides a notification while its app is active. A scheduled
    /// prompt's stands in for a card that could not be shown, so it stays.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let isPrompt = notification.request.identifier
            .hasPrefix(ScheduledPromptNotifications.identifierPrefix)
        completionHandler(isPrompt ? [.banner, .list, .sound] : [])
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        let requestIdentifier = response.notification.request.identifier
        if requestIdentifier.hasPrefix(ScheduledPromptNotifications.identifierPrefix) {
            onScheduledPromptResponse?(requestIdentifier, response.actionIdentifier)
            return
        }
        guard let action = SelectedDayPlanReminderNotificationFallback.action(
            for: response.actionIdentifier
        ) else {
            return
        }
        guard let transitionIdentifier =
            SelectedDayPlanReminderNotificationFallback.transitionIdentifier(
                for: response.notification.request.identifier
            )
        else {
            return
        }
        onSelectedDayReminderAction?(action, transitionIdentifier)
    }
}
