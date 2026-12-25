import Foundation
import SwiftUI

/// T1 renders frozen facts and emits the exact action supplied with those facts.
/// Its caller owns the clock, persistence, command validation and refreshes.
struct M3TodayCurrentStatusView: View {
    let presentation: M3TodayCurrentPresentation
    let onAction: (M3TodayCurrentAction) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.gentleLoopReduceTransparencyOverride) private var reduceTransparencyOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                actualBadge
                Text(presentation.title)
                    .font(.system(size: 25, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("a20.current.title")
                if let seconds = presentation.remainingSeconds {
                    Text(countdown(seconds))
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .accessibilityLabel("Remaining, \(remainingDescription(seconds))")
                        .accessibilityIdentifier("a20.current.remaining")
                }
                if let end = presentation.endsAt {
                    Text("Ends at \(time(end))")
                        .font(.body).foregroundStyle(.secondary)
                        .accessibilityIdentifier("a20.current.ends-at")
                }
                if !presentation.explanation.isEmpty {
                    Text(presentation.explanation)
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("a20.current.explanation")
                }
                if let mode = presentation.restMode {
                    Text(mode.rawValue)
                        .font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("a20.current.rest-mode")
                }
            }
            if !currentActions.isEmpty {
                actionGroup(currentActions)
                    .accessibilityIdentifier("a20.current.actions")
            }
            if let next = presentation.next {
                comingNext(next)
            }
            if let outcome = presentation.outcome {
                Label(outcome, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("a20.current.outcome")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { atmosphere }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Current status and actions")
        .accessibilityIdentifier("a20.current")
    }

    private var actualBadge: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                stateLabel
                if presentation.isTemporary { temporaryLabel }
            }
            VStack(alignment: .leading, spacing: 8) {
                stateLabel
                if presentation.isTemporary { temporaryLabel }
            }
        }
    }

    private var stateLabel: some View {
        Label(presentation.actualLabel.uppercased(), systemImage: stateSymbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(stateAccent)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(stateAccent.opacity(colorScheme == .dark ? 0.18 : 0.10),
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(stateAccent, lineWidth: 1)
                }
            }
            .fixedSize()
            .accessibilityLabel(presentation.kind == nil
                                ? presentation.actualLabel : "Current Actual: \(presentation.actualLabel)")
            .accessibilityIdentifier("a20.current.actual")
    }

    private var temporaryLabel: some View {
        Text("Temporary")
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .accessibilityLabel("Temporary execution")
            .accessibilityIdentifier("a20.current.temporary")
    }

    private func comingNext(_ next: M3TodayCurrentNext) -> some View {
        // Keep Escape on this decision group. No handler exists when Hide is
        // absent (hidden, stale, expired, unavailable or informational context).
        let hide = pendingActions.first { $0.intent == .hidePending }
        return VStack(alignment: .leading, spacing: 12) {
            Text("Coming Next")
                .textCase(.uppercase)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Text(nextSummary(next))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("a20.next.title")
            if let explanation = presentation.pendingExplanation {
                Text(explanation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("a20.next.explanation")
            }
            if !pendingActions.isEmpty {
                actionGroup(pendingActions)
                    .padding(.top, 4)
                    .accessibilityIdentifier("a20.next.actions")
            }
        }
        .onExitCommand(perform: hide.map { action in { onAction(action) } })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("a20.next")
    }

    private func actionGroup(_ actions: [M3TodayCurrentAction]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                ForEach(actions) { action in
                    actionButton(action, primary: action.id == actions.first?.id)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(actions) { action in
                    actionButton(action, primary: action.id == actions.first?.id)
                }
            }
        }
    }

    @ViewBuilder
    private func actionButton(_ action: M3TodayCurrentAction, primary: Bool) -> some View {
        let button = Button { onAction(action) } label: {
            Text(action.label).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 14, weight: .medium))
        .controlSize(.large)
        .accessibilityLabel(action.label)
        .accessibilityIdentifier(action.id)
        if primary {
            button.buttonStyle(.borderedProminent).tint(actionAccent)
        } else {
            button.buttonStyle(.bordered).tint(secondaryActionAccent)
        }
    }

    private var currentActions: [M3TodayCurrentAction] {
        presentation.actions.filter { !isPendingAction($0) }
    }

    private var pendingActions: [M3TodayCurrentAction] {
        presentation.actions.filter(isPendingAction)
    }

    private func isPendingAction(_ action: M3TodayCurrentAction) -> Bool {
        [.startPending, .skipPending, .hidePending].contains(action.intent)
    }

    private func nextSummary(_ next: M3TodayCurrentNext) -> String {
        let kind = next.kind.rawValue.capitalized
        // A block without a note has only its kind for a title.
        if next.title == kind {
            return next.isPending
                ? "\(kind) \(time(next.startsAt))–\(time(next.endsAt))" : "\(kind) at \(time(next.startsAt))"
        }
        return next.isPending
            ? "\(next.title) · \(kind) \(time(next.startsAt))–\(time(next.endsAt))"
            : "\(next.title) · \(kind) at \(time(next.startsAt))"
    }

    private func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(identifier: presentation.timeZoneIdentifier) ?? .gmt
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func countdown(_ seconds: Int) -> String {
        let safe = max(0, seconds)
        if safe >= 3600 {
            return String(format: "%d:%02d:%02d", safe / 3600, safe / 60 % 60, safe % 60)
        }
        return String(format: "%02d:%02d", safe / 60, safe % 60)
    }

    private func remainingDescription(_ seconds: Int) -> String {
        let safe = max(0, seconds)
        if safe >= 3600 {
            return "\(safe / 3600) hours, \(safe / 60 % 60) minutes, \(safe % 60) seconds"
        }
        return "\(safe / 60) minutes, \(safe % 60) seconds"
    }

    private var stateSymbol: String {
        switch presentation.kind {
        case .focus: "briefcase"
        case .rest: "leaf"
        case .idle: "pause"
        case .away: "figure.walk"
        case .unavailable: "power"
        case .unknown: "questionmark"
        case nil: "calendar"
        }
    }

    private var stateAccent: Color {
        switch presentation.kind {
        case .focus: colorScheme == .dark
            ? Color(red: 0.75, green: 0.69, blue: 1) : Color(red: 0.31, green: 0.21, blue: 0.88)
        case .rest: colorScheme == .dark
            ? Color(red: 0.68, green: 0.88, blue: 0.59) : Color(red: 0.24, green: 0.47, blue: 0.17)
        case .idle: colorScheme == .dark
            ? Color(red: 1, green: 0.85, blue: 0.42) : Color(red: 0.51, green: 0.35, blue: 0.03)
        case .away, .unavailable, .unknown, nil: Color.secondary
        }
    }

    private var actionAccent: Color {
        colorScheme == .dark
            ? Color(red: 0.37, green: 0.25, blue: 0.88)
            : Color(red: 0.28, green: 0.17, blue: 0.90)
    }

    private var secondaryActionAccent: Color {
        colorScheme == .dark
            ? Color(red: 0.75, green: 0.69, blue: 1)
            : actionAccent
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    private var atmosphere: some View {
        let dark = colorScheme == .dark
        return ZStack(alignment: .topTrailing) {
            (dark ? Color(red: 0.055, green: 0.073, blue: 0.13)
                  : Color(red: 0.995, green: 0.988, blue: 0.974))
            if !reduceTransparency && contrast != .increased {
                LinearGradient(
                    colors: [Color.clear, dark
                             ? Color(red: 0.13, green: 0.20, blue: 0.40).opacity(0.50)
                             : Color(red: 1, green: 0.85, blue: 0.63).opacity(0.45)],
                    startPoint: .leading, endPoint: .topTrailing
                )
            }
        }
        .accessibilityHidden(true)
    }
}
