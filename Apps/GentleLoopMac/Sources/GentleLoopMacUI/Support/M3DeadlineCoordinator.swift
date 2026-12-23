import Foundation
import Observation
import UserNotifications

/// A cancellable, event-driven one-shot. Implementations replace their current
/// event on every `schedule`, so an owner can never accumulate deadline timers.
@MainActor
public protocol M3DeadlineScheduling: AnyObject {
    func schedule(
        at deadline: Date,
        token: UUID,
        action: @escaping @MainActor (UUID) -> Void
    )
    func cancel()
}

@MainActor
public final class M3DispatchDeadlineScheduler: M3DeadlineScheduling {
    private var workItem: DispatchWorkItem?

    public init() {}

    public func schedule(
        at deadline: Date,
        token: UUID,
        action: @escaping @MainActor (UUID) -> Void
    ) {
        cancel()
        let delay = max(0, deadline.timeIntervalSinceNow)
        let item = DispatchWorkItem {
            Task { @MainActor in action(token) }
        }
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    public func cancel() {
        workItem?.cancel()
        workItem = nil
    }
}

public enum M3HeadsUpNotificationResult: Equatable, Sendable {
    case pending
    case accepted
    case denied
    case permissionNotRequested
    case failed(String)
}

public enum M3HeadsUpNotificationAuthorizationStatus: String, Equatable, Sendable {
    case authorized
    case provisional
    case ephemeral
    case denied
    case notDetermined
    case unknown
}

public enum M3HeadsUpNotificationPermissionDecision: Equatable, Sendable {
    case deliver
    case denied
    case permissionNotRequested
    case unavailable

    public static func decision(
        for status: M3HeadsUpNotificationAuthorizationStatus
    ) -> Self {
        switch status {
        case .authorized, .provisional, .ephemeral:
            .deliver
        case .denied:
            .denied
        case .notDetermined:
            .permissionNotRequested
        case .unknown:
            .unavailable
        }
    }
}

/// One ordinary non-action notification request. The callback reports API
/// acceptance only; it cannot prove that Focus Mode displayed the notification.
@MainActor
public protocol M3HeadsUpNotificationDelivering: AnyObject {
    func deliver(
        _ deadline: M3NextDeadline,
        completion: @escaping @MainActor (M3HeadsUpNotificationResult) -> Void
    )
    func cancel(identifier: String)
}

/// Production UserNotifications adapter. It never asks for permission and the
/// payload has no category, actions, custom sound, or execution callback.
@MainActor
public final class SystemM3HeadsUpNotificationDelivery:
    M3HeadsUpNotificationDelivering
{
    private let center: UNUserNotificationCenter
    private var inFlightIdentifiers: Set<String> = []
    private var cancelledIdentifiers: Set<String> = []

    public init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    public func deliver(
        _ deadline: M3NextDeadline,
        completion: @escaping @MainActor (M3HeadsUpNotificationResult) -> Void
    ) {
        let identifier = deadline.identity.notificationIdentifier
        inFlightIdentifiers.insert(identifier)
        Task { @MainActor [weak self] in
            guard let self, self.isCurrent(identifier) else { return }
            let settings = await center.notificationSettings()
            let status = Self.map(settings.authorizationStatus)
            switch M3HeadsUpNotificationPermissionDecision.decision(for: status) {
            case .denied:
                finish(identifier, with: .denied, completion: completion)
            case .permissionNotRequested:
                finish(identifier, with: .permissionNotRequested, completion: completion)
            case .unavailable:
                finish(identifier, with: .failed("Notification authorization is unavailable."), completion: completion)
            case .deliver:
                guard isCurrent(identifier) else { return }
                let content = UNMutableNotificationContent()
                switch deadline.occurrence.kind {
                case .focus:
                    content.title = "Focus starting soon"
                case .rest:
                    content.title = "Rest starting soon"
                }
                content.body = "Your next scheduled block is coming up."
                let request = UNNotificationRequest(
                    identifier: identifier,
                    content: content,
                    trigger: nil
                )
                do {
                    try await center.add(request)
                    guard isCurrent(identifier) else {
                        removeNotification(identifier)
                        clearInFlight(identifier)
                        return
                    }
                    finish(identifier, with: .accepted, completion: completion)
                } catch {
                    guard isCurrent(identifier) else {
                        clearInFlight(identifier)
                        return
                    }
                    finish(identifier, with: .failed(String(describing: error)), completion: completion)
                }
            }
        }
    }

    public func cancel(identifier: String) {
        if inFlightIdentifiers.contains(identifier) {
            cancelledIdentifiers.insert(identifier)
        }
        removeNotification(identifier)
    }

    private func isCurrent(_ identifier: String) -> Bool {
        inFlightIdentifiers.contains(identifier)
            && !cancelledIdentifiers.contains(identifier)
    }

    private func finish(
        _ identifier: String,
        with result: M3HeadsUpNotificationResult,
        completion: @MainActor (M3HeadsUpNotificationResult) -> Void
    ) {
        clearInFlight(identifier)
        completion(result)
    }

    private func clearInFlight(_ identifier: String) {
        inFlightIdentifiers.remove(identifier)
        cancelledIdentifiers.remove(identifier)
    }

    private func removeNotification(_ identifier: String) {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    private static func map(
        _ status: UNAuthorizationStatus
    ) -> M3HeadsUpNotificationAuthorizationStatus {
        switch status {
        case .authorized: .authorized
        case .provisional: .provisional
        case .ephemeral: .ephemeral
        case .denied: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }
}

/// Coordinates one future deadline and one current delivery attempt. Delivery
/// status is diagnostic only; there is no retry loop or execution-state writer.
@MainActor
@Observable
public final class M3DeadlineCoordinator {
    private static let maximumDeliveredIdentities = 4_096

    public private(set) var nextDeadline: M3NextDeadline?
    public private(set) var notificationResult: M3HeadsUpNotificationResult?
    public private(set) var companionResult: M3HeadsUpCompanionResult = .notPresented
    public private(set) var deliveryAttemptCount = 0

    private let clock: () -> Date
    private let scheduler: any M3DeadlineScheduling
    private let notificationDelivery: any M3HeadsUpNotificationDelivering
    private let companionPresenter: any M3HeadsUpCompanionPresenting
    private var observation: M3DeadlineScheduleObservation?
    private var deliveredKeys: Set<M3DeadlineDeduplicationKey> = []
    private var didReachDeliveredIdentityLimit = false
    private var scheduledToken: UUID?
    private var activeDelivery: M3NextDeadline?
    private var activeDeliveryToken: UUID?

    public init(
        clock: @escaping () -> Date = Date.init,
        scheduler: any M3DeadlineScheduling,
        notificationDelivery: any M3HeadsUpNotificationDelivering,
        companionPresenter: any M3HeadsUpCompanionPresenting
    ) {
        self.clock = clock
        self.scheduler = scheduler
        self.notificationDelivery = notificationDelivery
        self.companionPresenter = companionPresenter
    }

    /// Replaces the immutable source observation. A changed observation
    /// invalidates asynchronous completions and dismisses its current surfaces.
    public func update(
        _ observation: M3DeadlineScheduleObservation,
        at now: Date? = nil
    ) {
        if self.observation != observation {
            invalidateActiveDelivery()
        }
        self.observation = observation
        reconcile(at: now ?? clock())
    }

    /// Call after a wall-clock jump or another event that changes the sampled
    /// time. Expired heads-ups are skipped and never replayed as catch-up.
    public func clockDidChange(to now: Date? = nil) {
        reconcile(at: now ?? clock(), forceRearm: true)
    }

    public func stop() {
        scheduler.cancel()
        scheduledToken = nil
        nextDeadline = nil
        observation = nil
        invalidateActiveDelivery()
    }

    private func reconcile(at now: Date, forceRearm: Bool = false) {
        guard let observation else {
            replaceScheduledDeadline(with: nil)
            return
        }
        guard !didReachDeliveredIdentityLimit else {
            replaceScheduledDeadline(with: nil)
            return
        }
        let next = M3DeadlineSource.nextDeadline(
            in: observation,
            after: now,
            excluding: deliveredKeys
        )
        replaceScheduledDeadline(with: next, forceRearm: forceRearm)
    }

    private func replaceScheduledDeadline(
        with deadline: M3NextDeadline?,
        forceRearm: Bool = false
    ) {
        if !forceRearm,
           let current = nextDeadline,
           let deadline,
           current.identity == deadline.identity,
           current.deliveryAt == deadline.deliveryAt,
           scheduledToken != nil
        {
            return
        }

        scheduler.cancel()
        scheduledToken = nil
        nextDeadline = deadline
        guard let deadline else { return }

        let token = UUID()
        scheduledToken = token
        scheduler.schedule(at: deadline.deliveryAt, token: token) { [weak self] firedToken in
            self?.deadlineDidFire(token: firedToken, expected: deadline)
        }
    }

    private func deadlineDidFire(token: UUID, expected deadline: M3NextDeadline) {
        guard scheduledToken == token,
              nextDeadline?.identity == deadline.identity,
              let observation,
              observation.generation == deadline.identity.observationGeneration,
              observation.availability.permitsReminder,
              observation.currentState != .unavailable
        else {
            return
        }

        // Consume a matching one-shot before checking wall time. If it fired
        // early after a clock rollback, reconciliation must install a fresh
        // relative timer instead of retaining the consumed token.
        scheduledToken = nil
        scheduler.cancel()
        let now = clock()
        guard now >= deadline.deliveryAt,
              now < deadline.occurrenceStartsAt
        else {
            reconcile(at: now)
            return
        }

        nextDeadline = nil
        let deduplicationKey = deadline.identity.deduplicationKey
        guard !deliveredKeys.contains(deduplicationKey) else {
            reconcile(at: now)
            return
        }
        guard deliveredKeys.count < Self.maximumDeliveredIdentities else {
            // Exact dedupe is retained for this coordinator's whole session.
            // Once the bounded set is full, fail closed instead of forgetting
            // an identity that a wall-clock rollback could make eligible again.
            didReachDeliveredIdentityLimit = true
            reconcile(at: now)
            return
        }
        deliveredKeys.insert(deduplicationKey)
        if deliveredKeys.count == Self.maximumDeliveredIdentities {
            didReachDeliveredIdentityLimit = true
        }

        invalidateActiveDelivery()
        activeDelivery = deadline
        let deliveryToken = UUID()
        activeDeliveryToken = deliveryToken
        notificationResult = .pending
        deliveryAttemptCount += 1
        companionResult = observation.availability.permitsCompanion
            ? companionPresenter.present(deadline)
            : .notPresented

        notificationDelivery.deliver(deadline) { [weak self] result in
            guard let self,
                  self.activeDeliveryToken == deliveryToken,
                  self.activeDelivery?.identity == deadline.identity
            else {
                return
            }
            self.notificationResult = result
        }

        reconcile(at: now)
    }

    private func invalidateActiveDelivery() {
        if let currentDelivery = activeDelivery {
            notificationDelivery.cancel(
                identifier: currentDelivery.identity.notificationIdentifier
            )
            activeDelivery = nil
        }
        activeDeliveryToken = nil
        companionPresenter.dismiss()
        notificationResult = nil
        companionResult = .notPresented
    }
}
