import SwiftUI

import GentleLoopCore
import GentleLoopDesign

public struct SchedulePreviewView: View {
    @State private var state: SchedulePreviewState

    @Environment(\.colorScheme) private var colorScheme

    public init(state: SchedulePreviewState) {
        _state = State(initialValue: state)
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            HStack(spacing: 0) {
                SchedulePreviewTimeline(
                    days: $state.days,
                    blocks: state.blocks,
                    selectedBlockID: state.selectedBlockID,
                    createDraft: { weekday, minute in
                        state.createDraft(on: weekday, at: minute)
                    },
                    selectBlock: { id in
                        state.selectBlock(id: id)
                    }
                )

                Divider()

                editor
                    .frame(width: 300)
            }
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityIdentifier(AccessibilityID.schedulePreviewRoot)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(L10n.string("schedule.title"))
                        .font(.largeTitle.weight(.light))

                    Text(L10n.string("schedule.preview.badge"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            .quaternary.opacity(0.7),
                            in: Capsule()
                        )
                }

                Text(weekSubtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Label(
                L10n.string("schedule.preview.hint"),
                systemImage: "plus.rectangle.on.rectangle"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
    }

    @ViewBuilder
    private var editor: some View {
        if let block = selectedBlockBinding {
            SchedulePreviewBlockEditor(
                block: block,
                delete: {
                    state.deleteSelectedBlock()
                }
            )
        } else {
            VStack(spacing: 14) {
                ContentUnavailableView(
                    L10n.string("schedule.preview.editor.empty.title"),
                    systemImage: "rectangle.dashed",
                    description: Text(
                        L10n.string(
                            "schedule.preview.editor.empty.description"
                        )
                    )
                )

                previewDisclaimer
            }
            .padding(24)
        }
    }

    private var selectedBlockBinding: Binding<SchedulePreviewBlock>? {
        guard let selected = state.selectedBlock else {
            return nil
        }
        return Binding(
            get: {
                state.blocks.first { $0.id == selected.id } ?? selected
            },
            set: { updated in
                guard let index = state.blocks.firstIndex(where: {
                    $0.id == selected.id
                }) else {
                    return
                }
                state.blocks[index] = updated
            }
        )
    }

    private var weekSubtitle: String {
        guard let first = state.days.first, let last = state.days.last else {
            return L10n.string("schedule.preview.next_week")
        }
        return L10n.format(
            "schedule.preview.week_range",
            arguments: [
                previewDateLabel(first.date),
                previewDateLabel(last.date),
            ]
        )
    }
}

private struct SchedulePreviewTimeline: View {
    @Binding var days: [SchedulePreviewDay]

    let blocks: [SchedulePreviewBlock]
    let selectedBlockID: UUID?
    let createDraft: (Weekday, Int) -> Void
    let selectBlock: (UUID) -> Void

    private let dayWidth: CGFloat = 106
    private let timeWidth: CGFloat = 68
    private let slotHeight: CGFloat = 14

    private var gridHeight: CGFloat {
        CGFloat(SchedulePreviewAxis.slots.count) * slotHeight
    }

    var body: some View {
        ScrollView(.horizontal) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Color.clear
                        .frame(width: timeWidth, height: 78)

                    ForEach($days) { $day in
                        SchedulePreviewDayHeader(day: $day)
                            .frame(width: dayWidth, height: 78)
                    }
                }

                Divider()

                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: 0) {
                        SchedulePreviewTimeAxis(
                            width: timeWidth,
                            height: gridHeight,
                            slotHeight: slotHeight
                        )

                        ForEach(days) { day in
                            SchedulePreviewDayColumn(
                                day: day,
                                blocks: blocks.filter {
                                    $0.weekday == day.weekday
                                },
                                selectedBlockID: selectedBlockID,
                                width: dayWidth,
                                height: gridHeight,
                                slotHeight: slotHeight,
                                createDraft: { minute in
                                    createDraft(day.weekday, minute)
                                },
                                selectBlock: selectBlock
                            )
                        }
                    }
                }
            }
            .frame(
                minWidth: timeWidth + dayWidth * CGFloat(days.count)
            )
        }
    }
}

private struct SchedulePreviewDayHeader: View {
    @Binding var day: SchedulePreviewDay
    @State private var showsWorkdayEditor = false

    var body: some View {
        VStack(spacing: 7) {
            VStack(spacing: 1) {
                Text(previewWeekdayName(day.weekday))
                    .font(.headline)
                Text(previewDateLabel(day.date))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                showsWorkdayEditor.toggle()
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(day.workday.enabled ? Color.green : .secondary)
                        .frame(width: 6, height: 6)
                    Text(workdayLabel)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showsWorkdayEditor) {
                workdayEditor
            }
        }
        .padding(.horizontal, 4)
        .accessibilityIdentifier(
            AccessibilityID.schedulePreviewWorkday(day.weekday)
        )
    }

    private var workdayLabel: String {
        guard day.workday.enabled else {
            return L10n.string("schedule.preview.off")
        }
        return previewCompactTimeRange(
            start: day.workday.startMinute,
            end: day.workday.endMinute
        )
    }

    private var workdayEditor: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(previewWeekdayName(day.weekday))
                    .font(.headline)
                Text(L10n.string("schedule.preview.workday.repeats"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(
                L10n.string("schedule.enabled"),
                isOn: $day.workday.enabled
            )
            .toggleStyle(.switch)

            Grid(alignment: .leading, horizontalSpacing: 12) {
                GridRow {
                    Text(L10n.string("schedule.start"))
                        .foregroundStyle(.secondary)
                    workdayTimePicker(
                        selection: $day.workday.startMinute
                    )
                }
                GridRow {
                    Text(L10n.string("schedule.end"))
                        .foregroundStyle(.secondary)
                    workdayTimePicker(
                        selection: $day.workday.endMinute
                    )
                }
            }
            .disabled(!day.workday.enabled)
        }
        .padding(18)
        .frame(width: 250)
    }

    private func workdayTimePicker(
        selection: Binding<Int>
    ) -> some View {
        Picker("", selection: selection) {
            ForEach(
                ScheduleTimeOption.options(
                    including: selection.wrappedValue
                ),
                id: \.self
            ) { minute in
                Text(ScheduleTimeOption.label(for: minute))
                    .tag(minute)
            }
        }
        .labelsHidden()
        .frame(width: 115)
    }
}

private struct SchedulePreviewTimeAxis: View {
    let width: CGFloat
    let height: CGFloat
    let slotHeight: CGFloat

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear

            ForEach(SchedulePreviewAxis.hours, id: \.self) { hour in
                Text(ScheduleTimeOption.label(for: hour * 60))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.trailing, 8)
                    .offset(
                        y: CGFloat(hour - SchedulePreviewAxis.startHour)
                            * slotHeight * 4 - 6
                    )
            }
        }
        .frame(width: width, height: height, alignment: .topTrailing)
    }
}

private struct SchedulePreviewDayColumn: View {
    let day: SchedulePreviewDay
    let blocks: [SchedulePreviewBlock]
    let selectedBlockID: UUID?
    let width: CGFloat
    let height: CGFloat
    let slotHeight: CGFloat
    let createDraft: (Int) -> Void
    let selectBlock: (UUID) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(nsColor: .controlBackgroundColor)
                .opacity(day.workday.enabled ? 0.34 : 0.16)

            ForEach(SchedulePreviewAxis.slots, id: \.self) { minute in
                Button {
                    createDraft(minute)
                } label: {
                    Rectangle()
                        .fill(slotFill(at: minute))
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(.separator.opacity(
                                    minute.isMultiple(of: 60)
                                        ? 0.55
                                        : 0.22
                                ))
                                .frame(height: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .disabled(!isBlankAvailable(at: minute))
                .frame(width: width, height: slotHeight)
                .offset(y: yOffset(for: minute))
                .accessibilityIdentifier(
                    AccessibilityID.schedulePreviewSlot(
                        day.weekday,
                        minute: minute
                    )
                )
            }

            ForEach(blocks) { block in
                SchedulePreviewBlockCard(
                    block: block,
                    isSelected: selectedBlockID == block.id,
                    width: width - 6,
                    height: blockHeight(block),
                    select: {
                        selectBlock(block.id)
                    }
                )
                .offset(
                    x: 3,
                    y: yOffset(for: block.startMinute) + 2
                )
            }

            Rectangle()
                .fill(.separator.opacity(0.5))
                .frame(width: 0.5)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipped()
    }

    private func slotFill(at minute: Int) -> Color {
        day.workday.contains(
            startMinute: minute,
            endMinute: minute + 15
        )
            ? Color.accentColor.opacity(0.035)
            : Color.secondary.opacity(0.025)
    }

    private func isBlankAvailable(at minute: Int) -> Bool {
        day.workday.contains(
            startMinute: minute,
            endMinute: minute + 30
        ) && blocks.allSatisfy { block in
            minute < block.startMinute || minute >= block.endMinute
        }
    }

    private func yOffset(for minute: Int) -> CGFloat {
        CGFloat(minute - SchedulePreviewAxis.startMinute)
            / 15 * slotHeight
    }

    private func blockHeight(_ block: SchedulePreviewBlock) -> CGFloat {
        max(
            24,
            CGFloat(block.endMinute - block.startMinute)
                / 15 * slotHeight - 4
        )
    }
}

private struct SchedulePreviewBlockCard: View {
    let block: SchedulePreviewBlock
    let isSelected: Bool
    let width: CGFloat
    let height: CGFloat
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)

                if height >= 38 {
                    Text(timeRange)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 7)
            .frame(
                width: width,
                height: height,
                alignment: .leading
            )
            .background(fill, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(
                        stroke,
                        style: StrokeStyle(
                            lineWidth: isSelected ? 2 : 1,
                            dash: block.kind == nil ? [4, 3] : []
                        )
                    )
            }
        }
        .buttonStyle(.plain)
    }

    private var title: String {
        switch block.kind {
        case .focus:
            L10n.string("settings.focus")
        case .rest:
            L10n.string("schedule.rest")
        case nil:
            L10n.string("schedule.preview.block.draft")
        }
    }

    private var timeRange: String {
        previewCompactTimeRange(
            start: block.startMinute,
            end: block.endMinute
        )
    }

    private var fill: Color {
        switch block.kind {
        case .focus:
            Color.accentColor.opacity(0.2)
        case .rest:
            Color.green.opacity(0.18)
        case nil:
            Color.secondary.opacity(0.1)
        }
    }

    private var stroke: Color {
        if isSelected {
            return .accentColor
        }
        return block.kind == nil
            ? .secondary.opacity(0.55)
            : Color(nsColor: .separatorColor).opacity(0.75)
    }
}

private struct SchedulePreviewBlockEditor: View {
    @Binding var block: SchedulePreviewBlock
    let delete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(editorTitle)
                    .font(.title2.weight(.semibold))
                Text(previewWeekdayName(block.weekday))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("schedule.type")
                Picker(
                    L10n.string("schedule.type"),
                    selection: $block.kind
                ) {
                    Text(L10n.string("schedule.preview.type.choose"))
                        .tag(nil as SchedulePreviewBlockKind?)
                    Text(L10n.string("settings.focus"))
                        .tag(SchedulePreviewBlockKind?.some(.focus))
                    Text(L10n.string("schedule.rest"))
                        .tag(SchedulePreviewBlockKind?.some(.rest))
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            Grid(
                alignment: .leading,
                horizontalSpacing: 12,
                verticalSpacing: 12
            ) {
                GridRow {
                    fieldLabel("schedule.start")
                    timePicker(selection: $block.startMinute)
                }
                GridRow {
                    fieldLabel("schedule.end")
                    timePicker(selection: $block.endMinute)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("schedule.preview.start_behavior")
                Picker(
                    L10n.string("schedule.policy"),
                    selection: $block.policy
                ) {
                    Text(L10n.string("schedule.policy.notify"))
                        .tag(SchedulePreviewStartPolicy.askFirst)
                    Text(L10n.string("schedule.policy.auto_start"))
                        .tag(SchedulePreviewStartPolicy.automatic)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            HStack {
                fieldLabel("schedule.grace")
                Spacer()
                Picker(
                    L10n.string("schedule.grace"),
                    selection: $block.graceMinutes
                ) {
                    ForEach([0, 5, 10, 15, 30], id: \.self) { minute in
                        Text(L10n.abbreviatedMinutes(minute))
                            .tag(minute)
                    }
                }
                .labelsHidden()
                .frame(width: 100)
            }

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("schedule.preview.note")
                TextField(
                    L10n.string("schedule.preview.note.placeholder"),
                    text: $block.note,
                    axis: .vertical
                )
                .lineLimit(3...5)
                .textFieldStyle(.roundedBorder)
            }

            Divider()

            Button(
                L10n.string("schedule.delete"),
                systemImage: "trash",
                role: .destructive,
                action: delete
            )

            Spacer(minLength: 12)

            previewDisclaimer
        }
        .padding(22)
        .accessibilityIdentifier(AccessibilityID.schedulePreviewEditor)
    }

    private var editorTitle: String {
        block.kind == nil
            ? L10n.string("schedule.preview.editor.new")
            : L10n.string("schedule.preview.editor.edit")
    }

    private func fieldLabel(_ key: String) -> some View {
        Text(L10n.string(key))
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
    }

    private func timePicker(selection: Binding<Int>) -> some View {
        Picker("", selection: selection) {
            ForEach(
                ScheduleTimeOption.options(
                    including: selection.wrappedValue
                ),
                id: \.self
            ) { minute in
                Text(ScheduleTimeOption.label(for: minute))
                    .tag(minute)
            }
        }
        .labelsHidden()
        .frame(width: 120)
    }
}

private var previewDisclaimer: some View {
    Label(
        L10n.string("schedule.preview.reset"),
        systemImage: "arrow.counterclockwise"
    )
    .font(.caption)
    .foregroundStyle(.tertiary)
}

private enum SchedulePreviewAxis {
    static let startHour = 8
    static let endHour = 21
    static let startMinute = startHour * 60
    static let slots = Array(
        stride(from: startMinute, to: endHour * 60, by: 15)
    )
    static let hours = Array(startHour...endHour)
}

private func previewWeekdayName(_ weekday: Weekday) -> String {
    Calendar.autoupdatingCurrent.weekdaySymbols[weekday.rawValue - 1]
}

private func previewDateLabel(_ date: Date) -> String {
    date.formatted(.dateTime.month(.abbreviated).day())
}

private func previewCompactTimeRange(start: Int, end: Int) -> String {
    "\(previewCompactTimeLabel(start))–\(previewCompactTimeLabel(end))"
}

private func previewCompactTimeLabel(_ minute: Int) -> String {
    let label = ScheduleTimeOption.label(for: minute)
    guard minute.isMultiple(of: 60) else {
        return label
    }
    return label.replacingOccurrences(of: ":00", with: "")
}
