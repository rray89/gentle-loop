import AppKit
import CoreGraphics
import Foundation

import GentleLoopCore

enum DeadlinePresenceReason: Hashable {
    case sleeping
    case displaySleeping
    case sessionInactive
    case locked
    case screenStateUnconfirmed
}

struct DeadlinePresenceTracker: Equatable {
    private(set) var reasons: Set<DeadlinePresenceReason>

    init(screenLockState: Bool? = false) {
        switch screenLockState {
        case true:
            reasons = [.locked]
        case false:
            reasons = []
        case nil:
            reasons = [.screenStateUnconfirmed]
        }
    }

    var presence: IntentDeadlinePresence {
        reasons.isEmpty ? .active : .away
    }

    var observationPresence: ObservationPresence {
        if
            reasons.contains(.sessionInactive)
                || reasons.contains(.screenStateUnconfirmed)
        {
            return .unknown
        }
        return reasons.isEmpty ? .active : .away
    }

    mutating func add(_ reason: DeadlinePresenceReason) {
        reasons.insert(reason)
    }

    mutating func remove(_ reason: DeadlinePresenceReason) {
        reasons.remove(reason)
    }

    mutating func replace(
        _ removed: DeadlinePresenceReason,
        with added: DeadlinePresenceReason?
    ) {
        reasons.remove(removed)
        if let added {
            reasons.insert(added)
        }
    }

    mutating func confirmScreenUnlocked() {
        reasons.remove(.locked)
        reasons.remove(.screenStateUnconfirmed)
    }
}

public struct SystemPresenceBoundary: Equatable, Sendable {
    public let reading: ClockReading
    public let deadlinePresence: IntentDeadlinePresence
    public let observationPresence: ObservationPresence

    public init(
        reading: ClockReading,
        deadlinePresence: IntentDeadlinePresence,
        observationPresence: ObservationPresence
    ) {
        self.reading = reading
        self.deadlinePresence = deadlinePresence
        self.observationPresence = observationPresence
    }
}

/// A separate stream for definite native Away evidence. It never projects the
/// compatibility monitor's conservative `away`/`unknown` booleans.
public struct SystemAwayBoundary: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case reasonsChanged(added: [M3AwayReason], removed: [M3AwayReason])
        case timeContextChanged
    }

    public let reading: ClockReading
    public let eventID: UUID
    public let eventStreamID: UUID
    public let eventOrder: UInt64
    public let change: Change
    public let activeReasons: [M3AwayReason]

    public init(reading: ClockReading, eventID: UUID, eventStreamID: UUID,
                eventOrder: UInt64, change: Change, activeReasons: [M3AwayReason]) {
        self.reading = reading
        self.eventID = eventID
        self.eventStreamID = eventStreamID
        self.eventOrder = eventOrder
        self.change = change
        self.activeReasons = activeReasons.sorted { $0.rawValue < $1.rawValue }
    }
}

/// Fuses macOS sleep, display, session, and lock signals into the conservative
/// active/away fact needed when an intent reaches its deadline.
@MainActor
public final class SystemDeadlinePresenceMonitor: NSObject {
    public var onPresenceBoundary:
        (@MainActor (SystemPresenceBoundary) async -> Void)?
    public var onAwayBoundary:
        (@MainActor (SystemAwayBoundary) async -> Void)?

    public var deadlinePresence: IntentDeadlinePresence {
        tracker.presence
    }

    public var observationPresence: ObservationPresence {
        tracker.observationPresence
    }

    public var activeAwayReasons: [M3AwayReason] {
        definiteAwayReasons.sorted { $0.rawValue < $1.rawValue }
    }

    private var tracker: DeadlinePresenceTracker
    private var definiteAwayReasons: Set<M3AwayReason>
    private let awayEventStreamID = UUID()
    private var awayEventOrder: UInt64 = 0
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let systemCenter: NotificationCenter
    private let queryScreenLockState: () -> Bool?
    private let readClock: () -> ClockReading
    private var boundaryDeliveryTask: Task<Void, Never>?
    private var awayBoundaryDeliveryTask: Task<Void, Never>?
    nonisolated(unsafe) private var observerTokens: [
        (center: NotificationCenter, token: NSObjectProtocol)
    ] = []

    public convenience init(
        clock: @escaping () -> ClockReading
    ) {
        self.init(
            workspaceCenter: NSWorkspace.shared.notificationCenter,
            distributedCenter: DistributedNotificationCenter.default(),
            systemCenter: NotificationCenter.default,
            queryScreenLockState: Self.readScreenLockState,
            readClock: clock
        )
    }

    convenience init(
        workspaceCenter: NotificationCenter,
        distributedCenter: NotificationCenter,
        systemCenter: NotificationCenter,
        queryScreenLockState: @escaping () -> Bool?
    ) {
        let clock = SystemClockSource()
        self.init(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            systemCenter: systemCenter,
            queryScreenLockState: queryScreenLockState,
            readClock: clock.read
        )
    }

    init(
        workspaceCenter: NotificationCenter,
        distributedCenter: NotificationCenter,
        systemCenter: NotificationCenter,
        queryScreenLockState: @escaping () -> Bool?,
        readClock: @escaping () -> ClockReading
    ) {
        let initialLockState = queryScreenLockState()
        tracker = DeadlinePresenceTracker(screenLockState: initialLockState)
        definiteAwayReasons = initialLockState == true ? [.locked] : []
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.systemCenter = systemCenter
        self.queryScreenLockState = queryScreenLockState
        self.readClock = readClock
        super.init()
        registerForNotifications()
    }

    deinit {
        boundaryDeliveryTask?.cancel()
        awayBoundaryDeliveryTask?.cancel()
        for registration in observerTokens {
            registration.center.removeObserver(registration.token)
        }
    }

    private func registerForNotifications() {
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            observe(workspaceCenter, name: name)
        }
        for name in [
            Notification.Name("com.apple.screenIsLocked"),
            Notification.Name("com.apple.screenIsUnlocked"),
        ] {
            observe(distributedCenter, name: name)
        }
        for name in [
            Notification.Name.NSSystemClockDidChange,
            Notification.Name.NSSystemTimeZoneDidChange,
            Notification.Name.NSCalendarDayChanged,
        ] {
            observe(systemCenter, name: name)
        }
    }

    private func observe(
        _ center: NotificationCenter,
        name: Notification.Name
    ) {
        let token = center.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let name = notification.name
            MainActor.assumeIsolated {
                self?.handle(name)
            }
        }
        observerTokens.append((center, token))
    }

    private func handle(_ name: Notification.Name) {
        switch name {
        case NSWorkspace.willSleepNotification:
            systemWillSleep()
        case NSWorkspace.didWakeNotification:
            systemDidWake()
        case NSWorkspace.screensDidSleepNotification:
            displaysDidSleep()
        case NSWorkspace.screensDidWakeNotification:
            displaysDidWake()
        case NSWorkspace.sessionDidResignActiveNotification:
            sessionDidResignActive()
        case NSWorkspace.sessionDidBecomeActiveNotification:
            sessionDidBecomeActive()
        case Notification.Name("com.apple.screenIsLocked"):
            screenDidLock()
        case Notification.Name("com.apple.screenIsUnlocked"):
            screenDidUnlock()
        default:
            systemTimeContextDidChange()
        }
    }

    private func systemWillSleep() {
        transition { tracker in
            tracker.add(.sleeping)
        }
        transitionAway { $0.insert(.machineSleeping) }
    }

    private func systemDidWake() {
        let lockState = queryScreenLockState()
        transition { tracker in
            if lockState == true {
                tracker.replace(.sleeping, with: .locked)
                tracker.remove(.screenStateUnconfirmed)
            } else if lockState == false {
                tracker.remove(.sleeping)
                tracker.confirmScreenUnlocked()
            } else {
                tracker.add(.screenStateUnconfirmed)
            }
        }
        transitionAway { reasons in
            switch lockState {
            case true:
                reasons.remove(.machineSleeping)
                reasons.insert(.locked)
            case false:
                reasons.remove(.machineSleeping)
                reasons.remove(.locked)
            case nil:
                break
            }
        }
    }

    private func displaysDidSleep() {
        transition { tracker in
            tracker.add(.displaySleeping)
        }
        transitionAway { $0.insert(.displaySleeping) }
    }

    private func displaysDidWake() {
        let lockState = queryScreenLockState()
        transition { tracker in
            if lockState == true {
                tracker.replace(.displaySleeping, with: .locked)
                tracker.remove(.screenStateUnconfirmed)
            } else if lockState == false {
                tracker.remove(.displaySleeping)
                tracker.confirmScreenUnlocked()
            } else {
                tracker.add(.screenStateUnconfirmed)
            }
        }
        transitionAway { reasons in
            switch lockState {
            case true:
                reasons.remove(.displaySleeping)
                reasons.insert(.locked)
            case false:
                reasons.remove(.displaySleeping)
                reasons.remove(.locked)
            case nil:
                break
            }
        }
    }

    private func sessionDidResignActive() {
        transition { tracker in
            tracker.add(.sessionInactive)
        }
        transitionAway { $0.insert(.switchedAwayFromThisSession) }
    }

    private func sessionDidBecomeActive() {
        let lockState = queryScreenLockState()
        transition { tracker in
            if lockState == true {
                tracker.remove(.sessionInactive)
                tracker.add(.locked)
                tracker.remove(.screenStateUnconfirmed)
            } else if lockState == false {
                tracker.remove(.sessionInactive)
                tracker.confirmScreenUnlocked()
            } else {
                tracker.add(.screenStateUnconfirmed)
            }
        }
        transitionAway { reasons in
            reasons.remove(.switchedAwayFromThisSession)
            if lockState == true {
                reasons.insert(.locked)
            } else if lockState == false {
                reasons.remove(.locked)
            }
        }
    }

    private func screenDidLock() {
        transition { tracker in
            tracker.add(.locked)
            tracker.remove(.screenStateUnconfirmed)
        }
        transitionAway { $0.insert(.locked) }
    }

    private func screenDidUnlock() {
        transition { tracker in
            tracker.confirmScreenUnlocked()
        }
        transitionAway { $0.remove(.locked) }
    }

    private func systemTimeContextDidChange() {
        publishPresenceBoundary()
        transitionAway({ _ in }, timeContextChanged: true)
    }

    private func transitionAway(
        _ update: (inout Set<M3AwayReason>) -> Void,
        timeContextChanged: Bool = false
    ) {
        let previous = definiteAwayReasons
        update(&definiteAwayReasons)
        let added = definiteAwayReasons.subtracting(previous).sorted { $0.rawValue < $1.rawValue }
        let removed = previous.subtracting(definiteAwayReasons).sorted { $0.rawValue < $1.rawValue }
        guard !added.isEmpty || !removed.isEmpty || timeContextChanged else { return }
        let change: SystemAwayBoundary.Change = timeContextChanged
            ? .timeContextChanged
            : .reasonsChanged(added: added, removed: removed)
        awayEventOrder += 1
        let boundary = SystemAwayBoundary(
            reading: readClock(),
            eventID: UUID(),
            eventStreamID: awayEventStreamID,
            eventOrder: awayEventOrder,
            change: change,
            activeReasons: activeAwayReasons
        )
        let precedingDelivery = awayBoundaryDeliveryTask
        awayBoundaryDeliveryTask = Task { @MainActor in
            _ = await precedingDelivery?.value
            guard !Task.isCancelled else { return }
            await onAwayBoundary?(boundary)
        }
    }

    private func transition(
        _ update: (inout DeadlinePresenceTracker) -> Void
    ) {
        var next = tracker
        update(&next)
        guard next != tracker else {
            publishPresenceBoundary()
            return
        }

        let previousPresence = tracker.presence
        let nextPresence = next.presence
        if previousPresence == .away, nextPresence == .active {
            // An overdue deadline must reconcile while the Mac is still away.
            publishPresenceBoundary()
            tracker = next
            publishPresenceBoundary()
        } else {
            // Enter away before reconciling so sleep/lock cannot earn credit.
            tracker = next
            publishPresenceBoundary()
        }
    }

    private func publishPresenceBoundary() {
        guard let onPresenceBoundary else {
            return
        }
        let boundary = SystemPresenceBoundary(
            reading: readClock(),
            deadlinePresence: tracker.presence,
            observationPresence: tracker.observationPresence
        )
        let precedingDelivery = boundaryDeliveryTask
        boundaryDeliveryTask = Task { @MainActor in
            _ = await precedingDelivery?.value
            guard !Task.isCancelled else {
                return
            }
            await onPresenceBoundary(boundary)
        }
    }

    func waitForPendingPresenceBoundaries() async {
        _ = await boundaryDeliveryTask?.value
        _ = await awayBoundaryDeliveryTask?.value
    }

    private static func readScreenLockState() -> Bool? {
        guard
            let session = CGSessionCopyCurrentDictionary()
                as? [String: Any]
        else {
            return nil
        }
        if let isLocked = session["CGSSessionScreenIsLocked"] as? Bool {
            return isLocked
        }
        // The key is normally absent while an otherwise valid session is
        // unlocked. An empty/unavailable dictionary remains unconfirmed.
        return session.isEmpty ? nil : false
    }
}
