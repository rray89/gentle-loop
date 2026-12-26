import Foundation
import SwiftUI

/// The reusable T2 surface. Its caller owns snapshot loading and the presentation
/// clock; rendering this value cannot change execution or repository state.
struct M3TodayTimelineView: View {
    let projection: M3TodayTimelineProjection
    let now: Date
    /// The day, its zone and each record's identity. Today itself leaves them out.
    var showsRecordIdentity = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var selected: Selection?
    @State private var detailsExpanded = false

    /// The chart and Timeline details both list a segment; its details open
    /// beside the one that was clicked.
    private struct Selection: Equatable {
        let segmentID: String
        let inDetails: Bool
    }

    private let laneHeight: CGFloat = 42
    private let chartHeight: CGFloat = 190
    private let labelWidth: CGFloat = 72

    var body: some View {
        let presentation = projection.presentation(at: now)
        let actual = visibleActual(presentation)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Your schedule").font(.title3.weight(.semibold))
                if showsRecordIdentity {
                    Text("\(projection.day.dateKey) · \(projection.day.timeZoneIdentifier)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let workday = projection.day.workday {
                    Text("Workday \(time(workday.startsAt))–\(time(workday.endsAt))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Not tracked on this day.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            GeometryReader { viewport in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.clear.frame(height: 36)
                            Text("Planned").frame(height: laneHeight)
                            Color.clear.frame(height: 24)
                            Text("Actual").frame(height: laneHeight)
                        }
                        .font(.callout)
                        .frame(width: labelWidth, alignment: .leading)
                        .accessibilityHidden(true)
                        GeometryReader { proxy in
                            chart(width: proxy.size.width, actual: actual,
                                  presentation: presentation)
                        }
                        .frame(minWidth: 620, minHeight: chartHeight, maxHeight: chartHeight)
                    }
                    .frame(width: max(704, viewport.size.width))
                }
            }
            .frame(height: chartHeight)
            .accessibilityIdentifier("m3.timeline.chart")
            legend
            if projection.day.workday != nil {
                Text("Shaded edges are outside the Workday.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let issue = presentation.issue {
                Label(issue.message, systemImage: "info.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("m3.timeline.issue")
            }
            if projection.hiddenExecutionCount > 0 || presentation.hidesShortOpenExecution {
                Text("Focus and Rest shorter than 5 seconds are hidden here. Their records are retained.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("m3.timeline.short-execution-note")
            }
            if projection.day.workday != nil && projection.planned.isEmpty {
                Text("No planned occurrences for this day.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !projection.planned.isEmpty || !actual.isEmpty {
                details(planned: projection.planned, actual: actual)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceColor, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 1)
        }
        // The details close when the segment moves away from them: on scrolling,
        // and when the status above the timeline changes height.
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView(axis: .vertical)).minY } action: { _ in
            selected = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("m3.timeline")
    }

    private func visibleActual(
        _ presentation: M3TodayTimelinePresentation
    ) -> [M3TodayTimelineSegment] {
        guard presentation.issue != .clockBeforeSnapshot else { return [] }
        return (projection.completedActual + (presentation.openSegment.map { [$0] } ?? []))
            .filter(\.spansDisplayedTime)
    }

    /// Anchored to the clicked bar or row, so that it opens above it and
    /// leaves the goals below the timeline in view.
    private func detailsPopover(_ segment: M3TodayTimelineSegment, inDetails: Bool) -> some ViewModifier {
        let selection = Selection(segmentID: segment.id, inDetails: inDetails)
        return SegmentPopover(isPresented: Binding(
            get: { selected == selection },
            set: { if !$0, selected == selection { selected = nil } }
        )) { segmentDetails(segment) }
    }

    private struct SegmentPopover<Details: View>: ViewModifier {
        @Binding var isPresented: Bool
        @ViewBuilder let details: () -> Details
        func body(content: Content) -> some View {
            content.popover(isPresented: $isPresented, arrowEdge: .top, content: details)
        }
    }

    private func chart(
        width: CGFloat, actual: [M3TodayTimelineSegment],
        presentation: M3TodayTimelinePresentation
    ) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(axisTicks, id: \.self) { tick in
                let x = position(tick, width: width)
                Path { path in
                    path.move(to: CGPoint(x: x, y: 28))
                    path.addLine(to: CGPoint(x: x, y: 150))
                }
                .stroke(.primary.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                Text(time(tick)).font(.caption2).monospacedDigit()
                    .frame(width: 66)
                    .offset(x: min(max(x - 33, 0), width - 66), y: 0)
            }
            lane(projection.planned, title: "Planned", width: width)
                .offset(y: 36)
            lane(actual, title: "Actual", width: width)
                .offset(y: 102)
            if now.timeIntervalSinceReferenceDate.isFinite,
               presentation.issue != .clockBeforeSnapshot,
               now >= projection.axisStart, now <= projection.axisEnd {
                let x = position(now, width: width)
                Rectangle().fill(markerColor).frame(width: 1, height: 122)
                    .offset(x: min(max(x, 0), width - 1), y: 30)
                Circle().fill(markerColor).frame(width: 7, height: 7)
                    .offset(x: x - 3.5, y: 28)
                Text(time(now)).font(.caption.weight(.medium)).monospacedDigit()
                    .foregroundStyle(markerColor).frame(width: 90)
                    .offset(x: min(max(x - 45, 0), width - 90), y: 159)
                    .accessibilityLabel("Now, \(time(now, seconds: true))")
            }
        }
        .frame(width: width, height: chartHeight, alignment: .topLeading)
        .clipped()
    }

    private func lane(
        _ segments: [M3TodayTimelineSegment], title: String, width: CGFloat
    ) -> some View {
        ZStack(alignment: .leading) {
            Color.clear
            if let workday = projection.day.workday {
                outsideWorkday(
                    start: projection.axisStart, end: workday.startsAt, width: width
                )
                outsideWorkday(
                    start: workday.endsAt, end: projection.axisEnd, width: width
                )
            } else {
                Rectangle().fill(.secondary.opacity(0.09))
                    .overlay { Text("Not tracked").font(.caption).foregroundStyle(.secondary) }
            }
            ForEach(segments) { segment in
                let start = max(projection.axisStart, segment.start)
                let end = min(projection.axisEnd, segment.end)
                let segmentWidth = max(0, position(end, width: width) - position(start, width: width))
                if segmentWidth > 0 {
                    Button {
                        selected = .init(segmentID: segment.id, inDetails: false)
                    } label: {
                        segmentBar(segment, width: segmentWidth)
                    }
                    .buttonStyle(.plain)
                    .frame(width: segmentWidth, height: laneHeight)
                    .modifier(detailsPopover(segment, inDetails: false))
                    .offset(x: position(start, width: width))
                    .help(summary(segment))
                    .accessibilityLabel(summary(segment))
                    .accessibilityHint("Show the original record and explanation. Timeline details also lists every visible segment.")
                    .accessibilityIdentifier("m3.timeline.\(segment.id)")
                }
            }
        }
        .frame(width: width, height: laneHeight)
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("m3.timeline.\(title.lowercased())")
    }

    private func outsideWorkday(start: Date, end: Date, width: CGFloat) -> some View {
        let left = position(start, width: width)
        let span = max(0, position(end, width: width) - left)
        return Rectangle().fill(.secondary.opacity(0.09))
            .frame(width: span, height: laneHeight)
            .overlay {
                if span >= 74 {
                    Text("Not tracked").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .offset(x: left)
            .accessibilityLabel("Outside the recorded Workday")
    }

    private func segmentBar(_ segment: M3TodayTimelineSegment, width: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: min(4, width / 2))
        return shape.fill(fill(segment.kind))
            .overlay {
                shape.strokeBorder(
                    accent(segment.kind).opacity(contrast == .increased ? 1 : 0.38),
                    lineWidth: min(width, 1)
                )
            }
            .overlay(alignment: .leading) {
                if width >= 94 {
                    HStack(spacing: 7) {
                        Image(systemName: symbol(segment.kind))
                            .foregroundStyle(accent(segment.kind))
                        Text(title(segment.kind)).foregroundStyle(.primary)
                    }
                    .font(.caption).lineLimit(1).padding(.horizontal, 10)
                }
            }
            .frame(width: width, height: laneHeight)
            .clipped()
    }

    private var legend: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 105), alignment: .leading)],
            alignment: .leading, spacing: 10
        ) {
            ForEach(kinds, id: \.rawValue) { kind in
                HStack(spacing: 7) {
                    Rectangle().fill(fill(kind))
                        .overlay { Rectangle().strokeBorder(accent(kind).opacity(0.55), lineWidth: 1) }
                        .frame(width: 12, height: 12)
                    Text(title(kind)).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title(kind))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Timeline legend")
    }

    private func details(
        planned: [M3TodayTimelineSegment], actual: [M3TodayTimelineSegment]
    ) -> some View {
        DisclosureGroup(isExpanded: $detailsExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                detailLane(planned, title: "Planned")
                detailLane(actual, title: "Actual")
            }
            .padding(.top, 10)
        } label: {
            Text("Timeline details").font(.callout)
        }
        .accessibilityIdentifier("m3.timeline.details")
    }

    @ViewBuilder
    private func detailLane(_ segments: [M3TodayTimelineSegment], title laneTitle: String) -> some View {
        if !segments.isEmpty {
            Text(laneTitle).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(segments) { segment in
                Button {
                    selected = .init(segmentID: segment.id, inDetails: true)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: symbol(segment.kind)).frame(width: 16)
                            .foregroundStyle(accent(segment.kind))
                        Text(title(segment.kind)).frame(width: 86, alignment: .leading)
                        Text("\(time(segment.start, seconds: true))–\(time(segment.end, seconds: true))")
                            .monospacedDigit()
                        Spacer(minLength: 0)
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(detailsPopover(segment, inDetails: true))
                .help(summary(segment))
                .accessibilityLabel(summary(segment))
                .accessibilityHint("Show the original record and explanation")
                .accessibilityIdentifier("m3.timeline.detail.\(segment.id)")
            }
        }
    }

    private func segmentDetails(_ segment: M3TodayTimelineSegment) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("\(segment.lane == .planned ? "Planned" : "Actual") · \(title(segment.kind))",
                  systemImage: symbol(segment.kind))
                .font(.headline)
            Text(segment.explanation).fixedSize(horizontal: false, vertical: true)
            LabeledContent("Shown", value: "\(time(segment.start, seconds: true))–\(time(segment.end, seconds: true))")
            LabeledContent("Recorded start", value: instant(segment.sourceStart))
            LabeledContent("Recorded end", value: segment.sourceEnd.map(instant) ?? "Open — no end recorded")
            if showsRecordIdentity {
                LabeledContent("Record", value: segment.recordID.uuidString)
                if let occurrenceID = segment.occurrenceID {
                    LabeledContent("Occurrence", value: occurrenceID.uuidString)
                }
            }
            Text("Times use \(projection.day.timeZoneIdentifier).")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .textSelection(.enabled)
        .padding(20)
        .frame(width: 460, alignment: .leading)
    }

    private var axisTicks: [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: projection.day.timeZoneIdentifier) ?? .gmt
        let span = projection.axisEnd.timeIntervalSince(projection.axisStart)
        let step = span > 12 * 3600 ? 3 : (span > 7 * 3600 ? 2 : 1)
        guard var tick = calendar.nextDate(
            after: projection.axisStart.addingTimeInterval(-1),
            matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime
        ) else { return [] }
        var values: [Date] = []
        while tick <= projection.axisEnd && values.count < 30 {
            values.append(tick)
            guard let next = calendar.date(byAdding: .hour, value: step, to: tick), next > tick else { break }
            tick = next
        }
        return values
    }

    private func position(_ date: Date, width: CGFloat) -> CGFloat {
        let duration = projection.axisEnd.timeIntervalSince(projection.axisStart)
        guard duration > 0 else { return 0 }
        return width * min(max(date.timeIntervalSince(projection.axisStart) / duration, 0), 1)
    }

    private func summary(_ segment: M3TodayTimelineSegment) -> String {
        "\(segment.lane == .planned ? "Planned" : "Actual") \(title(segment.kind)), \(time(segment.start, seconds: true)) to \(time(segment.end, seconds: true)). \(segment.explanation)"
    }

    private func time(_ date: Date, seconds: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(identifier: projection.day.timeZoneIdentifier) ?? .gmt
        formatter.dateStyle = .none
        formatter.timeStyle = seconds ? .medium : .short
        return formatter.string(from: date)
    }

    private func instant(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(identifier: projection.day.timeZoneIdentifier) ?? .gmt
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
        return formatter.string(from: date)
    }

    private var kinds: [M3ActualKind] { [.focus, .rest, .idle, .away, .unavailable, .unknown] }

    private func title(_ kind: M3ActualKind) -> String {
        switch kind {
        case .focus: "Focus"
        case .rest: "Rest"
        case .idle: "Idle"
        case .away: "Away"
        case .unavailable: "Unavailable"
        case .unknown: "Unknown"
        }
    }

    private func symbol(_ kind: M3ActualKind) -> String {
        switch kind {
        case .focus: "briefcase"
        case .rest: "leaf"
        case .idle: "pause"
        case .away: "figure.walk"
        case .unavailable: "power"
        case .unknown: "questionmark"
        }
    }

    private var surfaceColor: Color {
        colorScheme == .dark
            ? Color(red: 0.055, green: 0.073, blue: 0.13)
            : Color(red: 0.995, green: 0.988, blue: 0.974)
    }

    private var markerColor: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.39, blue: 0.35) : .red
    }

    private func fill(_ kind: M3ActualKind) -> Color {
        let dark = colorScheme == .dark
        switch kind {
        case .focus: return dark ? Color(red: 0.24, green: 0.23, blue: 0.46) : Color(red: 0.87, green: 0.85, blue: 0.97)
        case .rest: return dark ? Color(red: 0.18, green: 0.32, blue: 0.24) : Color(red: 0.84, green: 0.92, blue: 0.80)
        case .idle: return dark ? Color(red: 0.48, green: 0.37, blue: 0.13) : Color(red: 1, green: 0.91, blue: 0.62)
        case .away: return dark ? Color(red: 0.27, green: 0.29, blue: 0.36) : Color(red: 0.87, green: 0.87, blue: 0.88)
        case .unavailable: return dark ? Color(red: 0.20, green: 0.23, blue: 0.29) : Color(red: 0.70, green: 0.71, blue: 0.74)
        case .unknown: return surfaceColor
        }
    }

    private func accent(_ kind: M3ActualKind) -> Color {
        switch kind {
        case .focus: return colorScheme == .dark ? Color(red: 0.73, green: 0.66, blue: 1) : Color(red: 0.31, green: 0.21, blue: 0.88)
        case .rest: return colorScheme == .dark ? Color(red: 0.67, green: 0.88, blue: 0.58) : Color(red: 0.25, green: 0.49, blue: 0.17)
        case .idle: return colorScheme == .dark ? .yellow : Color(red: 0.50, green: 0.35, blue: 0.03)
        case .away, .unavailable, .unknown: return .secondary
        }
    }
}
