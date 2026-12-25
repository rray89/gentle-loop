import Foundation
import SwiftUI

/// T3 reads one detached accounting result. It owns only explanation-popover
/// presentation; there is no clock, runtime state or repository dependency.
struct M3TodayGoalsView: View {
    let projection: M3TodayGoalsProjection

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedMetric: Metric?

    private enum Metric: String, CaseIterable, Identifiable {
        case focus = "Focus goal", rest = "Rest goal"
        case guided = "Rest Time", away = "Away Time"
        var id: String { rawValue }
        var identifier: String {
            switch self {
            case .focus: "focus"
            case .rest: "rest"
            case .guided: "guided"
            case .away: "away"
            }
        }
        var symbol: String {
            switch self {
            case .focus: "briefcase"
            case .rest: "leaf"
            case .guided: "circle.dotted"
            case .away: "figure.walk"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Divider()
            if projection.day.workday == nil {
                Text("Not tracked on this day.")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("m3.goals.untracked")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 24, alignment: .leading)],
                      alignment: .leading, spacing: 24) {
                ForEach(Metric.allCases) { metric in measure(metric) }
            }
            dailySummary
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceColor, in: RoundedRectangle(cornerRadius: 12))
        .popover(item: $selectedMetric) { metric in
            VStack(alignment: .leading, spacing: 12) {
                Label(metric.rawValue, systemImage: metric.symbol).font(.headline)
                Text(explanation(metric)).fixedSize(horizontal: false, vertical: true)
                Text(accessibilitySummary(metric)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout).padding(20).frame(width: 320, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Today goals")
        .accessibilityIdentifier("m3.goals")
    }

    private func measure(_ metric: Metric) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: metric.symbol).font(.title3).foregroundStyle(accent(metric))
                    .accessibilityHidden(true)
                Text(metric.rawValue).font(.callout).foregroundStyle(.secondary)
                Button { selectedMetric = metric } label: {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(explanation(metric))
                .accessibilityLabel("About \(metric.rawValue)")
                .accessibilityIdentifier("m3.goals.\(metric.identifier).info")
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(M3TodayGoalsText.duration(seconds(metric)))
                    .font(.system(size: 29, weight: .semibold)).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle(metric)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let fraction = fillFraction(metric) {
                    HStack(spacing: 9) {
                        GeometryReader { geometry in
                            Capsule().fill(.secondary.opacity(0.22))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(accent(metric))
                                        .frame(width: geometry.size.width * min(1, max(0, fraction)))
                                }
                        }
                        .frame(height: 6).accessibilityHidden(true)
                        if let percentage = percentage(metric) {
                            Text(M3TodayGoalsText.percentage(percentage))
                                .font(.caption).monospacedDigit().fixedSize()
                        }
                    }.padding(.top, 5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary(metric))
            .accessibilityIdentifier("m3.goals.\(metric.identifier).value")
            if metric == .rest {
                Text("Rest Time + Away Time count toward your Rest goal.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 164, alignment: .topLeading)
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.12)).frame(width: 1) }
        .accessibilityElement(children: .contain)
    }

    private var dailySummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Daily Summary").font(.headline)
            Text("Focus: \(M3TodayGoalsText.duration(projection.actualFocusSeconds)) actual · \(M3TodayGoalsText.duration(projection.plannedFocusSeconds)) planned.")
            Text("Rest credit: \(M3TodayGoalsText.duration(projection.restCreditSeconds)) of \(M3TodayGoalsText.duration(projection.plannedRestSeconds)) planned — Rest Time \(M3TodayGoalsText.duration(projection.guidedRestSeconds)) + Away Time \(M3TodayGoalsText.duration(projection.awaySeconds)).")
            ForEach(projection.summaryReasons) { reason in
                Label {
                    Text(reason.explanation).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: reasonSymbol(reason.kind)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("m3.goals.reason.\(reason.id)")
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("m3.goals.summary")
    }

    private func seconds(_ metric: Metric) -> TimeInterval {
        switch metric {
        case .focus: projection.actualFocusSeconds
        case .rest: projection.restCreditSeconds
        case .guided: projection.guidedRestSeconds
        case .away: projection.awaySeconds
        }
    }
    private func percentage(_ metric: Metric) -> Double? {
        switch metric {
        case .focus: projection.focusPercentage
        case .rest: projection.restPercentage
        case .guided, .away: nil
        }
    }
    private func fillFraction(_ metric: Metric) -> Double? {
        switch metric {
        case .focus: projection.focusPercentage.map { $0 / 100 }
        case .rest: projection.restPercentage.map { $0 / 100 }
        case .guided, .away:
            projection.plannedRestSeconds > 0 ? seconds(metric) / projection.plannedRestSeconds : nil
        }
    }
    private func subtitle(_ metric: Metric) -> String {
        switch metric {
        case .focus:
            projection.plannedFocusSeconds > 0
                ? "of \(M3TodayGoalsText.duration(projection.plannedFocusSeconds))"
                : "No planned Focus"
        case .rest:
            projection.plannedRestSeconds > 0
                ? "of \(M3TodayGoalsText.duration(projection.plannedRestSeconds))"
                : "No planned Rest"
        case .guided: "Guided Rest"
        case .away: "Recorded Away"
        }
    }
    private func accessibilitySummary(_ metric: Metric) -> String {
        let value = "\(metric.rawValue), \(M3TodayGoalsText.duration(seconds(metric))), \(subtitle(metric))"
        return value + (percentage(metric).map { ", \(M3TodayGoalsText.percentage($0))" } ?? "")
    }
    private func explanation(_ metric: Metric) -> String {
        switch metric {
        case .focus:
            "Actual Focus divided by planned Focus. The percentage can exceed 100%; the bar fills at 100%. Each Focus execution must last at least 5 seconds before its time inside this Workday and day counts. No planned Focus means no percentage."
        case .rest:
            "Guided Rest plus recorded Away, divided by planned Rest. Only the percentage and bar stop at 100%; all Rest credit and both component durations remain visible. No planned Rest means no percentage."
        case .guided:
            "Time in recorded Rest executions lasting at least 5 seconds, inside this Workday and day. On-screen and Off-screen are the same Rest state. The bar compares Rest Time with planned Rest."
        case .away:
            "Recorded Away inside this Workday and day counts toward Rest credit, including intervals shorter than 5 seconds. The bar compares Away Time with planned Rest."
        }
    }
    private func reasonSymbol(_ kind: M3TodayGoalsSummaryReason.Kind) -> String {
        switch kind {
        case .pendingFocus, .missedNoResponse, .expiredNoResponse: "clock"
        case .skipped: "forward.end"
        case .awayInterruption, .awayCredit: "figure.walk"
        case .protectedFocus, .protectedIdle, .protectedSuppression: "shield"
        case .temporaryFocus: "briefcase"
        case .temporaryRest: "leaf"
        case .unavailable: "power"
        case .unknown: "questionmark.circle"
        case .excludedShortExecution: "info.circle"
        case .remindersPaused: "bell.slash"
        }
    }
    private func accent(_ metric: Metric) -> Color {
        switch metric {
        case .focus: colorScheme == .dark ? Color(red: 0.62, green: 0.49, blue: 1) : Color(red: 0.30, green: 0.20, blue: 0.92)
        case .rest, .guided: colorScheme == .dark ? Color(red: 0.49, green: 0.76, blue: 0.38) : Color(red: 0.32, green: 0.65, blue: 0.25)
        case .away: colorScheme == .dark ? Color(red: 0.56, green: 0.59, blue: 0.65) : Color(red: 0.55, green: 0.56, blue: 0.59)
        }
    }
    private var surfaceColor: Color {
        colorScheme == .dark
            ? Color(red: 0.055, green: 0.073, blue: 0.13)
            : Color(red: 0.995, green: 0.988, blue: 0.974)
    }
}

/// Shared visible/accessibility formatting preserves positive subsecond Away.
enum M3TodayGoalsText {
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds > 0 else { return "0m" }
        if seconds < 0.001 { return "<0.001s" }
        let hours = Int(seconds / 3600)
        let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
        let remainder = seconds.truncatingRemainder(dividingBy: 60)
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours)h") }
        if minutes > 0 || hours > 0 { parts.append(String(format: hours > 0 ? "%02dm" : "%dm", minutes)) }
        if remainder >= 0.001 {
            let formatted = remainder.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))
                .precision(.fractionLength(0...3)).grouping(.never))
            parts.append("\(formatted)s")
        }
        return parts.joined(separator: " ")
    }

    static func percentage(_ value: Double) -> String {
        if value > 0 && value < 0.1 { return "<0.1%" }
        if value > 100 && value < 100.1 { return ">100%" }
        return value.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))
            .precision(.fractionLength(0...1)).grouping(.never)) + "%"
    }
}
