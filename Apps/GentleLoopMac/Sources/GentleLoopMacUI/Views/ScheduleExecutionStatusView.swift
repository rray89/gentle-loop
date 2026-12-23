import SwiftUI

import GentleLoopDesign

/// A compact row explaining whether scheduled reminders are working, with
/// an optional recovery button. Shared by the menu bar and the Schedule page.
public struct ScheduleExecutionStatusView: View {
    private let status: ScheduleExecutionStatus
    private let timeZone: TimeZone
    private let onAction: ((ScheduleExecutionRecoveryAction) -> Void)?

    @Environment(\.locale) private var locale

    public init(
        status: ScheduleExecutionStatus,
        timeZone: TimeZone = .autoupdatingCurrent,
        onAction: ((ScheduleExecutionRecoveryAction) -> Void)? = nil
    ) {
        self.status = status
        self.timeZone = timeZone
        self.onAction = onAction
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: status.systemImage)
                .foregroundStyle(iconStyle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.title)
                    .font(.callout.weight(.medium))
                if let explanation = status.explanation(timeZone: timeZone, locale: locale) {
                    Text(explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let action = status.recoveryAction, let onAction {
                Button(action.title) { onAction(action) }
                    .controlSize(.small)
                    .accessibilityIdentifier("schedule-execution-status.action.\(action.rawValue)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedule-execution-status")
    }

    private var iconStyle: AnyShapeStyle {
        switch status.tone {
        case .normal: AnyShapeStyle(.green)
        case .quiet: AnyShapeStyle(.secondary)
        case .attention: AnyShapeStyle(.orange)
        }
    }
}

/// Renders the source's status (with today's pause applied), or nothing.
/// A `resumeReminders` recovery is handled by the pause store directly.
struct ScheduleExecutionStatusSection: View {
    let source: ScheduleExecutionStatusSource?
    let remindersPause: RemindersPausedTodayStore?
    var timeZone: TimeZone = .autoupdatingCurrent

    var body: some View {
        if let status = displayedStatus {
            ScheduleExecutionStatusView(status: status, timeZone: timeZone, onAction: perform)
        }
    }

    var displayedStatus: ScheduleExecutionStatus? {
        Self.displayedStatus(source: source?.status, pausedToday: remindersPause?.isPausedToday == true)
    }

    static func displayedStatus(source: ScheduleExecutionStatus?, pausedToday: Bool) -> ScheduleExecutionStatus? {
        source?.applyingRemindersPause(pausedToday)
    }

    private func perform(_ action: ScheduleExecutionRecoveryAction) {
        if action == .resumeReminders, let remindersPause {
            remindersPause.resumeToday()
            return
        }
        source?.performRecovery?(action)
    }
}

/// The "Pause reminders for today" switch, bound to the pause store only.
struct RemindersPausedTodayToggle: View {
    static let title = "Pause reminders for today"
    static let explanation = "The rest of today's blocks will not remind you. The block in progress continues. Reminders resume automatically tomorrow."

    let store: RemindersPausedTodayStore
    var showsExplanation = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(Self.title, isOn: Binding(
                get: { store.isPausedToday },
                set: { store.setPausedToday($0) }
            ))
            .toggleStyle(.switch)
            .accessibilityIdentifier("reminders-paused-today.toggle")
            if showsExplanation {
                Text(Self.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
