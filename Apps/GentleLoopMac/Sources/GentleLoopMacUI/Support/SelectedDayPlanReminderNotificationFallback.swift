import Foundation
import UserNotifications

import GentleLoopCore

protocol SelectedDayPlanReminderNotificationDelivering: AnyObject {
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func add(
        _ request: UNNotificationRequest,
        completionHandler: @escaping @Sendable (Error?) -> Void
    )
}

final class SystemSelectedDayPlanReminderNotificationDelivery:
    SelectedDayPlanReminderNotificationDelivering
{
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func add(
        _ request: UNNotificationRequest,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        center.add(request, withCompletionHandler: completionHandler)
    }
}

/// The system-notification escape hatch for the rare case where neither
/// foreground reminder surface has a usable display. It is never the normal
/// background route: the non-activating companion remains primary whenever a
/// display is available.
@MainActor
final class SelectedDayPlanReminderNotificationFallback {
    static let categoryIdentifier = "gentle-loop.selected-day-transition"
    static let startActionIdentifier = "gentle-loop.selected-day-transition.start"
    static let skipActionIdentifier = "gentle-loop.selected-day-transition.skip"
    static let continueActionIdentifier = "gentle-loop.selected-day-transition.continue"
    private static let requestIdentifierPrefix = "gentle-loop.selected-day-transition.fallback:"

    private let delivery: any SelectedDayPlanReminderNotificationDelivering
    private var requestedStage: DeliveryStage?
    private var requestedRequestIdentifier: String?
    private var requestedPresentation: SelectedDayPlanReminderPresentation?
    private var requestedTransitionIdentifier: String?
    private var requestedGeneration = 0

    private enum DeliveryStage: Equatable {
        case first
        case final
    }

    init(
        delivery: any SelectedDayPlanReminderNotificationDelivering =
            SystemSelectedDayPlanReminderNotificationDelivery()
    ) {
        self.delivery = delivery
    }

    func deliverIfNeeded(
        _ presentation: SelectedDayPlanReminderPresentation,
        transitionIdentifier: String
    ) {
        // System notifications cannot transform a delivered heads-up in place.
        // Under the approved fallback-A contract, they therefore deliver only
        // T−5 and the unanswered final—never an actual-transition third item.
        guard presentation == .headsUp || presentation == .finalActionPrompt else {
            return
        }
        let stage: DeliveryStage = presentation == .finalActionPrompt
            ? .final
            : .first
        if requestedTransitionIdentifier != nil,
           requestedTransitionIdentifier != transitionIdentifier
        {
            clear()
        }
        guard presentation != .none,
              requestedStage != stage || requestedPresentation != presentation
        else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = switch presentation {
        case .headsUp:
            "Transition in five minutes"
        case .actionPrompt:
            "Scheduled transition"
        case .finalActionPrompt:
            "Transition still pending"
        case .none:
            ""
        }
        content.body = presentation == .headsUp
            ? "Your next Focus or Rest block is coming up."
            : "Choose Start next, Skip next, or Continue current. Gentle Loop will not choose for you."
        // A T−5 heads-up is deliberately non-actionable. In fallback A only a
        // final reminder carries actions; a recovered foreground companion may
        // still offer the normal prompt at the planned transition.
        content.categoryIdentifier = presentation == .headsUp
            ? ""
            : Self.categoryIdentifier
        content.sound = .default
        let requestIdentifier = requestIdentifier(for: transitionIdentifier)
        delivery.removePendingNotificationRequests(withIdentifiers: [requestIdentifier])
        delivery.removeDeliveredNotifications(withIdentifiers: [requestIdentifier])
        // Record the in-flight request synchronously. A later completion for
        // a replaced transition must not reclaim ownership of the fallback.
        requestedStage = stage
        requestedPresentation = presentation
        requestedRequestIdentifier = requestIdentifier
        requestedTransitionIdentifier = transitionIdentifier
        requestedGeneration += 1
        let generation = requestedGeneration
        delivery.add(UNNotificationRequest(
            identifier: requestIdentifier,
            content: content,
            trigger: nil
        )) { [weak self] error in
            Task { @MainActor in
                guard self?.requestedRequestIdentifier == requestIdentifier,
                      self?.requestedGeneration == generation
                else {
                    return
                }
                guard error == nil else {
                    self?.clearRequestedOwnership()
                    return
                }
            }
        }
    }

    func clear() {
        delivery.removePendingNotificationRequests(
            withIdentifiers: requestedRequestIdentifier.map { [$0] } ?? []
        )
        if let requestedRequestIdentifier {
            delivery.removeDeliveredNotifications(withIdentifiers: [requestedRequestIdentifier])
        }
        requestedStage = nil
        requestedPresentation = nil
        requestedRequestIdentifier = nil
        requestedTransitionIdentifier = nil
        requestedGeneration += 1
    }

    private func clearRequestedOwnership() {
        requestedStage = nil
        requestedPresentation = nil
        requestedRequestIdentifier = nil
        requestedTransitionIdentifier = nil
    }

    static func registerCategory(
        with center: UNUserNotificationCenter = .current()
    ) {
        let start = UNNotificationAction(
            identifier: startActionIdentifier,
            title: "Start next",
            options: [.foreground]
        )
        let skip = UNNotificationAction(
            identifier: skipActionIdentifier,
            title: "Skip next",
            options: [.foreground]
        )
        let continueCurrent = UNNotificationAction(
            identifier: continueActionIdentifier,
            title: "Continue current",
            options: []
        )
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: categoryIdentifier,
                actions: [start, skip, continueCurrent],
                intentIdentifiers: []
            ),
            // Setting categories replaces them all, so both are set here.
            ScheduledPromptNotifications.category(),
        ])
    }

    static func action(
        for identifier: String
    ) -> SelectedDayPlanTransitionAction? {
        switch identifier {
        case startActionIdentifier: .startNext
        case skipActionIdentifier: .skipNext
        case continueActionIdentifier: .continueCurrent
        default: nil
        }
    }

    static func transitionIdentifier(for requestIdentifier: String) -> String? {
        guard requestIdentifier.hasPrefix(requestIdentifierPrefix) else {
            return nil
        }
        return String(requestIdentifier.dropFirst(requestIdentifierPrefix.count))
    }

    private func requestIdentifier(for transitionIdentifier: String) -> String {
        Self.requestIdentifierPrefix + transitionIdentifier
    }
}
