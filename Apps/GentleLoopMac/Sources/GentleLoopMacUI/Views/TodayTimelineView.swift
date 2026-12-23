import Foundation
import SwiftUI

import GentleLoopCore

public struct TodayTimelineView: View {
    private let timeline: TodayTimeline
    private let timeZoneIdentifier: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    public init(
        timeline: TodayTimeline,
        timeZoneIdentifier: String
    ) {
        self.timeline = timeline
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            axisLabels

            laneRow(
                title: L10n.string("timeline.planned"),
                lane: .planned,
                identifier: AccessibilityID.todayPlannedLane
            )
            laneRow(
                title: L10n.string("timeline.observed"),
                lane: .observed,
                identifier: AccessibilityID.todayObservedLane
            )

            scheduledDetails
            legend
        }
        .accessibilityElement(children: .contain)
    }

    private var axisLabels: some View {
        // The hidden label gives the row one line of height; the visible ones
        // are placed on the same width the lanes use.
        Text(axisLabel(at: 0))
            .font(.caption2)
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { proxy in
                    let axisWidth = proxy.size.width
                    ZStack(alignment: .leading) {
                        ForEach(0..<5, id: \.self) { index in
                            Text(axisLabel(at: index))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .alignmentGuide(.leading) { label in
                                    -TodayTimelinePresentation.axisLabelLeading(
                                        fraction: Double(index) / 4,
                                        labelWidth: label.width,
                                        axisWidth: axisWidth
                                    )
                                }
                        }
                    }
                }
            }
            .padding(.leading, 86)
    }

    private func laneRow(
        title: String,
        lane: TimelineLane,
        identifier: String
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(
                    lane == .planned
                        ? DaylightColor.focus(
                            colorScheme: colorScheme,
                            contrast: contrast
                        )
                        : DaylightColor.rest(
                            colorScheme: colorScheme,
                            contrast: contrast
                        )
                )
                .frame(width: 76, alignment: .leading)

            GeometryReader { proxy in
                let markerPosition = timeline.normalizedPosition(
                    of: timeline.observationBoundary
                )

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(.primary.opacity(0.035))

                    ForEach(timeline.segments(in: lane)) { segment in
                        if let frame = timeline.normalizedFrame(
                            forSegmentID: segment.id
                        ) {
                            let segmentWidth = max(
                                2,
                                proxy.size.width * frame.width
                            )
                            TimelineSegmentView(
                                segment: segment,
                                label: TodayTimelinePresentation.segmentLabel(
                                    segment
                                ),
                                timeRange: timeRange(segment),
                                showsText: segmentWidth >= 76
                            )
                            .frame(
                                width: segmentWidth,
                                height: 42
                            )
                            .offset(x: proxy.size.width * frame.start)
                            .help(
                                segmentHelp(segment)
                            )
                        }
                    }

                    Rectangle()
                        .fill(
                            DaylightColor.rest(
                                colorScheme: colorScheme,
                                contrast: contrast
                            )
                        )
                        .frame(width: 1, height: 50)
                        .offset(
                            x: max(
                                0,
                                (proxy.size.width * markerPosition) - 0.5
                            )
                        )
                }
            }
            .frame(height: 50)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(title)
    }

    @ViewBuilder
    private var scheduledDetails: some View {
        let scheduledSegments = timeline.segments(in: .planned)
            .filter { $0.disposition == .scheduled }
            .sorted { $0.start < $1.start }

        if !scheduledSegments.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("timeline.upcoming"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(scheduledSegments) { segment in
                    Label(
                        L10n.format(
                            "timeline.segment_description",
                            arguments: [
                                TodayTimelinePresentation.segmentTitle(
                                    segment
                                ),
                                timeRange(segment),
                            ]
                        ),
                        systemImage: "clock"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 86)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(
                L10n.string("timeline.upcoming.accessibility")
            )
        }
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.string("timeline.elapsed_totals"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(
                columns: [
                    GridItem(
                        .adaptive(minimum: 118, maximum: 180),
                        alignment: .leading
                    ),
                ],
                alignment: .leading,
                spacing: 8
            ) {
                ForEach(
                    TodayTimelinePresentation.legendDescriptors,
                    id: \.category
                ) { descriptor in
                    legendItem(descriptor)
                }
            }
        }
        .padding(.leading, 86)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            L10n.string("timeline.elapsed_totals.accessibility")
        )
    }

    private func legendItem(
        _ descriptor: TimelineLegendDescriptor
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: descriptor.symbolName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(legendColor(descriptor.category))
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(descriptor.title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(duration(
                TodayTimelinePresentation.totalDuration(
                    for: descriptor.category,
                    in: timeline
                )
            ))
                .font(.caption2.weight(.medium))
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func legendColor(_ category: TimelineCategory) -> Color {
        switch category {
        case .plannedFocus:
            DaylightColor.focus(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .plannedRest:
            DaylightColor.focus(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .activeUse:
            DaylightColor.rest(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .breakScreenVisible:
            DaylightColor.rest(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .away:
            .secondary
        case .unknown:
            .primary
        }
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }

    private func axisLabel(at index: Int) -> String {
        let axisDuration = timeline.axisEnd.timeIntervalSince(
            timeline.axisStart
        )
        let date = timeline.axisStart.addingTimeInterval(
            axisDuration * (Double(index) / 4)
        )
        return timeFormatter.string(from: date)
    }

    private func timeRange(_ segment: TimelineSegment) -> String {
        L10n.format(
            "timeline.time_range",
            arguments: [
                timeFormatter.string(from: segment.start),
                timeFormatter.string(from: segment.end),
            ]
        )
    }

    private func segmentHelp(_ segment: TimelineSegment) -> String {
        L10n.format(
            "timeline.segment_description",
            arguments: [
                TodayTimelinePresentation.segmentTitle(segment),
                timeRange(segment),
            ]
        )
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

    private func duration(_ seconds: TimeInterval) -> String {
        L10n.compactDuration(seconds: seconds)
    }
}

struct TimelineLegendDescriptor: Equatable, Sendable {
    let category: TimelineCategory
    let title: String
    let symbolName: String
}

enum TodayTimelinePresentation {
    /// Centers a label on its time, kept inside the axis at both ends.
    static func axisLabelLeading(
        fraction: Double,
        labelWidth: CGFloat,
        axisWidth: CGFloat
    ) -> CGFloat {
        max(0, min(axisWidth * fraction - labelWidth / 2, axisWidth - labelWidth))
    }

    static var legendDescriptors: [TimelineLegendDescriptor] {
        [
            TimelineLegendDescriptor(
                category: .plannedFocus,
                title: L10n.string("timeline.planned_focus"),
                symbolName: "diamond.fill"
            ),
            TimelineLegendDescriptor(
                category: .plannedRest,
                title: L10n.string("timeline.planned_rest"),
                symbolName: "diamond"
            ),
            TimelineLegendDescriptor(
                category: .activeUse,
                title: L10n.string("timeline.active_use"),
                symbolName: "circle.fill"
            ),
            TimelineLegendDescriptor(
                category: .breakScreenVisible,
                title: L10n.string("timeline.break_screen"),
                symbolName: "line.3.horizontal"
            ),
            TimelineLegendDescriptor(
                category: .away,
                title: L10n.string("timeline.away"),
                symbolName: "minus"
            ),
            TimelineLegendDescriptor(
                category: .unknown,
                title: L10n.string("timeline.unknown"),
                symbolName: "square"
            ),
        ]
    }

    static func segmentLabel(_ segment: TimelineSegment) -> String {
        switch segment.category {
        case .plannedFocus:
            L10n.string("phase.focus")
        case .plannedRest:
            L10n.string("phase.rest")
        case .activeUse:
            L10n.string("timeline.active_use")
        case .breakScreenVisible:
            L10n.string("timeline.break_screen")
        case .away:
            L10n.string("timeline.away")
        case .unknown:
            L10n.string("timeline.unknown")
        }
    }

    static func segmentTitle(_ segment: TimelineSegment) -> String {
        let base = segmentLabel(segment)
        return segment.disposition == .scheduled
            ? L10n.format(
                "timeline.scheduled_suffix",
                arguments: [base]
            )
            : base
    }

    static func totalDuration(
        for category: TimelineCategory,
        in timeline: TodayTimeline
    ) -> TimeInterval {
        timeline.elapsedDuration(for: category)
    }
}

private struct TimelineSegmentView: View {
    let segment: TimelineSegment
    let label: String
    let timeRange: String
    let showsText: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(segmentFill)

            if segment.category == .breakScreenVisible {
                DiagonalStripePattern()
                    .stroke(
                        DaylightColor.rest(
                            colorScheme: colorScheme,
                            contrast: contrast
                        ).opacity(contrast == .increased ? 0.9 : 0.62),
                        style: StrokeStyle(lineWidth: 1)
                    )
                    .clipShape(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }

            if segment.lane == .planned {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        DaylightColor.focus(
                            colorScheme: colorScheme,
                            contrast: contrast
                        ),
                        style: StrokeStyle(
                            lineWidth: 1,
                            dash: segment.category == .plannedRest ? [4, 3] : []
                        )
                    )
            }

            if showsText {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(timeRange)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            L10n.format(
                "timeline.segment_description",
                arguments: [label, timeRange]
            )
        )
    }

    private var segmentFill: Color {
        switch segment.category {
        case .plannedFocus:
            return DaylightColor.focusFill(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .plannedRest:
            return DaylightColor.focusFill(
                colorScheme: colorScheme,
                contrast: contrast
            ).opacity(0.72)
        case .activeUse:
            return DaylightColor.restFill(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .breakScreenVisible:
            return DaylightColor.restFill(
                colorScheme: colorScheme,
                contrast: contrast
            ).opacity(0.76)
        case .away:
            return .secondary.opacity(
                contrast == .increased ? 0.3 : 0.2
            )
        case .unknown:
            return .primary.opacity(
                contrast == .increased ? 0.20 : 0.1
            )
        }
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }
}

private struct DiagonalStripePattern: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let spacing: CGFloat = 7
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(
                to: CGPoint(x: x + rect.height, y: rect.minY)
            )
            x += spacing
        }
        return path
    }
}
