import Foundation
import SwiftUI

import GentleLoopCore
import GentleLoopDesign

/// The production M2 Schedule route. It preserves the M1 Weekly calendar while
/// each column reads and writes its own selected local-day plan solely through
/// `PlanCommandService`.
public struct SelectedDayScheduleView: View {
    private enum ScheduleFocus: Hashable {
        case empty(SelectedDayPlanDate, Int)
        case block(UUID)
        case type, start, end, note, save, cancel
    }
    let service: PlanCommandService?
    let selectedDayReminder: SelectedDayPlanReminderCoordinator?
    let configuration: GentleLoopConfiguration
    let timeZone: String
    let saveConfiguration:
        @MainActor (GentleLoopConfiguration) async throws -> Void
    let reloadConfiguration: @MainActor () async throws -> Void
    let onUnresolvedEditChange: (Bool) -> Void
    let exitAttempt: Int
    #if DEBUG
    private var deletionUndoForTesting:
        (receipt: SelectedDayPlanDeletionReceipt, day: SelectedDayPlanDate)?
    #endif

    @State private var selectedDate: Date
    @State private var savedPlans = SelectedDaySchedulePlans()
    @State private var weekRefreshFailed = false
    @State private var weeklyViewport = SelectedDayScheduleViewport()
    @State private var verticalPosition = ScrollPosition(y: 0)
    private var plan: SelectedDayPlan? { savedPlans.selectedPlan }
    private var weeklyPlans: [SelectedDayPlanDate: SelectedDayPlan] { savedPlans.weeklyPlans }
    @State private var draft: SelectedDayPlanEditorState.Draft?
    @State private var draftStartText = ""
    @State private var draftEndText = ""
    @State private var draftOriginalBlock: SelectedDayPlanBlock?
    @State private var pendingDeletion: SelectedDayPlanBlock?
    @State private var pendingDeletionConflict = false
    @State private var pendingRestoration: SelectedDayPlanDeletionReceipt?
    @State private var restorationConflictID: UUID?
    @State private var undoBlock: SelectedDayPlanBlock?
    @State private var undoReceipt: SelectedDayPlanDeletionReceipt?
    @State private var undoDay: SelectedDayPlanDate?
    @State private var error: String?
    @State private var workdayError: String?
    @State private var planEditConflict = false
    @State private var workdayDraft: GentleLoopConfigurationDraft
    @State private var isSavingWorkday = false
    @State private var showsWorkdaySettings = false
    @FocusState private var keyboardFocus: ScheduleFocus?

    public init(
        service: PlanCommandService?,
        selectedDayReminder: SelectedDayPlanReminderCoordinator? = nil,
        configuration: GentleLoopConfiguration,
        timeZone: String,
        saveConfiguration:
            @escaping @MainActor (GentleLoopConfiguration) async throws -> Void,
        reloadConfiguration: @escaping @MainActor () async throws -> Void = {},
        initialDate: Date = Date(),
        onUnresolvedEditChange: @escaping (Bool) -> Void = { _ in },
        exitAttempt: Int = 0
    ) {
        self.service = service
        self.selectedDayReminder = selectedDayReminder
        self.configuration = configuration
        self.timeZone = timeZone
        self.saveConfiguration = saveConfiguration
        self.reloadConfiguration = reloadConfiguration
        self.onUnresolvedEditChange = onUnresolvedEditChange
        self.exitAttempt = exitAttempt
        #if DEBUG
        deletionUndoForTesting = nil
        #endif
        _selectedDate = State(initialValue: initialDate)
        _workdayDraft = State(
            initialValue: GentleLoopConfigurationDraft(configuration)
        )
    }

    #if DEBUG
    init(
        service: PlanCommandService?,
        configuration: GentleLoopConfiguration,
        timeZone: String,
        saveConfiguration:
            @escaping @MainActor (GentleLoopConfiguration) async throws -> Void,
        reloadConfiguration: @escaping @MainActor () async throws -> Void,
        initialDate: Date,
        deletionUndoReceipt: SelectedDayPlanDeletionReceipt?,
        deletionUndoDay: SelectedDayPlanDate?
    ) {
        self.init(
            service: service,
            configuration: configuration,
            timeZone: timeZone,
            saveConfiguration: saveConfiguration,
            reloadConfiguration: reloadConfiguration,
            initialDate: initialDate
        )
        if let deletionUndoReceipt, let deletionUndoDay {
            deletionUndoForTesting = (deletionUndoReceipt, deletionUndoDay)
        }
    }
    #endif

    public var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                header
                Divider()
                weeklyCanvas
                if weekRefreshFailed {
                    Text("Could not refresh the saved week. Retrying…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let error {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityLabel(error)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                reminderExecutionStatus
                workdaySettingsEntry
                Divider()
                inspector
            }
            .frame(width: 320, alignment: .topLeading)
            .padding(20)
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.scheduleRoot)
        .task(id: timeZone) {
            load()
            await observeVisibleWeek()
        }
        .onChange(of: configuration) { _, updated in
            workdayDraft = GentleLoopConfigurationDraft(updated)
        }
        .onChange(of: hasUnresolvedEdit) { _, unresolved in
            onUnresolvedEditChange(unresolved)
        }
        .onAppear {
            onUnresolvedEditChange(hasUnresolvedEdit)
        }
        .onChange(of: exitAttempt) { _, _ in
            guard hasUnresolvedEdit else { return }
            error = "Save or Cancel this Schedule change before leaving Schedule."
        }
        .sheet(isPresented: $showsWorkdaySettings) {
            workdaySettings
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("schedule.title"))
                    .font(.largeTitle.weight(.light))
                Text(weekRangeLabel)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var workdaySettingsEntry: some View {
        Button("Workday Settings") {
            guard resolveDraftBeforeSelectionChange() else { return }
            workdayDraft = GentleLoopConfigurationDraft(configuration)
            workdayError = nil
            showsWorkdaySettings = true
        }
        .accessibilityHint("Opens separate weekly Workday settings")
    }

    @ViewBuilder
    private var reminderExecutionStatus: some View {
        if let selectedDayReminder,
           selectedDayReminder.transitionStatus == .pending
                || selectedDayReminder.transitionStatus
                    == .pendingAfterFinalReminder
                || selectedDayReminder.transitionStatus == .continuedByUser
        {
            let execution = selectedDayReminder.dailyExecutionSchedule
            VStack(alignment: .leading, spacing: 5) {
                Text("Today's execution")
                    .font(.headline)
                Text(reminderExecutionDescription(execution))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Temporary runtime state — saved plan unchanged")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Today's temporary execution schedule. \(reminderExecutionDescription(execution)). Saved plan unchanged."
            )
        }
    }

    private func reminderExecutionDescription(
        _ execution: SelectedDayPlanDailyExecutionSchedule
    ) -> String {
        var details: [String] = []
        if let blank = execution.coveredBlank.first {
            details.append("Current state covers blank time from \(time(blank.startMinute)) to \(time(blank.endMinute))")
        }
        switch execution.restAdjustment {
        case let .shortened(_, startMinute, endMinute):
            details.append("Following Rest is shortened to \(time(startMinute)) to \(time(endMinute))")
        case .skippedForDailyExecution:
            details.append("Following Rest is skipped for today's execution")
        case nil:
            break
        }
        if execution.unabsorbedDelayMinutes > 0 {
            details.append("\(execution.unabsorbedDelayMinutes) minutes remain unresolved without shifting later blocks")
        }
        return details.isEmpty
            ? "Current state remains pending; no planned block was changed"
            : details.joined(separator: ". ")
    }

    private var weeklyCanvas: some View {
        // The edit authority reads the live local clock. Refresh at each
        // minute boundary so the canvas changes from white/editable to
        // grey/read-only without waiting for unrelated view state.
        TimelineView(.periodic(
            from: SelectedDayPlanWeeklyTimeline.nextMinuteBoundary(
                after: Date()
            ),
            by: 60
        )) { timeline in
            weeklyCanvasContent
                .onChange(of: timeline.date) { _, _ in
                    refreshScheduleForClockTick()
                }
        }
    }

    private var weeklyCanvasContent: some View {
        ScrollView(.vertical) {
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: weeklyCalendarHeaderHeight)
                    weeklyTimeAxis
                }
                .frame(width: 54, alignment: .trailing)

                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        weeklyLegendRow
                        HStack(spacing: 0) {
                            ForEach(weekDates, id: \.self) { date in
                                weeklyDayHeader(for: date)
                                    .frame(width: 118, height: 56)
                            }
                        }
                        Divider()
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(weekDates, id: \.self) { date in
                                weeklyDayCanvas(for: date)
                            }
                        }
                    }
                    .frame(width: 118 * CGFloat(weekDates.count), alignment: .leading)
                }
            }
        }
        .scrollPosition($verticalPosition)
        .onScrollGeometryChange(for: SelectedDayScheduleViewport.Geometry.self) { geometry in
            .init(top: geometry.contentOffset.y, height: geometry.contentSize.height,
                  viewportHeight: geometry.containerSize.height)
        } action: { _, geometry in
            if let target = weeklyViewport.update(geometry) { verticalPosition.scrollTo(y: target) }
        }
        .accessibilityLabel("Complete Monday through Sunday Weekly schedule canvas with a sticky left time axis")
    }

    /// Calendar-header content aligned with the Sunday column. It scrolls with
    /// the seven-column grid rather than being embedded in a weekday header.
    private var weeklyLegendRow: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 118 * 6)
            HStack(spacing: 5) {
                legendItem("Focus", color: .blue)
                legendItem("Rest", color: .green)
                legendItem("Draft", color: .gray)
            }
            .font(.caption2)
            .frame(width: 118, alignment: .trailing)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Schedule calendar-header legend above Sunday: Focus, Rest, and untyped draft")
        }
        .frame(height: 20, alignment: .trailing)
    }

    private func weeklyDayHeader(for date: Date) -> some View {
        let workday = workday(for: date)
        let editability = editability(for: date)
        return VStack(spacing: 2) {
            Text(shortWeekdayName(weekday(for: date)))
                .font(.headline)
            Text(date.formatted(.dateTime.month(.abbreviated).day()))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !workday.isEnabled {
                Text("Not working")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else if editability.isPastDay {
                Text("Past — read-only")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            workday.isEnabled && !editability.isPastDay
                ? Color.clear
                : Color.secondary.opacity(0.11)
        )
        .accessibilityLabel(
            !workday.isEnabled
                ? "\(shortWeekdayName(weekday(for: date))), not a working day"
                : editability.isPastDay
                    ? "\(shortWeekdayName(weekday(for: date))), past enabled Workday, read-only"
                    : "\(shortWeekdayName(weekday(for: date))), enabled Workday\(weeklyPlan(for: date).blocks.isEmpty ? ", no planned blocks" : "")"
        )
    }

    private var weeklyTimeAxis: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(Array(stride(from: weeklyStartMinute, to: weeklyEndMinute, by: 60)), id: \.self) { minute in
                Text(time(minute))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(height: weeklyHeight(for: 60), alignment: .topTrailing)
            }
            Text("23:59")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(height: 1, alignment: .bottomTrailing)
        }
        .frame(width: 54)
    }

    private func weeklyDayCanvas(for date: Date) -> some View {
        let currentPlan = weeklyPlan(for: date)
        let currentWorkday = workday(for: date)
        let currentDraft = selectedDay == planDate(for: date) ? draft : nil
        let editability = editability(for: date)
        let creationStarts = weeklyCreationStarts(
            in: currentPlan, workday: currentWorkday,
            editability: editability
        )
        let creationRanges = weeklyCreationRanges(
            starts: creationStarts, workday: currentWorkday,
            editability: editability
        )
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color(nsColor: .controlBackgroundColor))
            ForEach(
                weeklyTimeRanges(
                    workday: currentWorkday, editability: editability,
                    additionalBoundaries: creationStarts
                )
            ) { interval in
                let availability = slotAvailability(
                    at: interval.startMinute, workday: currentWorkday,
                    editability: editability
                )
                let canCreateHere = availability.isEditable
                    && canCreate(
                        in: interval, plan: currentPlan,
                        workday: currentWorkday, editability: editability
                    )
                Rectangle()
                    .fill(
                        canCreateHere
                            ? Color.clear
                            : Color.secondary.opacity(0.11)
                    )
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(.separator.opacity(interval.startMinute.isMultiple(of: 60) ? 0.58 : 0.24))
                            .frame(height: 0.5)
                    }
                    .frame(
                        width: 118,
                        height: max(
                            1, weeklyHeight(
                                for: interval.endMinute - interval.startMinute
                            )
                        )
                    )
                    .offset(y: weeklyYOffset(for: interval.startMinute))
                    .accessibilityHidden(true)
            }
            if currentWorkday.isEnabled {
                ForEach(creationRanges.filter { interval in
                    slotAvailability(
                        at: interval.startMinute, workday: currentWorkday,
                        editability: editability
                    ).isEditable && canCreate(
                        in: interval, plan: currentPlan,
                        workday: currentWorkday, editability: editability
                    )
                }) { interval in
                    Button {
                        create(
                            at: interval.startMinute,
                            endingAt: currentMinutePartialEnd(
                                for: interval, editability: editability
                            ),
                            for: date
                        )
                    } label: {
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(
                        width: 118,
                        height: max(
                            1, weeklyHeight(
                                for: interval.endMinute - interval.startMinute
                            )
                        )
                    )
                    .offset(y: weeklyYOffset(for: interval.startMinute))
                    .focused(
                        $keyboardFocus,
                        equals: .empty(planDate(for: date), interval.startMinute)
                    )
                    .accessibilityLabel(
                        "Empty interval beginning \(time(interval.startMinute)) on \(shortWeekdayName(weekday(for: date)))"
                    )
                    .accessibilityHint(
                        "Creates a temporary Draft"
                    )
                }
                ForEach(currentPlan.blocks.filter {
                    $0.id != currentDraft?.id
                }.sorted { $0.startMinute < $1.startMinute }) { block in
                    weeklyPlanBlock(
                        block, on: date,
                        isReadOnly: !editability.permits(
                            startMinute: block.startMinute
                        )
                    )
                        .offset(y: weeklyYOffset(for: block.startMinute) + 2)
                        .padding(.horizontal, 4)
                }
                if let currentDraft {
                    weeklyDraftBlock(currentDraft)
                        .offset(y: weeklyYOffset(for: currentDraft.startMinute) + 2)
                        .padding(.horizontal, 4)
                        .accessibilityLabel(
                            "\(currentDraft.kind?.rawValue.capitalized ?? "Untyped") draft from \(time(currentDraft.startMinute)) to \(time(currentDraft.endMinute)) on \(shortWeekdayName(weekday(for: date)))"
                        )
                }
            } else {
                Text("Not a working day")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 160)
            }
        }
        .frame(width: 118, height: weeklyCanvasHeight, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            weeklyDayAccessibilityDescription(
                for: date, workday: currentWorkday, editability: editability
            )
        )
        .overlay(alignment: .trailing) { Rectangle().fill(.separator.opacity(0.5)).frame(width: 0.5) }
    }

    private func weeklyPlanBlock(
        _ block: SelectedDayPlanBlock,
        on date: Date,
        isReadOnly: Bool
    ) -> some View {
        Button { inspect(block, on: date) } label: {
            Text(block.note)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .frame(height: max(18, weeklyHeight(for: block.endMinute - block.startMinute) - 2))
                .background(block.kind == .focus ? Color.blue.opacity(0.26) : Color.green.opacity(0.26), in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).stroke(block.kind == .focus ? Color.blue : Color.green, style: StrokeStyle(lineWidth: 1, dash: block.kind == .rest ? [3, 2] : [])) }
        }
        .buttonStyle(.plain)
        .disabled(isReadOnly)
        .grayscale(isReadOnly ? 1 : 0)
        .opacity(isReadOnly ? 0.58 : 1)
        .focused($keyboardFocus, equals: .block(block.id))
        .accessibilityLabel("\(block.kind.rawValue.capitalized) from \(time(block.startMinute)) to \(time(block.endMinute)). \(block.note.isEmpty ? "Empty note" : block.note)\(isReadOnly ? ". Past time read-only" : "")")
        .accessibilityHint(
            isReadOnly
                ? "Past time is read-only"
                : "Opens this block in the right-side editor"
        )
    }

    private func weeklyDraftBlock(
        _ draft: SelectedDayPlanEditorState.Draft
    ) -> some View {
        let color: Color = switch draft.kind {
        case .focus: .blue
        case .rest: .green
        case nil: .gray
        }
        return Text(draft.note.isEmpty ? "Untyped draft" : draft.note)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 7)
            .frame(height: max(18, weeklyHeight(for: draft.endMinute - draft.startMinute) - 2))
            .background(color.opacity(draft.kind == nil ? 0.12 : 0.26), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7).stroke(
                    color,
                    style: StrokeStyle(lineWidth: 1, dash: draft.kind == nil ? [4] : [])
                )
            }
    }

    private var weeklyStartMinute: Int { SelectedDayPlanWeeklyTimeline.startMinute }
    private var weeklyEndMinute: Int { SelectedDayPlanWeeklyTimeline.endMinute }
    private var weeklyCalendarHeaderHeight: CGFloat { 20 + 56 + 1 }

    private var weeklyCanvasHeight: CGFloat { weeklyHeight(for: weeklyEndMinute - weeklyStartMinute) }

    private func weeklyHeight(for minutes: Int) -> CGFloat { CGFloat(minutes) * weeklyPointsPerMinute }
    private func weeklyYOffset(for minute: Int) -> CGFloat { weeklyHeight(for: minute - weeklyStartMinute) }
    private var weeklyPointsPerMinute: CGFloat {
        let durations = weeklyPlans.values.flatMap(\.blocks).map { $0.endMinute - $0.startMinute }
            + (draft.map { [$0.endMinute - $0.startMinute] } ?? [])
        return CGFloat(SelectedDayPlanCanvasLayout.pointsPerMinute(for: durations))
    }

    private func weeklyPlan(for date: Date) -> SelectedDayPlan {
        weeklyPlans[planDate(for: date)] ?? .empty(for: planDate(for: date))
    }

    private func editability(for date: Date) -> SelectedDayPlanEditability {
        (try? service?.editability(for: planDate(for: date)))
            ?? .pastDay
    }

    private func workday(for date: Date) -> SelectedDayPlanWorkday {
        let weekday = weekday(for: date)
        guard let rule = configuration.workdayRules.first(where: { $0.weekday == weekday }) else {
            return SelectedDayPlanWorkday(isEnabled: false, startMinute: 0, endMinute: 0)
        }
        return SelectedDayPlanWorkday(isEnabled: rule.enabled, startMinute: rule.localStartTime.hour * 60 + rule.localStartTime.minute, endMinute: rule.localEndTime.hour * 60 + rule.localEndTime.minute)
    }

    private func slotAvailability(
        at minute: Int,
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability
    ) -> SelectedDayPlanWeeklyTimeline.SlotAvailability {
        SelectedDayPlanWeeklyTimeline.availability(
            at: minute, workday: workday, editability: editability
        )
    }

    private func weeklyCreationStarts(
        in plan: SelectedDayPlan,
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability
    ) -> [Int] {
        guard workday.isEnabled else { return [] }
        let slots = stride(
            from: workday.startMinute, to: workday.endMinute, by: 15
        )
        var starts = Set(slots)
        starts.insert(workday.startMinute)
        starts.formUnion(plan.blocks.map(\.startMinute))
        starts.formUnion(plan.blocks.map(\.endMinute))
        if case let .elapsedToday(throughMinute) = editability,
           throughMinute >= workday.startMinute,
           throughMinute < workday.endMinute
        {
            starts.insert(throughMinute)
            let nextGridBoundary = throughMinute
                + (15 - throughMinute % 15)
            if !throughMinute.isMultiple(of: 15),
               nextGridBoundary < workday.endMinute
            {
                starts.insert(nextGridBoundary)
            }
        }
        return starts.filter {
            $0 >= workday.startMinute && $0 < workday.endMinute
        }.sorted()
    }

    private func weeklyTimeRanges(
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability,
        additionalBoundaries: [Int] = []
    ) -> [SelectedDayPlanWeeklyTimeline.TimeRange] {
        SelectedDayPlanWeeklyTimeline.timeRanges(
            workday: workday, editability: editability,
            additionalBoundaries: additionalBoundaries
        )
    }

    private func weeklyCreationRanges(
        starts: [Int],
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability
    ) -> [SelectedDayPlanWeeklyTimeline.TimeRange] {
        // Workday/current-time/block boundaries, rather than visual guide
        // lines, define the actual editable hit regions.
        SelectedDayPlanWeeklyTimeline.creationRanges(
            starts: starts,
            endingAt: min(workday.endMinute, weeklyEndMinute)
        )
    }

    private func weeklyDayAccessibilityDescription(
        for date: Date,
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability
    ) -> String {
        let day = shortWeekdayName(weekday(for: date))
        guard workday.isEnabled else {
            return "\(day), not a working day. All time is read-only."
        }
        if editability.isPastDay {
            return "\(day), past Workday. All time is read-only."
        }
        let workdayRange = "Workday \(time(workday.startMinute)) to \(time(workday.endMinute))"
        if case let .elapsedToday(throughMinute) = editability {
            return "\(day). \(workdayRange). Time before \(time(throughMinute)) and outside Workday is read-only."
        }
        return "\(day). \(workdayRange). Time before and after Workday is read-only."
    }

    private func canCreate(
        in interval: SelectedDayPlanWeeklyTimeline.TimeRange,
        plan: SelectedDayPlan,
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability
    ) -> Bool {
        var state = SelectedDayPlanEditorState(plan: plan, workday: workday)
        return state.createDraft(
            at: interval.startMinute,
            endingAt: currentMinutePartialEnd(
                for: interval, editability: editability
            )
        )
    }

    private func currentMinutePartialEnd(
        for interval: SelectedDayPlanWeeklyTimeline.TimeRange,
        editability: SelectedDayPlanEditability
    ) -> Int? {
        guard case let .elapsedToday(throughMinute) = editability,
              throughMinute == interval.startMinute,
              !throughMinute.isMultiple(of: 15)
        else {
            return nil
        }
        let nextGridBoundary = throughMinute + (15 - throughMinute % 15)
        return interval.endMinute == nextGridBoundary
            ? nextGridBoundary
            : nil
    }

    @ViewBuilder
    private var inspector: some View {
        if let pendingDeletion {
            deletionInspector(pendingDeletion)
        } else if let pendingRestoration {
            restorationInspector(pendingRestoration)
        } else if let draft {
            VStack(alignment: .leading, spacing: 16) {
                Text("Block editor")
                    .font(.headline)

                Picker(
                    "Type",
                    selection: Binding(
                        get: { draft.kind },
                        set: { self.draft?.kind = $0 }
                    )
                ) {
                    Text("Choose type").tag(SelectedDayPlanBlockKind?.none)
                    Text("Focus").tag(SelectedDayPlanBlockKind?.some(.focus))
                    Text("Rest").tag(SelectedDayPlanBlockKind?.some(.rest))
                }
                .focusable()
                .focused($keyboardFocus, equals: .type)
                .accessibilityHint("Focus or Rest is required before Save")

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Start")
                            .foregroundStyle(.secondary)
                        TextField("HH:MM", text: $draftStartText)
                            .textFieldStyle(.roundedBorder)
                            .focusable()
                            .focused($keyboardFocus, equals: .start)
                    }
                    GridRow {
                        Text("End")
                            .foregroundStyle(.secondary)
                        TextField("HH:MM", text: $draftEndText)
                            .textFieldStyle(.roundedBorder)
                            .focusable()
                            .focused($keyboardFocus, equals: .end)
                    }
                }

                Text("Enter times to the minute. Blocks must be at least 3 minutes, within this Workday, and cannot overlap.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField(
                    "Note",
                    text: Binding(
                        get: { draft.note },
                        set: { self.draft?.note = $0 }
                    ),
                    axis: .vertical
                )
                .lineLimit(1...3)
                .focusable()
                .focused($keyboardFocus, equals: .note)

                if let originalBlock = draftOriginalBlock {
                    Button("Delete block", role: .destructive) {
                        beginDeletion(of: originalBlock)
                    }
                    .disabled(planEditConflict || draftIsReadOnly)
                    .accessibilityHint("Stages this deletion until Save")
                }

                if planEditConflict {
                    Text("This block changed elsewhere. Cancel this edit, then reopen the latest saved block.")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Conflict: the saved block changed elsewhere. Cancel this edit before retrying.")
                }

                if draftIsReadOnly {
                    Text(draftReadOnlyMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(draftReadOnlyMessage)
                }

                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityLabel(error)
                }

                Spacer()

                HStack {
                    Button("Cancel") {
                        discardDraft(restoringCanvasFocus: true)
                    }
                    .focusable()
                    .focused($keyboardFocus, equals: .cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Discards this unsaved edit")

                    Spacer()

                    Button("Save") {
                        save()
                    }
                    .focusable()
                    .focused($keyboardFocus, equals: .save)
                    .keyboardShortcut(draftCanSave ? .defaultAction : nil)
                    .disabled(!draftCanSave)
                    .accessibilityIdentifier(AccessibilityID.scheduleSave)
                    .accessibilityHint(
                        draft.kind == nil
                            ? "Choose Focus or Rest to enable Save"
                            : planEditConflict
                                ? "Cancel this conflicting edit before changing the latest saved block"
                                : draftIsReadOnly
                                    ? draftReadOnlyMessage
                                    : "Writes this block to the selected local day"
                    )
                }
            }
        } else if undoBlock != nil, undoDay == selectedDay {
            VStack(alignment: .leading, spacing: 14) {
                Text("Block deleted")
                    .font(.headline)
                Text(undoBlockIsReadOnly
                    ? "This deleted block is now historical and cannot be restored."
                    : "Undo reopens the exact block as a staged restoration. Save is still required to restore it."
                )
                    .foregroundStyle(.secondary)
                if !undoBlockIsReadOnly {
                    Button("Undo deletion") {
                        beginRestoration()
                    }
                }
            }
        } else {
            ContentUnavailableView(
                "Select an empty time or block",
                systemImage: "rectangle.dashed",
                description: Text(
                    "Choose blank time to create a temporary draft, or a block to inspect and edit it."
                )
            )
        }
    }

    private var selectedDay: SelectedDayPlanDate {
        planDate(for: selectedDate)
    }

    private var draftIsReadOnly: Bool {
        guard let draft else { return false }
        let start = minute(from: draftStartText) ?? draft.startMinute
        let editability = editability(for: selectedDate)
        return !editability.permits(startMinute: start)
            || draftOriginalBlock.map {
                !editability.permits(startMinute: $0.startMinute)
            } == true
    }

    private var draftCanSave: Bool {
        draft?.kind != nil && !planEditConflict && !draftIsReadOnly
    }

    private var draftReadOnlyMessage: String {
        if draftOriginalBlock != nil {
            return "This saved block is now historical and cannot be changed. Cancel this edit; the local plan was not changed."
        }
        return "This Draft start is now elapsed. Change Start to a future minute or Cancel; the local plan was not changed."
    }

    private var pendingDeletionIsReadOnly: Bool {
        guard let pendingDeletion else { return false }
        return !editability(for: selectedDate).permits(
            startMinute: pendingDeletion.startMinute
        )
    }

    private var undoBlockIsReadOnly: Bool {
        guard let undoBlock else { return false }
        return !editability(for: selectedDate).permits(
            startMinute: undoBlock.startMinute
        )
    }

    private func planDate(for date: Date) -> SelectedDayPlanDate {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return SelectedDayPlanDate(
            year: components.year!,
            month: components.month!,
            day: components.day!
        )
    }

    private func date(for planDate: SelectedDayPlanDate) -> Date? {
        calendar.date(from: DateComponents(
            timeZone: calendar.timeZone,
            year: planDate.year,
            month: planDate.month,
            day: planDate.day,
            hour: 12
        ))
    }

    private func refreshScheduleForClockTick() {
        guard let service else { return }
        if let currentDay = service.currentLocalDate(),
           !weekDates.contains(where: { planDate(for: $0) == currentDay })
        {
            guard !hasUnresolvedEdit else {
                error = "The local day changed. This Schedule change is now read-only; Cancel it before switching to the current week."
                return
            }
            guard let currentDate = date(for: currentDay) else { return }
            selectedDate = currentDate
            load()
            return
        }
        if draftIsReadOnly {
            error = draftReadOnlyMessage
        } else if pendingDeletionIsReadOnly {
            error = "This staged deletion is now historical and cannot be saved. Cancel it; the local plan was not changed."
        } else if undoBlockIsReadOnly {
            error = "This deleted block is now historical and cannot be restored."
        }
    }

    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: timeZone) ?? .current
        return value
    }

    private var weekDates: [Date] {
        ScheduleWeek.mondayThroughSunday(
            containing: selectedDate,
            calendar: calendar
        )
    }

    private func weekday(for date: Date) -> Weekday {
        Weekday(rawValue: calendar.component(.weekday, from: date)) ?? .monday
    }

    private func shortWeekdayName(_ weekday: Weekday) -> String {
        switch weekday {
        case .sunday: "Sun"
        case .monday: "Mon"
        case .tuesday: "Tue"
        case .wednesday: "Wed"
        case .thursday: "Thu"
        case .friday: "Fri"
        case .saturday: "Sat"
        }
    }

    private var weekRangeLabel: String {
        guard let first = weekDates.first, let last = weekDates.last else { return "This week" }
        return "\(first.formatted(.dateTime.month(.wide).day())) – \(last.formatted(.dateTime.month(.wide).day().year()))"
    }

    private var workday: SelectedDayPlanWorkday {
        workday(for: selectedDate)
    }

    private func legendItem(_ label: String, color: Color) -> some View {
        Label {
            Text(label)
        } icon: {
            Group {
                if label == "Draft" {
                    Circle().stroke(color, lineWidth: 1.2)
                } else {
                    Circle().fill(color.opacity(0.65))
                }
            }
            .frame(width: 8, height: 8)
        }
    }

    private var workdaySettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Workday Settings")
                        .font(.title2.weight(.semibold))
                    Text("Weekly boundaries for local daily plans")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(weeklyWeekdays, id: \.self) { weekday in
                        workdaySettingsRow(for: weekday)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let workdayError {
                Text(workdayError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityLabel(workdayError)
            }
            HStack {
                Button("Cancel") {
                    workdayDraft = GentleLoopConfigurationDraft(configuration)
                    workdayError = nil
                    showsWorkdaySettings = false
                }
                Spacer()
                Button("Save Workday") {
                    saveWorkday()
                }
                .disabled(isSavingWorkday)
            }
        }
        .padding(22)
        .frame(width: 420, height: 680)
    }

    private var weeklyWeekdays: [Weekday] {
        [.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday]
    }

    @ViewBuilder
    private func workdaySettingsRow(for weekday: Weekday) -> some View {
        if let index = workdayDraft.workdays.firstIndex(where: {
            $0.weekday == weekday
        }) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(shortWeekdayName(weekday))
                    .frame(width: 34, alignment: .leading)
                Toggle("Enabled", isOn: $workdayDraft.workdays[index].enabled)
                    .labelsHidden()
                    .accessibilityLabel("\(shortWeekdayName(weekday)) enabled Workday")

                Group {
                    Text("Start")
                        .foregroundStyle(.secondary)
                    workdayTimePicker(
                        selection: $workdayDraft.workdays[index].startMinute
                    )
                    Text("End")
                        .foregroundStyle(.secondary)
                    workdayTimePicker(
                        selection: $workdayDraft.workdays[index].endMinute
                    )
                }
                .disabled(!workdayDraft.workdays[index].enabled)
            }
            .padding(.vertical, 4)
        }
    }

    private func workdayTimePicker(selection: Binding<Int>) -> some View {
        Picker("", selection: selection) {
            ForEach(workdayTimeOptions(including: selection.wrappedValue), id: \.self) { minute in
                Text(time(minute)).tag(minute)
            }
        }
        .labelsHidden()
        .frame(width: 94)
    }

    private func workdayTimeOptions(including selected: Int) -> [Int] {
        Array(Set(stride(from: 0, through: 23 * 60 + 45, by: 15))
            .union([selected]))
            .sorted()
    }

    private func saveWorkday() {
        workdayError = nil
        let candidate: GentleLoopConfiguration
        do {
            candidate = try workdayDraft.configuration()
        } catch {
            workdayDraft = GentleLoopConfigurationDraft(configuration)
            workdayError = "Workday times must form a valid local boundary. No plan was changed."
            return
        }
        isSavingWorkday = true
        Task { @MainActor in
            defer { isSavingWorkday = false }
            do {
                try await saveConfiguration(candidate)
                showsWorkdaySettings = false
                workdayError = nil
            } catch let configurationError as GentleLoopConfigurationStoreError {
                workdayDraft = GentleLoopConfigurationDraft(configuration)
                switch configurationError {
                case .unsupportedOvernightWorkday:
                    workdayError = "Overnight Workdays are not supported in Gate B. Keep End later than Start on this local day."
                case .staleRevision:
                    await reloadWorkdayConfigurationAfterConflict()
                case .workdayWouldInvalidatePlan:
                    workdayError = "Workday Save was rejected because it would invalidate a saved plan. The prior Workday and plans remain unchanged."
                default:
                    workdayError = "Workday Save failed. The prior Workday and plans remain unchanged."
                }
            } catch GentleLoopConfigurationApplicationError.conflict {
                await reloadWorkdayConfigurationAfterConflict()
            } catch {
                workdayDraft = GentleLoopConfigurationDraft(configuration)
                workdayError = "Workday Save failed. The prior Workday and plans remain unchanged."
            }
        }
    }

    private func canCreate(at minute: Int, in plan: SelectedDayPlan) -> Bool {
        var state = SelectedDayPlanEditorState(plan: plan, workday: workday)
        return state.createDraft(at: minute)
    }

    private func reloadWorkdayConfigurationAfterConflict() async {
        do {
            try await reloadConfiguration()
            workdayError = "Workday settings changed elsewhere. The latest saved settings are now shown."
        } catch {
            workdayDraft = GentleLoopConfigurationDraft(configuration)
            workdayError = "Workday settings changed elsewhere, but the latest settings could not be reloaded. Relaunch before trying again."
        }
    }

    private func minute(from text: String) -> Int? {
        let pieces = text.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              let hour = Int(pieces[0]),
              let minute = Int(pieces[1]),
              (0...23).contains(hour),
              (0...59).contains(minute)
        else {
            return nil
        }
        return hour * 60 + minute
    }

    private func observeVisibleWeek() async {
        guard let service else { return }
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(2))
                guard !weeklyPlans.isEmpty else {
                    load()
                    continue
                }
                let before = weeklyPlans
                let changes = try await service.loadChanges(comparedTo: before)
                try Task.checkCancellation()
                if !changes.isEmpty {
                    let previousScale = weeklyPointsPerMinute
                    savedPlans.apply(changes, comparedTo: before, selectedDay: selectedDay,
                                     inspectorOpen: draft != nil || pendingDeletion != nil || pendingRestoration != nil)
                    weeklyViewport.preserveTopMinute(from: previousScale, to: weeklyPointsPerMinute,
                                                     headerHeight: weeklyCalendarHeaderHeight)
                }
                if weekRefreshFailed { weekRefreshFailed = false }
            } catch {
                if Task.isCancelled { return }
                if !weekRefreshFailed { weekRefreshFailed = true }
            }
        }
    }

    private func load() {
        guard let service else {
            error = "Local plan service is unavailable."
            return
        }
        do {
            let loadedPlans = try Dictionary(
                uniqueKeysWithValues: weekDates.map { date in
                    let day = planDate(for: date)
                    return (day, try service.load(for: day))
                }
            )
            savedPlans = .init(weeklyPlans: loadedPlans, selectedPlan: loadedPlans[selectedDay])
            discardDraft()
            pendingDeletion = nil
            pendingRestoration = nil
            // Undo is deliberately immediate and belongs only to the day whose
            // deletion just committed; it must not follow a date change.
            undoBlock = nil
            undoReceipt = nil
            undoDay = nil
            #if DEBUG
            if let deletionUndoForTesting {
                undoBlock = deletionUndoForTesting.receipt.block
                undoReceipt = deletionUndoForTesting.receipt
                undoDay = deletionUndoForTesting.day
            }
            #endif
            error = nil
        } catch {
            savedPlans = .init()
            discardDraft()
            pendingDeletion = nil
            pendingRestoration = nil
            undoBlock = nil
            undoReceipt = nil
            undoDay = nil
            self.error = "Could not load this local plan."
        }
    }

    private func create(
        at minute: Int,
        endingAt explicitEndMinute: Int? = nil
    ) {
        guard resolveDraftBeforeSelectionChange(), let plan else { return }
        guard editability(for: selectedDate).permits(startMinute: minute) else {
            error = "Past time is read-only. Choose the current or future part of today."
            return
        }
        var state = SelectedDayPlanEditorState(plan: plan, workday: workday)
        if state.createDraft(at: minute, endingAt: explicitEndMinute) {
            beginDraft(state.draft!)
            error = nil
        }
    }

    private func create(
        at minute: Int,
        endingAt explicitEndMinute: Int?,
        for date: Date
    ) {
        guard resolveDraftBeforeSelectionChange() else { return }
        select(date)
        create(at: minute, endingAt: explicitEndMinute)
    }

    private func select(_ date: Date) {
        let day = planDate(for: date)
        if day != selectedDay {
            undoBlock = nil
            undoReceipt = nil
            undoDay = nil
        }
        selectedDate = date
        savedPlans.selectedPlan = weeklyPlan(for: date)
    }

    private func inspect(_ block: SelectedDayPlanBlock) {
        guard resolveDraftBeforeSelectionChange() else { return }
        guard editability(for: selectedDate).permits(
            startMinute: block.startMinute
        ) else {
            error = "Past time is read-only. Historical blocks remain visible but cannot be changed."
            return
        }
        beginDraft(.init(
            id: block.id,
            kind: block.kind,
            startMinute: block.startMinute,
            endMinute: block.endMinute,
            note: block.note,
            startPolicyOverride: block.startPolicyOverride,
            askFirstGraceOverride: block.askFirstGraceOverride
        ), original: block)
        planEditConflict = false
        error = nil
    }

    private func inspect(_ block: SelectedDayPlanBlock, on date: Date) {
        guard resolveDraftBeforeSelectionChange() else { return }
        select(date)
        inspect(block)
    }

    private func save() {
        guard let service, let plan else {
            return
        }
        guard !draftIsReadOnly else {
            error = draftReadOnlyMessage
            return
        }
        guard applyDraftTimes() else { return }
        guard let draft = self.draft else { return }
        let editorState = SelectedDayPlanEditorState(
            plan: plan,
            workday: workday,
            draft: draft
        )
        guard let block = editorState.blockForSave() else { return }
        do {
            let saved = try service.save(
                blocks: plan.blocks.filter { $0.id != block.id } + [block],
                for: selectedDay,
                expectedRevision: plan.revision,
                within: workday
            )
            savedPlans.selectedPlan = saved
            savedPlans.weeklyPlans[selectedDay] = saved
            if undoBlock?.id == block.id {
                undoBlock = nil
                undoReceipt = nil
                undoDay = nil
            }
            discardDraft()
            DispatchQueue.main.async {
                keyboardFocus = .block(block.id)
            }
            error = nil
        } catch PlanCommandServiceError.staleRevision {
            if reloadCurrentPlanPreservingEdit() {
                planEditConflict = savedBlockConflictsWithDraft()
                self.error = planEditConflict
                    ? "This block changed elsewhere. Cancel this edit, then reopen the latest saved block."
                    : "This local plan changed elsewhere. Your unsaved edit remains open against the latest saved plan; review it before saving again."
            }
        } catch PlanCommandServiceError.nonCanonicalWorkday {
            Task { @MainActor in
                do {
                    try await reloadConfiguration()
                    self.error = "Workday settings changed elsewhere. Your unsaved edit remains open; review it against the reloaded Workday before saving again."
                } catch {
                    self.error = "Workday settings changed elsewhere, but could not be reloaded. Your unsaved edit remains open; relaunch before retrying."
                }
            }
        } catch PlanCommandServiceError.invalidPlan(let validationError) {
            self.error = saveFeedback(for: validationError)
        } catch PlanCommandServiceError.pastTimeReadOnly {
            self.error = "Past time is read-only. The local plan was not changed."
        } catch {
            self.error = "Save failed. The local plan was not changed."
        }
    }

    @discardableResult
    private func applyDraftTimes() -> Bool {
        guard let start = minute(from: draftStartText),
              let end = minute(from: draftEndText),
              var draft
        else {
            error = "Enter Start and End as 24-hour HH:MM times."
            return false
        }
        let state = SelectedDayPlanEditorState(
            plan: plan ?? .empty(for: selectedDay),
            workday: workday,
            draft: draft
        )
        if let failure = state.validateDraftTimes(
            startMinute: start,
            endMinute: end
        ) {
            error = draftTimeFeedback(for: failure)
            return false
        }
        draft.startMinute = start
        draft.endMinute = end
        self.draft = draft
        error = nil
        return true
    }

    private func saveFeedback(
        for error: SelectedDayPlanValidationError
    ) -> String {
        switch error {
        case .overlap:
            "This block overlaps another saved block. Adjust Start or End."
        case .outsideWorkday, .workdayDisabled:
            "This block must stay inside the enabled Workday."
        case .durationBelowMinimum:
            "A saved block must last at least 3 minutes."
        case .invalidRange:
            "End must be later than Start on this local day."
        default:
            "This change is not a valid selected-day plan."
        }
    }

    private func draftTimeFeedback(
        for error: SelectedDayPlanEditorState.DraftTimeValidationError
    ) -> String {
        switch error {
        case .invalidRange:
            "End must be later than Start on this local day."
        case .durationBelowMinimum:
            "A saved block must last at least 3 minutes."
        case .outsideWorkday:
            "This block must stay inside the enabled Workday."
        case .overlap:
            "This block overlaps another saved block. Adjust Start or End."
        case .noDraft:
            "Open a block or create a draft before editing its time."
        }
    }

    /// A stale compare-and-swap means the canvas is no longer authoritative.
    /// Keep the inspector state intact so the user, rather than the app,
    /// decides whether to adapt or cancel the typed/staged change.
    @discardableResult
    private func reloadCurrentPlanPreservingEdit() -> Bool {
        guard let service else {
            error = "Could not reload the latest local plan. Your unsaved change remains open."
            return false
        }
        do {
            let loaded = try service.load(for: selectedDay)
            savedPlans.selectedPlan = loaded
            savedPlans.weeklyPlans[selectedDay] = loaded
            return true
        } catch {
            self.error = "Could not reload the latest local plan. Your unsaved change remains open."
            return false
        }
    }

    private func savedBlockConflictsWithDraft() -> Bool {
        if let restorationConflictID {
            return plan?.blocks.contains(where: {
                $0.id == restorationConflictID
            }) ?? false
        }
        guard let original = draftOriginalBlock else { return false }
        return plan?.blocks.first(where: { $0.id == original.id }) != original
    }

    private func deletionInspector(_ block: SelectedDayPlanBlock) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Delete block?")
                .font(.headline)
            Text("The calendar and local plan stay unchanged until you explicitly Save this deletion.")
                .foregroundStyle(.secondary)
            Text(block.note.isEmpty ? "Empty note" : block.note)
                .lineLimit(1)
            if pendingDeletionConflict {
                Text("This block changed elsewhere. Cancel and inspect the latest saved block before deleting.")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityLabel("Conflict: cancel and inspect the latest saved block before deleting")
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityLabel(error)
            }
            if pendingDeletionIsReadOnly {
                Text("This staged deletion is now historical and cannot be saved. Cancel it; the local plan was not changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("This staged deletion is historical and cannot be saved. Cancel it.")
            }
            Spacer()
            HStack {
                Button("Cancel") {
                    if !pendingDeletionConflict, !pendingDeletionIsReadOnly {
                        beginDraft(.init(
                            id: block.id,
                            kind: block.kind,
                            startMinute: block.startMinute,
                            endMinute: block.endMinute,
                            note: block.note,
                            startPolicyOverride: block.startPolicyOverride,
                            askFirstGraceOverride: block.askFirstGraceOverride
                        ), original: block)
                    } else {
                        discardDraft()
                    }
                    pendingDeletion = nil
                    pendingDeletionConflict = false
                    refreshScheduleForClockTick()
                }
                Spacer()
                Button("Save deletion", role: .destructive) {
                    saveDeletion()
                }
                .disabled(pendingDeletionConflict || pendingDeletionIsReadOnly)
                .accessibilityHint(
                    pendingDeletionIsReadOnly
                        ? "This staged deletion is historical. Cancel it; deletion cannot be saved."
                        : "Commits the staged deletion to the selected local day"
                )
            }
        }
    }

    private func restorationInspector(
        _ receipt: SelectedDayPlanDeletionReceipt
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore block?")
                .font(.headline)
            Text("Undo restores this exact deleted block. Save is required; it does not create or move a new block.")
                .foregroundStyle(.secondary)
            Text(receipt.block.note.isEmpty ? "Empty note" : receipt.block.note)
                .lineLimit(1)
            if undoBlockIsReadOnly {
                Text("This deleted block is now historical and cannot be restored.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("This deleted block is historical and cannot be restored")
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityLabel(error)
            }
            Spacer()
            HStack {
                Button("Cancel") {
                    pendingRestoration = nil
                    refreshScheduleForClockTick()
                }
                .focused($keyboardFocus, equals: .cancel)
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save restoration") {
                    saveRestoration()
                }
                .focused($keyboardFocus, equals: .save)
                .keyboardShortcut(.defaultAction)
                .disabled(undoBlockIsReadOnly)
                .accessibilityHint("Restores the exact deleted block to the selected local day")
            }
        }
    }

    private var draftRequiresResolution: Bool {
        guard let draft else { return false }
        guard let original = draftOriginalBlock else {
            return draft.kind != nil
        }
        return draft.kind != original.kind
            || draft.startMinute != original.startMinute
            || draft.endMinute != original.endMinute
            || draft.note != original.note
            || draft.startPolicyOverride != original.startPolicyOverride
            || draftStartText != time(original.startMinute)
            || draftEndText != time(original.endMinute)
    }

    private var hasUnresolvedEdit: Bool {
        draftRequiresResolution || pendingDeletion != nil || pendingRestoration != nil
    }

    private func resolveDraftBeforeSelectionChange() -> Bool {
        guard pendingDeletion == nil else {
            error = "Save or Cancel the staged deletion before selecting another block."
            return false
        }
        guard pendingRestoration == nil else {
            error = "Save or Cancel the staged restoration before selecting another block."
            return false
        }
        guard !draftRequiresResolution else {
            error = "Save or Cancel this edit before selecting another block or day."
            return false
        }
        if draft != nil {
            discardDraft()
        }
        return true
    }

    private func beginDraft(
        _ draft: SelectedDayPlanEditorState.Draft,
        original: SelectedDayPlanBlock? = nil
    ) {
        // Immediate Undo belongs only to the deletion interaction that just
        // completed. Beginning any unrelated create/edit interaction
        // supersedes it so a later Draft dismissal cannot reveal stale
        // restoration UI.
        undoBlock = nil
        undoReceipt = nil
        undoDay = nil
        self.draft = draft
        draftOriginalBlock = original
        draftStartText = time(draft.startMinute)
        draftEndText = time(draft.endMinute)
        // The focused canvas button may disappear (when editing a saved block),
        // so explicitly transfer keyboard work into the inspector.
        DispatchQueue.main.async {
            keyboardFocus = .type
        }
    }

    private func discardDraft(restoringCanvasFocus: Bool = false) {
        let originatingDay = selectedDay
        let returnFocus: ScheduleFocus? = if restoringCanvasFocus, let draft {
            draftOriginalBlock.map { .block($0.id) }
                ?? .empty(selectedDay, draft.startMinute)
        } else {
            nil
        }
        draft = nil
        draftOriginalBlock = nil
        draftStartText = ""
        draftEndText = ""
        planEditConflict = false
        restorationConflictID = nil
        if restoringCanvasFocus {
            savedPlans.selectedPlan = weeklyPlans[selectedDay]
            refreshScheduleForClockTick()
        }
        if let returnFocus, selectedDay == originatingDay {
            DispatchQueue.main.async {
                keyboardFocus = returnFocus
            }
        }
    }

    private func beginDeletion(of block: SelectedDayPlanBlock) {
        // Deletion/Undo operates on the exact persisted block. Unsaved
        // inspector edits are not silently folded into a later restoration.
        pendingDeletion = block
        pendingDeletionConflict = false
        discardDraft()
    }

    private func saveDeletion() {
        guard let service, let pendingDeletion, let plan else { return }
        guard !pendingDeletionConflict, !pendingDeletionIsReadOnly else {
            error = "Past time is read-only. The local plan was not changed."
            return
        }
        do {
            let deletion = try service.delete(
                pendingDeletion, for: selectedDay,
                expectedRevision: plan.revision, within: workday
            )
            savedPlans.selectedPlan = deletion.plan
            savedPlans.weeklyPlans[selectedDay] = deletion.plan
            undoBlock = deletion.receipt.block
            undoReceipt = deletion.receipt
            undoDay = selectedDay
            self.pendingDeletion = nil
            pendingDeletionConflict = false
            error = nil
        } catch PlanCommandServiceError.staleRevision {
            if reloadCurrentPlanPreservingEdit() {
                pendingDeletionConflict = savedBlockConflictsWithPendingDeletion(
                    pendingDeletion
                )
                self.error = pendingDeletionConflict
                    ? "This block changed elsewhere. Cancel this staged deletion and re-open the latest block before deleting."
                    : "This local plan changed elsewhere. The staged deletion remains open against the latest saved plan; review it before saving again."
            }
        } catch PlanCommandServiceError.pastTimeReadOnly {
            self.error = "Past time is read-only. The local plan was not changed."
        } catch {
            self.error = "Deletion failed. The local plan was not changed."
        }
    }

    private func saveRestoration() {
        guard let service, let receipt = pendingRestoration, let plan else { return }
        guard !undoBlockIsReadOnly else {
            error = "Past time is read-only. The local plan was not changed."
            return
        }
        do {
            let saved = try service.restore(
                receipt, expectedRevision: plan.revision, within: workday
            )
            savedPlans.selectedPlan = saved
            savedPlans.weeklyPlans[selectedDay] = saved
            pendingRestoration = nil
            undoBlock = nil
            undoReceipt = nil
            undoDay = nil
            error = nil
        } catch PlanCommandServiceError.staleRevision {
            error = "This local plan changed elsewhere. Cancel this restoration and inspect the latest plan."
        } catch PlanCommandServiceError.pastTimeReadOnly {
            error = "Past time is read-only. The local plan was not changed."
        } catch {
            self.error = "Restoration failed. The local plan was not changed."
        }
    }

    private func beginRestoration() {
        pendingRestoration = undoReceipt
        DispatchQueue.main.async {
            keyboardFocus = .save
        }
    }

    private func savedBlockConflictsWithPendingDeletion(
        _ pendingDeletion: SelectedDayPlanBlock
    ) -> Bool {
        plan?.blocks.first(where: { $0.id == pendingDeletion.id })
            != pendingDeletion
    }

    private func time(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }
}

/// The canvas follows committed writes while an open inspector retains the
/// revision from which the user began editing. Save still compares that revision.
struct SelectedDaySchedulePlans {
    var weeklyPlans: [SelectedDayPlanDate: SelectedDayPlan] = [:]
    var selectedPlan: SelectedDayPlan?

    mutating func apply(_ changes: [SelectedDayPlanDate: SelectedDayPlan],
                        comparedTo before: [SelectedDayPlanDate: SelectedDayPlan],
                        selectedDay: SelectedDayPlanDate, inspectorOpen: Bool) {
        // A Save or a week rollover may finish while the store read is in flight.
        for (day, updated) in changes where weeklyPlans[day] == before[day] {
            weeklyPlans[day] = updated
            if day == selectedDay && !inspectorOpen { selectedPlan = updated }
        }
    }
}

private extension SelectedDayPlanEditability {
    var isPastDay: Bool {
        if case .pastDay = self { return true }
        return false
    }

    var elapsedMinute: Int? {
        guard case let .elapsedToday(throughMinute) = self else {
            return nil
        }
        return throughMinute
    }
}

/// Fixed Weekly Schedule geometry is deliberately independent of locale
/// first-weekday preferences: Sunday belongs to the Monday-through-Sunday week
/// that contains it, never the following week.
enum ScheduleWeek {
    static func mondayThroughSunday(
        containing date: Date,
        calendar: Calendar
    ) -> [Date] {
        let weekday = calendar.component(.weekday, from: date)
        let daysSinceMonday = (weekday + 5) % 7
        guard let monday = calendar.date(
            byAdding: .day,
            value: -daysSinceMonday,
            to: date
        ) else {
            return [date]
        }
        return (0..<7).compactMap {
            calendar.date(byAdding: .day, value: $0, to: monday)
        }
    }
}
