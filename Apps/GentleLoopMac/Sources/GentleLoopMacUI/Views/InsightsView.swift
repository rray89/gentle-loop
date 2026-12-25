import SwiftUI
import UniformTypeIdentifiers

import GentleLoopCore

public struct InsightsView: View {
    private let state: InsightsViewState
    private let makeCSV: () -> String
    private let send: (AppAction) -> Void

    @State private var showsDefinitions = false
    @State private var showsExportPreview = false
    @State private var exportAfterPreviewDismissal = false
    @State private var showsExporter = false
    @State private var exportDocument: HistoryCSVDocument?
    @State private var exportErrorMessage = ""
    @State private var showsExportError = false
    @State private var showsDeleteConfirmation = false

    public init(
        state: InsightsViewState,
        makeCSV: @escaping () -> String,
        send: @escaping (AppAction) -> Void
    ) {
        self.state = state
        self.makeCSV = makeCSV
        self.send = send
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    observedLegend
                    HistoryTrendView(
                        days: state.days,
                        medianFocusIntervalDuration:
                            state.medianFocusIntervalDuration,
                        timeZoneIdentifier:
                            state.timeZoneIdentifier
                    )

                    ForEach(Array(state.days.reversed())) { day in
                        HistoryDayCard(
                            day: day,
                            isToday:
                                day.localDayKey
                                    == state.days.last?.localDayKey,
                            timeZoneIdentifier:
                                state.timeZoneIdentifier
                        )
                    }
                }
                .padding(28)
            }
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityIdentifier(AccessibilityID.insightsRoot)
        .sheet(isPresented: $showsDefinitions) {
            InsightDefinitionsView {
                showsDefinitions = false
            }
        }
        .sheet(
            isPresented: $showsExportPreview,
            onDismiss: prepareExportAfterPreviewDismissal
        ) {
            exportPreview
        }
        .fileExporter(
            isPresented: $showsExporter,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: state.suggestedFileName
        ) { result in
            exportDocument = nil
            if case let .failure(error) = result {
                exportErrorMessage = error.localizedDescription
                showsExportError = true
            }
        }
        .alert(
            L10n.string("insights.export.error.title"),
            isPresented: $showsExportError
        ) {
            Button(L10n.string("common.ok"), role: .cancel) {}
        } message: {
            Text(exportErrorMessage)
        }
        .confirmationDialog(
            L10n.string("insights.delete.title"),
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            if state.permitsLegacyHistoryManagement {
                Button(L10n.string("insights.delete.confirm"), role: .destructive) {
                    send(.deleteHistory)
                }
            }
            Button(L10n.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.string("insights.delete.legacy_message"))
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    private var header: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("insights.title"))
                    .font(.largeTitle.weight(.light))
                Text(L10n.string("insights.subtitle"))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showsDefinitions = true
            } label: {
                Label(
                    L10n.string("insights.definitions"),
                    systemImage: "info.circle"
                )
            }
            .accessibilityIdentifier(AccessibilityID.insightsDefinitions)

            Button {
                showsExportPreview = true
            } label: {
                Label(
                    L10n.string("insights.export"),
                    systemImage: "square.and.arrow.up"
                )
            }
            .disabled(state.exportedWorkdayCount == 0)
            .accessibilityIdentifier(AccessibilityID.insightsExport)

            if state.permitsLegacyHistoryManagement {
                legacyHistoryMenu
            } else {
                Text("History controls are in Settings → Data & History")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
    }

    private var legacyHistoryMenu: some View {
        Menu {
            Section(L10n.string("insights.retention")) {
                ForEach(HistoryRetentionPolicy.allCases, id: \.self) { policy in
                    Button {
                        send(.setHistoryRetention(policy))
                    } label: {
                        if policy == state.retentionPolicy {
                            Label(retentionTitle(policy), systemImage: "checkmark")
                        } else {
                            Text(retentionTitle(policy))
                        }
                    }
                    .accessibilityIdentifier(AccessibilityID.insightsRetentionOption(policy))
                }
            }
            Divider()
            Button(L10n.string("insights.delete.action"), role: .destructive) {
                showsDeleteConfirmation = true
            }
            .accessibilityIdentifier(AccessibilityID.insightsDelete)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(L10n.string("insights.more_actions"))
        .accessibilityIdentifier(AccessibilityID.insightsRetention)
    }

    private var observedLegend: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.string("insights.observed_partition"))
                .font(.headline)
            Text(L10n.string("insights.observed_partition.help"))
                .font(.caption)
                .foregroundStyle(.secondary)

            LazyVGrid(
                columns: [
                    GridItem(.adaptive(minimum: 150), alignment: .leading),
                ],
                alignment: .leading,
                spacing: 8
            ) {
                ForEach(PresenceBucket.allCases, id: \.self) { bucket in
                    Label(
                        bucketTitle(bucket),
                        systemImage: bucketSymbol(bucket)
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var exportPreview: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L10n.string("insights.export.preview.title"))
                .font(.title2)
            Text(L10n.format(
                "insights.export.preview.count",
                arguments: [state.exportedWorkdayCount]
            ))
            .foregroundStyle(.secondary)

            GroupBox(L10n.string("insights.export.preview.includes")) {
                VStack(alignment: .leading, spacing: 8) {
                    exportCategory("insights.export.category.windows")
                    exportCategory("insights.export.category.observed")
                    exportCategory("insights.export.category.intent")
                    exportCategory("insights.export.category.outcomes")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Label(
                L10n.string("insights.export.preview.destination"),
                systemImage: "folder"
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                Button(L10n.string("common.cancel")) {
                    showsExportPreview = false
                }
                Spacer()
                Button(L10n.string("insights.export.choose")) {
                    exportAfterPreviewDismissal = true
                    showsExportPreview = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private func prepareExportAfterPreviewDismissal() {
        guard exportAfterPreviewDismissal else {
            return
        }
        exportAfterPreviewDismissal = false
        exportDocument = HistoryCSVDocument(csv: makeCSV())
        Task { @MainActor in
            await Task.yield()
            showsExporter = true
        }
    }

    private func exportCategory(_ key: String) -> some View {
        Label(L10n.string(key), systemImage: "checkmark")
            .font(.callout)
    }
}

struct InsightDefinitionsView: View {
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(L10n.string("insights.definitions.title"))
                    .font(.title2)
                Spacer()
                Button(L10n.string("common.done"), action: dismiss)
            }

            definition(
                title: L10n.string("timeline.active_use"),
                body: L10n.string("insights.definition.active")
            )
            definition(
                title: L10n.string("timeline.break_screen"),
                body: L10n.string("insights.definition.break")
            )
            definition(
                title: L10n.string("timeline.away"),
                body: L10n.string("insights.definition.away")
            )
            definition(
                title: L10n.string("timeline.unknown"),
                body: L10n.string("insights.definition.unknown")
            )
            definition(
                title: L10n.string("insights.intent_overlays"),
                body: L10n.string("insights.definition.overlays")
            )
        }
        .padding(24)
        .frame(width: 520)
    }

    private func definition(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.headline)
            Text(body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct HistoryTrendView: View {
    let days: [HistoryDayViewState]
    let medianFocusIntervalDuration: TimeInterval?
    let timeZoneIdentifier: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.string("insights.trend.title"))
                .font(.headline)
            Text(L10n.string("insights.trend.help"))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let medianFocusIntervalDuration {
                Text(L10n.format(
                    "insights.trend.median_focus",
                    arguments: [
                        L10n.compactDuration(
                            seconds: medianFocusIntervalDuration
                        ),
                    ]
                ))
                .font(.caption.weight(.medium))
            }

            HStack(alignment: .bottom, spacing: 12) {
                ForEach(days) { day in
                    VStack(spacing: 6) {
                        HStack(alignment: .bottom, spacing: 3) {
                            trendBar(
                                duration: day.activeUseDuration,
                                color: DaylightColor.rest(
                                    colorScheme: colorScheme,
                                    contrast: contrast
                                ),
                                dash: []
                            )
                            trendBar(
                                duration: day.awayDuration,
                                color: .secondary,
                                dash: [3, 2]
                            )
                            trendBar(
                                duration: day.unknownDuration,
                                color: .primary,
                                dash: [1, 2]
                            )
                        }
                        .frame(maxWidth: .infinity, minHeight: 70)

                        Text(shortWeekday(day.localDate))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(longDay(day.localDate))
                    .accessibilityValue(L10n.format(
                        "insights.trend.accessibility",
                        arguments: [
                            L10n.compactDuration(
                                seconds: day.activeUseDuration
                            ),
                            L10n.compactDuration(
                                seconds: day.awayDuration
                            ),
                            L10n.compactDuration(
                                seconds: day.unknownDuration
                            ),
                        ]
                    ))
                }
            }
            .frame(height: 92)

            HStack(spacing: 18) {
                Label(
                    L10n.string("timeline.active_use"),
                    systemImage: "rectangle.fill"
                )
                Label(
                    L10n.string("timeline.away"),
                    systemImage: "rectangle.split.2x1"
                )
                Label(
                    L10n.string("timeline.unknown"),
                    systemImage: "questionmark.square"
                )
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .background(
            .primary.opacity(0.025),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private func trendBar(
        duration: TimeInterval,
        color: Color,
        dash: [CGFloat]
    ) -> some View {
        let fraction = maxDuration > 0
            ? duration / maxDuration
            : 0
        let height: CGFloat = duration > 0
            ? max(2, CGFloat(70 * fraction))
            : 1
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(color.opacity(duration > 0 ? 0.72 : 0.08))
            .overlay {
                if !dash.isEmpty {
                    RoundedRectangle(
                        cornerRadius: 3,
                        style: .continuous
                    )
                    .stroke(
                        color.opacity(0.75),
                        style: StrokeStyle(
                            lineWidth: 1,
                            dash: dash
                        )
                    )
                }
            }
            .frame(width: 14, height: height)
    }

    private var maxDuration: TimeInterval {
        days.map {
            max(
                $0.activeUseDuration,
                max($0.awayDuration, $0.unknownDuration)
            )
        }.max() ?? 0
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }

    private func shortWeekday(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(
            identifier: timeZoneIdentifier
        )
        formatter.dateFormat = "EEEEE"
        return formatter.string(from: date)
    }

    private func longDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(
            identifier: timeZoneIdentifier
        )
        formatter.dateStyle = .full
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}

private struct HistoryDayCard: View {
    let day: HistoryDayViewState
    let isToday: Bool
    let timeZoneIdentifier: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(dayTitle)
                    .font(.title3.weight(.semibold))
                Text(day.localDayKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if day.availability == .recorded {
                    Text(L10n.compactDuration(
                        seconds: day.trackedDuration
                    ))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }

            switch day.availability {
            case .noWorkWindow:
                unavailableRow(
                    icon: "calendar.badge.minus",
                    key: "insights.no_work_window"
                )
            case .noRecordedData:
                unavailableRow(
                    icon: "clock.badge.questionmark",
                    key: "insights.no_recorded_data"
                )
            case .recorded:
                if let scheduled = day.scheduledRecord {
                    scheduledContent(scheduled)
                } else {
                    recordedContent
                }
            }
        }
        .padding(18)
        .background(
            .primary.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var recordedContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(day.insights) { insight in
                HistoryWorkdayTimeline(
                    insight: insight,
                    timeZoneIdentifier: timeZoneIdentifier
                )
            }

            LazyVGrid(
                columns: [
                    GridItem(.adaptive(minimum: 130), alignment: .leading),
                ],
                alignment: .leading,
                spacing: 8
            ) {
                total(
                    "timeline.active_use",
                    day.activeUseDuration,
                    symbol: "circle.fill"
                )
                total(
                    "timeline.break_screen",
                    day.breakScreenVisibleDuration,
                    symbol: "line.3.horizontal"
                )
                total(
                    "timeline.away",
                    day.awayDuration,
                    symbol: "moon.zzz"
                )
                total(
                    "timeline.unknown",
                    day.unknownDuration,
                    symbol: "questionmark"
                )
            }

            Divider()

            Text(L10n.string("insights.intent_overlays"))
                .font(.caption.weight(.semibold))
            Text(L10n.string("insights.intent_overlays.help"))
                .font(.caption2)
                .foregroundStyle(.secondary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 22) {
                    focusOverlay
                    restOverlay
                }
                VStack(alignment: .leading, spacing: 12) {
                    focusOverlay
                    restOverlay
                }
            }

            HStack(spacing: 18) {
                count("insights.breaks.completed", day.completedBreakCount)
                count("insights.breaks.snoozed", day.snoozedBreakCount)
                count("insights.breaks.skipped", day.skippedBreakCount)
                count("insights.breaks.extended", day.extendedBreakCount)
                Spacer()
                if let median = day.medianFocusIntervalDuration {
                    metric(
                        "insights.median_focus",
                        L10n.compactDuration(seconds: median)
                    )
                }
                metric(
                    "insights.longest_active",
                    L10n.compactDuration(
                        seconds: day.longestActiveUseDuration
                    )
                )
            }
        }
    }

    /// A day scheduled breaks ran: the actual time its runs recorded.
    private func scheduledContent(
        _ record: ScheduledHistoryDayViewState
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.string("insights.scheduled.title"))
                .font(.caption.weight(.semibold))
            Text(L10n.string("insights.scheduled.help"))
                .font(.caption2)
                .foregroundStyle(.secondary)

            LazyVGrid(
                columns: [
                    GridItem(.adaptive(minimum: 130), alignment: .leading),
                ],
                alignment: .leading,
                spacing: 8
            ) {
                total("insights.scheduled.focus", record.focusDuration, symbol: "circle.fill")
                total("insights.scheduled.rest", record.restDuration, symbol: "leaf")
                total("insights.scheduled.idle", record.idleDuration, symbol: "pause.circle")
                if record.remindersPausedDuration > 0 {
                    total("insights.scheduled.reminders_paused", record.remindersPausedDuration, symbol: "bell.slash")
                }
                total("insights.scheduled.away", record.awayDuration, symbol: "moon.zzz")
                total("insights.scheduled.unavailable", record.unavailableDuration, symbol: "slash.circle")
                total("insights.scheduled.unknown", record.unknownDuration, symbol: "questionmark")
            }

            if record.isIncomplete {
                Label(L10n.string("insights.scheduled.incomplete"), systemImage: "exclamationmark.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var focusOverlay: some View {
        overlayGroup(
            titleKey: "insights.focus_split",
            values: [
                ("insights.overlay.active", day.plannedFocusActiveDuration),
                ("insights.overlay.away", day.plannedFocusAwayDuration),
            ]
        )
    }

    private var restOverlay: some View {
        overlayGroup(
            titleKey: "insights.rest_split",
            values: [
                (
                    "insights.overlay.presented",
                    day.plannedRestPresentedDuration
                ),
                (
                    "insights.overlay.active_without_presentation",
                    day.plannedRestActiveDuration
                ),
                (
                    "insights.overlay.away_overlap",
                    day.plannedRestAwayDuration
                ),
            ]
        )
    }

    private func overlayGroup(
        titleKey: String,
        values: [(String, TimeInterval)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.string(titleKey))
                .font(.caption.weight(.medium))
            ForEach(Array(values.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 5) {
                    Text(L10n.string(item.0))
                    Text(L10n.compactDuration(seconds: item.1))
                        .monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func unavailableRow(icon: String, key: String) -> some View {
        Label(L10n.string(key), systemImage: icon)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
    }

    private func total(
        _ key: String,
        _ duration: TimeInterval,
        symbol: String
    ) -> some View {
        Label {
            Text(
                "\(L10n.string(key)) \(L10n.compactDuration(seconds: duration))"
            )
            .monospacedDigit()
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(
                    DaylightColor.rest(
                        colorScheme: colorScheme,
                        contrast: contrast
                    )
                )
        }
        .font(.caption)
    }

    private func count(_ key: String, _ value: Int) -> some View {
        metric(key, value.formatted())
    }

    private func metric(_ key: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.string(key))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
    }

    private var dayTitle: String {
        if isToday {
            return L10n.string("today.title")
        }
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(identifier: timeZoneIdentifier)
        formatter.dateFormat = "EEEE"
        return formatter.string(from: day.localDate)
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }
}

private struct HistoryWorkdayTimeline: View {
    let insight: WorkdayInsight
    let timeZoneIdentifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(time(insight.workdayInstance.startAt))
                Spacer()
                Text(time(insight.observationBoundary))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.primary.opacity(0.04))
                    ForEach(insight.baseSegments) { segment in
                        let frame = normalizedFrame(segment)
                        HistoryBucketSegment(bucket: segment.bucket)
                            .frame(
                                width: max(2, proxy.size.width * frame.width),
                                height: 24
                            )
                            .offset(x: proxy.size.width * frame.start)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(bucketTitle(segment.bucket))
                            .accessibilityValue(
                                L10n.compactDuration(
                                    seconds: segment.duration
                                )
                            )
                    }
                }
            }
            .frame(height: 24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("timeline.observed"))
    }

    private func normalizedFrame(
        _ segment: HistoryBaseSegment
    ) -> TimelineFrame {
        let duration = insight.trackedDuration
        guard duration > 0 else {
            return TimelineFrame(start: 0, width: 0)
        }
        return TimelineFrame(
            start: segment.startAt.timeIntervalSince(
                insight.workdayInstance.startAt
            ) / duration,
            width: segment.duration / duration
        )
    }

    private func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(identifier: timeZoneIdentifier)
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}

private struct HistoryBucketSegment: View {
    let bucket: PresenceBucket

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    var body: some View {
        Rectangle()
            .fill(fill)
            .overlay {
                Rectangle()
                    .stroke(
                        .primary.opacity(strokeOpacity),
                        style: StrokeStyle(
                            lineWidth: 1,
                            dash: dash
                        )
                    )
            }
            .accessibilityHidden(true)
    }

    private var fill: Color {
        switch bucket {
        case .activeUse:
            DaylightColor.rest(
                colorScheme: colorScheme,
                contrast: effectiveContrast
            ).opacity(0.72)
        case .breakScreenVisible:
            DaylightColor.apricot.opacity(0.76)
        case .away:
            .secondary.opacity(0.34)
        case .unknown:
            .primary.opacity(0.10)
        }
    }

    private var dash: [CGFloat] {
        switch bucket {
        case .activeUse:
            []
        case .breakScreenVisible:
            [8, 2]
        case .away:
            [4, 3]
        case .unknown:
            [1, 2]
        }
    }

    private var strokeOpacity: Double {
        bucket == .activeUse ? 0 : 0.55
    }

    private var effectiveContrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? contrast
    }
}

private struct HistoryCSVDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]

    let csv: String

    init(csv: String) {
        self.csv = csv
    }

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        csv = String(decoding: data, as: UTF8.self)
    }

    func fileWrapper(
        configuration: WriteConfiguration
    ) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(csv.utf8))
    }
}

private func bucketTitle(_ bucket: PresenceBucket) -> String {
    switch bucket {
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

private func bucketSymbol(_ bucket: PresenceBucket) -> String {
    switch bucket {
    case .activeUse:
        "circle.fill"
    case .breakScreenVisible:
        "line.3.horizontal"
    case .away:
        "moon.zzz"
    case .unknown:
        "questionmark"
    }
}

private func retentionTitle(
    _ policy: HistoryRetentionPolicy
) -> String {
    switch policy {
    case .thirtyDays:
        L10n.string("insights.retention.30_days")
    case .ninetyDays:
        L10n.string("insights.retention.90_days")
    case .oneYear:
        L10n.string("insights.retention.one_year")
    case .forever:
        L10n.string("insights.retention.forever")
    }
}
