import SwiftUI

import GentleLoopCore

struct ProtectionDelayNotice: View {
    let state: ProtectionDelayViewState
    let timeZoneIdentifier: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: systemImage)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(
                    L10n.format(
                        "protection.delay.reevaluate",
                        arguments: [
                            timeFormatter.string(
                                from: state.reevaluationAt
                            ),
                        ]
                    )
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(
            Color.orange.opacity(0.1),
            in: RoundedRectangle(
                cornerRadius: 10,
                style: .continuous
            )
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AccessibilityID.protectionDelay)
    }

    private var systemImage: String {
        state.confidence == .blocked
            ? "shield.fill"
            : "shield.lefthalf.filled"
    }

    private var title: String {
        state.confidence == .blocked
            ? L10n.string("protection.delay.blocked")
            : L10n.string("protection.delay.unknown")
    }

    private var detail: String {
        switch state.reason {
        case .excludedApplication:
            L10n.string("protection.reason.excluded_app")
        case .conditionalSignalBlocked:
            L10n.string("protection.reason.conditional_blocked")
        case .frontmostApplicationUnavailable:
            L10n.string("protection.reason.frontmost_unavailable")
        case .conditionalSignalsUnavailable:
            L10n.string("protection.reason.signals_unavailable")
        case .staleConditionalSignal:
            L10n.string("protection.reason.signal_stale")
        case nil:
            L10n.string("protection.reason.signals_unavailable")
        }
    }

    private var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(
            identifier: timeZoneIdentifier
        ) ?? .autoupdatingCurrent
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }
}

struct ProtectionSuppressionNotice: View {
    let state: ProtectionSuppressionRecord
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "shield.checkered")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.string("protection.suppression.title"))
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(
                    L10n.string("protection.suppression.dismiss"),
                    action: dismiss
                )
                .font(.caption.weight(.medium))
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityIdentifier(
                    AccessibilityID.protectionSuppressionDismiss
                )
            }
        }
        .padding(10)
        .background(
            Color.orange.opacity(0.1),
            in: RoundedRectangle(
                cornerRadius: 10,
                style: .continuous
            )
        )
        .accessibilityIdentifier(
            AccessibilityID.protectionSuppression
        )
    }

    private var detail: String {
        switch (state.source, state.confidence) {
        case (.routine, .blocked):
            L10n.string("protection.suppression.routine.blocked")
        case (.routine, .unknown):
            L10n.string("protection.suppression.routine.unknown")
        case (.schedule, .blocked):
            L10n.string("protection.suppression.schedule.blocked")
        case (.schedule, .unknown):
            L10n.string("protection.suppression.schedule.unknown")
        case (_, .clear):
            L10n.string("protection.suppression.unknown")
        }
    }
}
