import Foundation
import UserNotifications

import GentleLoopCore

public struct ScheduleNotificationRequest:
    Equatable,
    Sendable
{
    public let identifier: String
    public let kind: ScheduleKind
    public let deliveryDate: Date

    public init(
        identifier: String,
        kind: ScheduleKind,
        deliveryDate: Date
    ) {
        self.identifier = identifier
        self.kind = kind
        self.deliveryDate = deliveryDate
    }
}

public enum ScheduleNotificationPlanner {
    public static func requests(
        after date: Date,
        through end: Date,
        rules: [ScheduleRule],
        timeZone: TimeZone,
        excludingLogicalSlots:
            Set<ScheduleLogicalSlotID> = []
    ) -> [ScheduleNotificationRequest] {
        ScheduleRecurrenceResolver.upcomingOccurrences(
            after: date,
            through: end,
            rules: rules,
            timeZone: timeZone
        )
        .filter {
            $0.scheduledStartAt > date
                && !excludingLogicalSlots.contains(
                    $0.id.logicalSlot
                )
        }
        .map { occurrence in
            let id = occurrence.id
            return ScheduleNotificationRequest(
                identifier: [
                    "gentle-loop.schedule",
                    id.ruleID.uuidString.lowercased(),
                    String(id.ruleRevision),
                    id.logicalLocalDate,
                ].joined(separator: "."),
                kind: occurrence.kind,
                deliveryDate: occurrence.scheduledStartAt
            )
        }
    }
}

public protocol ScheduleNotificationScheduling: Sendable {
    func replacePending(
        with requests: [ScheduleNotificationRequest],
        now: Date
    ) async throws
}

protocol ScheduleNotificationCenterServing: Sendable {
    func pendingRequestIdentifiers() async -> [String]
    func removePendingRequestIdentifiers(_ identifiers: [String])
    func authorizationAllowsDelivery() async -> Bool
    func add(
        _ request: ScheduleNotificationRequest,
        now: Date
    ) async throws
}

/// Local notifications are only a best-effort backup for the in-app engine.
/// Existing owned requests are removed regardless of current authorization;
/// denied or not-yet-requested status prevents only new delivery requests.
public actor SystemScheduleNotificationScheduler:
    ScheduleNotificationScheduling
{
    private static let identifierPrefix = "gentle-loop.schedule."

    private let center: any ScheduleNotificationCenterServing

    public init(
        center: UNUserNotificationCenter = .current()
    ) {
        self.center = SystemScheduleNotificationCenter(center: center)
    }

    init(center: any ScheduleNotificationCenterServing) {
        self.center = center
    }

    public func replacePending(
        with requests: [ScheduleNotificationRequest],
        now: Date
    ) async throws {
        let prior = await center.pendingRequestIdentifiers()
            .filter { $0.hasPrefix(Self.identifierPrefix) }
        center.removePendingRequestIdentifiers(prior)

        guard await center.authorizationAllowsDelivery() else {
            return
        }

        for request in requests {
            try await center.add(request, now: now)
        }
    }
}

private final class SystemScheduleNotificationCenter:
    ScheduleNotificationCenterServing,
    @unchecked Sendable
{
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter) {
        self.center = center
    }

    func pendingRequestIdentifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }

    func removePendingRequestIdentifiers(
        _ identifiers: [String]
    ) {
        center.removePendingNotificationRequests(
            withIdentifiers: identifiers
        )
    }

    func authorizationAllowsDelivery() async -> Bool {
        await center.notificationSettings()
            .authorizationStatus.allowsDelivery
    }

    func add(
        _ request: ScheduleNotificationRequest,
        now: Date
    ) async throws {
        let delay = request.deliveryDate.timeIntervalSince(now)
        guard delay > 0 else {
            return
        }
        let content = UNMutableNotificationContent()
        switch request.kind {
        case .focus:
            content.title = GentleLoopLocalization.string(
                "notification.schedule.focus.title"
            )
            content.body = GentleLoopLocalization.string(
                "notification.schedule.focus.body"
            )
        case .rest:
            content.title = GentleLoopLocalization.string(
                "notification.schedule.rest.title"
            )
            content.body = GentleLoopLocalization.string(
                "notification.schedule.rest.body"
            )
        }
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: delay,
            repeats: false
        )
        try await center.add(UNNotificationRequest(
            identifier: request.identifier,
            content: content,
            trigger: trigger
        ))
    }
}

private extension UNAuthorizationStatus {
    var allowsDelivery: Bool {
        switch self {
        case .authorized, .provisional, .ephemeral:
            true
        case .notDetermined, .denied:
            false
        @unknown default:
            false
        }
    }
}
