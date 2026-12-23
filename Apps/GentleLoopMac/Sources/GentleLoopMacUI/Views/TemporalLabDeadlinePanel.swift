#if DEBUG
import Foundation
import Observation
import SwiftUI

import GentleLoopCore

/// Standalone M3 delivery test surface. It owns an in-memory native-value
/// scenario and virtual clock, and never opens or replaces the shared Lab store.
@MainActor
public struct TemporalLabDeadlinePanel: View {
    @State private var model: TemporalLabDeadlinePanelModel

    public init() {
        _model = State(initialValue: TemporalLabDeadlinePanelModel())
    }

    public var body: some View {
        GroupBox("M3 non-actionable deadline delivery") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Delivery test · isolated native schedule values · no execution writes")
                    .font(.headline)
                Text("This panel drives the M3 deadline coordinator and its notification and companion adapters. It does not load, clear, or change Temporal Lab data.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack {
                    Picker("Schedule", selection: Binding(
                        get: { model.scenario },
                        set: { model.selectScenario($0) }
                    )) {
                        ForEach(TemporalLabDeadlineScenario.allCases, id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }
                    .frame(maxWidth: 210)
                    Picker("Session", selection: Binding(
                        get: { model.availability },
                        set: { model.selectAvailability($0) }
                    )) {
                        Text("Active and unlocked").tag(M3DeadlineSessionAvailability.activeUnlocked)
                        Text("Away").tag(M3DeadlineSessionAvailability.away)
                        Text("Unknown").tag(M3DeadlineSessionAvailability.unknown)
                        Text("Unavailable").tag(M3DeadlineSessionAvailability.unavailable)
                    }
                    .frame(maxWidth: 230)
                    Picker("App", selection: Binding(
                        get: { model.applicationState },
                        set: { model.selectApplicationState($0) }
                    )) {
                        Text("Foreground").tag(M3DeadlineApplicationState.foreground)
                        Text("Background").tag(M3DeadlineApplicationState.background)
                    }
                    .frame(maxWidth: 150)
                }

                HStack {
                    Picker("Notification permission", selection: Binding(
                        get: { model.notificationMode },
                        set: { model.selectNotificationMode($0) }
                    )) {
                        Text("Use macOS permission").tag(TemporalLabNotificationMode.system)
                        Text("Simulate permission off").tag(TemporalLabNotificationMode.permissionOff)
                        Text("Simulate delivery failure").tag(TemporalLabNotificationMode.failure)
                    }
                    .frame(maxWidth: 250)
                    Text("Simulation never changes macOS notification settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Virtual clock")
                    Text(model.clockDescription)
                        .font(.system(.body, design: .monospaced))
                    Spacer()
                    Button("Arm next heads-up", action: model.arm)
                        .accessibilityIdentifier("temporal-lab.deadline.arm")
                    Button("Advance to deadline and deliver", action: model.advanceAndDeliver)
                        .disabled(model.scheduler.scheduledAt == nil)
                        .accessibilityIdentifier("temporal-lab.deadline.deliver")
                    Button("Cancel", action: model.cancel)
                        .accessibilityIdentifier("temporal-lab.deadline.cancel")
                }

                Divider()
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("Next deadline").foregroundStyle(.secondary)
                        Text(model.nextDeadlineDescription)
                    }
                    GridRow {
                        Text("System notification").foregroundStyle(.secondary)
                        Text(model.notificationResultDescription)
                    }
                    GridRow {
                        Text("Pointer companion").foregroundStyle(.secondary)
                        Text(model.companionResultDescription)
                    }
                    GridRow {
                        Text("Persistent writes").foregroundStyle(.secondary)
                        Text("None · no repository or execution writer")
                    }
                }
                .font(.callout)

                if let message = model.message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("temporal-lab.deadline-panel")
    }
}

enum TemporalLabDeadlineScenario: String, CaseIterable {
    case firstBlock
    case fullGap
    case shortGap
    case backToBack

    var title: String {
        switch self {
        case .firstBlock: "First block"
        case .fullGap: "Full gap"
        case .shortGap: "Short gap"
        case .backToBack: "Back-to-back"
        }
    }
}

enum TemporalLabNotificationMode: String {
    case system
    case permissionOff
    case failure
}

@MainActor
@Observable
final class TemporalLabDeadlineClock {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

@MainActor
@Observable
final class TemporalLabDeadlinePanelModel {
    private(set) var scenario = TemporalLabDeadlineScenario.fullGap
    private(set) var availability = M3DeadlineSessionAvailability.activeUnlocked
    private(set) var applicationState = M3DeadlineApplicationState.foreground
    private(set) var notificationMode = TemporalLabNotificationMode.permissionOff
    let clock: TemporalLabDeadlineClock
    let scheduler: TemporalLabManualDeadlineScheduler
    let delivery: TemporalLabNotificationDeliveryRouter
    let coordinator: M3DeadlineCoordinator
    private let companion: any M3HeadsUpCompanionPresenting
    private let scenarioAnchor: Date
    private var generation: UInt64 = 0
    private var isArmed = false
    var message: String?

    init(
        anchor suppliedAnchor: Date? = nil,
        scheduler suppliedScheduler: TemporalLabManualDeadlineScheduler? = nil,
        companionPresenter suppliedCompanion: (any M3HeadsUpCompanionPresenting)? = nil
    ) {
        let anchor = suppliedAnchor ?? Self.currentHourAnchor()
        let clock = TemporalLabDeadlineClock(now: anchor)
        let scheduler = suppliedScheduler ?? TemporalLabManualDeadlineScheduler()
        let delivery = TemporalLabNotificationDeliveryRouter()
        let companion = suppliedCompanion ?? M3HeadsUpCompanionPresentationCoordinator()
        self.clock = clock
        self.scheduler = scheduler
        self.delivery = delivery
        self.companion = companion
        scenarioAnchor = anchor
        coordinator = M3DeadlineCoordinator(
            clock: { [weak clock] in clock?.now ?? .distantPast },
            scheduler: scheduler,
            notificationDelivery: delivery,
            companionPresenter: companion
        )

    }

    var nextDeadlineDescription: String {
        guard let deadline = coordinator.nextDeadline else {
            return "No valid future advance heads-up"
        }
        return "\(deadline.occurrence.kind.rawValue.capitalized) at \(Self.time(deadline.deliveryAt)); block starts \(Self.time(deadline.occurrenceStartsAt))"
    }

    var clockDescription: String { Self.time(clock.now) }

    var notificationResultDescription: String {
        switch coordinator.notificationResult {
        case .none: "Not sent"
        case .pending: "Checking permission / sending"
        case .accepted: "Accepted by macOS notification API"
        case .denied:
            notificationMode == .permissionOff ? "Simulated permission off" : "Denied by macOS"
        case .permissionNotRequested: "Permission has not been requested"
        case let .failed(message): "Failed: \(message)"
        }
    }

    var companionResultDescription: String {
        switch coordinator.companionResult {
        case .notPresented: "Not presented"
        case .shown: "Shown for two seconds"
        case .noPointerContext: "No pointer display is available"
        case .noSafePlacement: "No safe clamped placement"
        case .panelUnavailable: "The panel could not be shown"
        }
    }

    func selectScenario(_ value: TemporalLabDeadlineScenario) {
        guard scenario != value else { return }
        scenario = value
        refreshArmedObservation()
    }

    func selectAvailability(_ value: M3DeadlineSessionAvailability) {
        guard availability != value else { return }
        availability = value
        refreshArmedObservation()
    }

    func selectApplicationState(_ value: M3DeadlineApplicationState) {
        guard applicationState != value else { return }
        applicationState = value
        refreshArmedObservation()
    }

    func selectNotificationMode(_ value: TemporalLabNotificationMode) {
        notificationMode = value
        delivery.mode = value
    }

    func arm() {
        coordinator.stop()
        clock.now = scenarioAnchor
        isArmed = true
        installCurrentObservation(at: clock.now)
        if let deadline = coordinator.nextDeadline {
            message = "Lab clock reset. One replaceable deadline is armed for \(Self.time(deadline.deliveryAt)). No schedule or execution record was written."
        } else {
            message = "This scenario has no valid future advance heads-up at the virtual time."
        }
    }

    private func refreshArmedObservation() {
        guard isArmed else { return }
        installCurrentObservation(at: clock.now)
        if let deadline = coordinator.nextDeadline {
            message = "Delivery configuration updated. One replaceable deadline remains armed for \(Self.time(deadline.deliveryAt)). No notification was sent."
        } else {
            message = "Delivery configuration updated. No valid future advance heads-up is available."
        }
    }

    private func installCurrentObservation(at now: Date) {
        generation &+= 1
        let observation = Self.observation(
            scenario: scenario,
            anchor: scenarioAnchor,
            availability: availability,
            applicationState: applicationState,
            generation: generation
        )
        coordinator.update(observation, at: now)
    }

    func advanceAndDeliver() {
        guard let scheduledAt = scheduler.scheduledAt else { return }
        clock.now = scheduledAt
        guard scheduler.fireIfDue(at: clock.now) else { return }
        message = "The actual M3 coordinator and selected delivery adapters handled the deadline. The Lab fixture is unchanged."
    }

    func cancel() {
        isArmed = false
        coordinator.stop()
        message = "The delivery preview was cancelled."
    }

    private static func observation(
        scenario: TemporalLabDeadlineScenario,
        anchor: Date,
        availability: M3DeadlineSessionAvailability,
        applicationState: M3DeadlineApplicationState = .foreground,
        generation: UInt64
    ) -> M3DeadlineScheduleObservation {
        let dayKey = utcDayKey(anchor)
        let workday = M3WorkdaySnapshot(
            ruleID: UUID(uuidString: "A0700000-0000-0000-0000-000000000001")!,
            ruleRevision: 1,
            localDayKey: dayKey,
            startsAt: anchor.addingTimeInterval(-60 * 60),
            endsAt: anchor.addingTimeInterval(8 * 60 * 60),
            timeZoneIdentifier: "UTC"
        )
        let entries: [(Int, Int, M3PlanKind)] = switch scenario {
        case .firstBlock:
            [(10, 40, .focus)]
        case .fullGap:
            [(0, 3, .focus), (10, 40, .rest)]
        case .shortGap:
            [(0, 9, .focus), (10, 40, .rest)]
        case .backToBack:
            [(0, 10, .focus), (10, 40, .rest)]
        }
        let occurrences = entries.enumerated().map { index, entry in
            M3PlannedOccurrence(
                occurrenceID: UUID(uuidString: String(format: "A0700000-0000-0000-0000-%012d", index + 100))!,
                dateKey: dayKey,
                planRevision: 1,
                kind: entry.2,
                startsAt: anchor.addingTimeInterval(TimeInterval(entry.0 * 60)),
                endsAt: anchor.addingTimeInterval(TimeInterval(entry.1 * 60)),
                anchorTimeZoneIdentifier: "UTC"
            )
        }
        return M3DeadlineScheduleObservation(
            planRevision: 1,
            occurrences: occurrences,
            workdays: [workday],
            currentState: availability == .unavailable ? .unavailable : .idle,
            availability: availability,
            applicationState: applicationState,
            generation: generation
        )
    }

    private static func currentHourAnchor() -> Date {
        let date = Date()
        return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 3_600).rounded(.down) * 3_600)
    }

    private static func utcDayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year!, components.month!, components.day!)
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

@MainActor
final class TemporalLabManualDeadlineScheduler: M3DeadlineScheduling {
    private(set) var scheduledAt: Date?
    private(set) var activeToken: UUID?
    private var action: (@MainActor (UUID) -> Void)?
    private var historicalActions: [UUID: @MainActor (UUID) -> Void] = [:]

    func schedule(
        at deadline: Date,
        token: UUID,
        action: @escaping @MainActor (UUID) -> Void
    ) {
        self.scheduledAt = deadline
        activeToken = token
        self.action = action
        historicalActions[token] = action
    }

    func cancel() {
        scheduledAt = nil
        activeToken = nil
        action = nil
    }

    func fireIfDue(at now: Date) -> Bool {
        guard let scheduledAt, scheduledAt <= now,
              let token = activeToken, let action
        else {
            return false
        }
        cancel()
        action(token)
        return true
    }

    func fireStale(token: UUID) {
        historicalActions[token]?(token)
    }
}

@MainActor
final class TemporalLabNotificationDeliveryRouter: M3HeadsUpNotificationDelivering {
    var mode: TemporalLabNotificationMode = .permissionOff
    private var systemDelivery: SystemM3HeadsUpNotificationDelivery?

    func deliver(
        _ deadline: M3NextDeadline,
        completion: @escaping @MainActor (M3HeadsUpNotificationResult) -> Void
    ) {
        switch mode {
        case .system:
            let systemDelivery = systemDelivery ?? SystemM3HeadsUpNotificationDelivery()
            self.systemDelivery = systemDelivery
            systemDelivery.deliver(deadline, completion: completion)
        case .permissionOff:
            completion(.denied)
        case .failure:
            completion(.failed("Simulated notification delivery failure."))
        }
    }

    func cancel(identifier: String) {
        systemDelivery?.cancel(identifier: identifier)
    }
}
#endif
