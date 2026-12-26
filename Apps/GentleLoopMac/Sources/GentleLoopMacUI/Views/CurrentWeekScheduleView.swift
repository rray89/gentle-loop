import AppKit
import SwiftUI
import GentleLoopCore

/// Current-week planning. The existing command service remains the sole write
/// authority; the Inspector owns only an unsaved edit of one plan revision.
public struct CurrentWeekScheduleView: View {
    let service: PlanCommandService?
    let workdayService: FutureWorkdayService?
    let timeZoneIdentifier: String
    let now: Date
    let readClock: (() -> Date)?
    let reloadToken: Int
    let onPlanChanged: () -> Void
    /// When set, receives the configuration a Workday save committed in place
    /// of `onPlanChanged`, so its owner adopts that result and then reconciles
    /// in one sequence even when the read-back fails.
    let onWorkdayCommitted: ((GentleLoopConfiguration) -> Void)?
    /// Resolves plan authority again before each read; true when a new one
    /// replaced `service`, whose owner then hands this view the new writer
    /// and grid zone.
    let refreshPlanAuthority: (@MainActor () -> Bool)?
    private let hasNavigationOwner: Bool

    @State private var state: CurrentWeekScheduleState?
    @State private var readFailed = false
    @State private var workdayOpenError: String?
    @State private var todayRequest = 0
    @State private var inspectorSession: ScheduleInspectorSession
    private var editor: ScheduleBlockInspector? { inspectorSession.editor }
    @Environment(\.colorScheme) private var colorScheme

    public init(
        service: PlanCommandService?, workdayService: FutureWorkdayService? = nil, timeZoneIdentifier: String, now: Date,
        readClock: (() -> Date)? = nil, reloadToken: Int = 0,
        onPlanChanged: @escaping () -> Void = {},
        onWorkdayCommitted: ((GentleLoopConfiguration) -> Void)? = nil,
        refreshPlanAuthority: (@MainActor () -> Bool)? = nil
    ) {
        self.init(service: service, workdayService: workdayService, timeZoneIdentifier: timeZoneIdentifier, now: now,
                  readClock: readClock, reloadToken: reloadToken, onPlanChanged: onPlanChanged,
                  onWorkdayCommitted: onWorkdayCommitted, refreshPlanAuthority: refreshPlanAuthority,
                  inspectorSession: ScheduleInspectorSession(), hasNavigationOwner: false)
    }

    init(
        service: PlanCommandService?, workdayService: FutureWorkdayService? = nil, timeZoneIdentifier: String, now: Date,
        readClock: (() -> Date)? = nil, reloadToken: Int = 0,
        onPlanChanged: @escaping () -> Void = {},
        onWorkdayCommitted: ((GentleLoopConfiguration) -> Void)? = nil,
        refreshPlanAuthority: (@MainActor () -> Bool)? = nil,
        inspectorSession: ScheduleInspectorSession, hasNavigationOwner: Bool = true
    ) {
        self.service = service
        self.workdayService = workdayService
        self.timeZoneIdentifier = timeZoneIdentifier
        self.now = now
        self.readClock = readClock
        self.reloadToken = reloadToken
        self.onPlanChanged = onPlanChanged
        self.onWorkdayCommitted = onWorkdayCommitted
        self.refreshPlanAuthority = refreshPlanAuthority
        self.hasNavigationOwner = hasNavigationOwner
        _inspectorSession = State(initialValue: inspectorSession)
    }

    public var body: some View {
        HStack(spacing: 0) {
            schedule
            if let editor {
                Divider()
                ScheduleBlockInspectorView(editor: editor, close: { _ = closeEditor() }, saved: saveEditor)
            }
        }
        .disabled(editor?.confirmation != nil)
        .background(ScheduleInspectorInteractionBoundary(editor: editor, hasNavigationOwner: hasNavigationOwner,
                                                        close: closeEditor, save: saveEditor))
        .overlay {
            if let editor, editor.confirmation != nil {
                ScheduleInspectorConfirmation(editor: editor, keepEditing: inspectorSession.keepEditing,
                                              discard: inspectorSession.discard, delete: deleteEditor)
                    .disabled(false)
            }
        }
        .sheet(isPresented: Binding(get: { inspectorSession.workdayEditor != nil }, set: { if !$0 { _ = closeEditor() } })) {
            if let workdayEditor = inspectorSession.workdayEditor {
                FutureWorkdayEditorView(editor: workdayEditor, close: { _ = closeEditor() },
                                        discard: inspectorSession.discard, save: saveWorkday)
            }
        }
        .alert("Workday unavailable", isPresented: Binding(get: { workdayOpenError != nil }, set: { if !$0 { workdayOpenError = nil } })) {
            Button("OK") { workdayOpenError = nil }
        } message: { Text(workdayOpenError ?? "") }
        .task(id: inspectorSession.workdayEditor?.midnight) {
            guard let deadline = inspectorSession.workdayEditor?.midnight else { return }
            let delay = deadline.timeIntervalSince(readClock?() ?? now)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            inspectorSession.workdayEditor?.refresh(at: readClock?() ?? now)
        }
        .task(id: inspectorDeadline) {
            guard let deadline = inspectorDeadline else { return }
            let delay = deadline.timeIntervalSince(readClock?() ?? now)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            editor?.refresh(at: readClock?() ?? now)
        }
    }

    /// One cancellable boundary wake while editing; no background polling.
    private var inspectorDeadline: Date? {
        guard let editor, !editor.isReadOnly,
              let minute = editor.endOnly ? editor.original?.endMinute : editor.original?.startMinute ?? editor.draft.start.minute
        else { return nil }
        return try? SelectedDayPlanTime.instant(on: editor.plan.date, minute: minute, in: editor.timeZone)
    }

    private var workdaySelection: ((SelectedDayPlanDate) -> Void)? {
        guard workdayService != nil, service?.permitsAuthoring ?? true else { return nil }
        return { date in selectWorkday(date) }
    }

    private var schedule: some View {
        VStack(spacing: 0) {
            header
            Divider()
            legend
            Divider()
            if let state {
                CurrentWeekScheduleCanvas(state: state, todayRequest: todayRequest, editor: editor, select: select, selectWorkday: workdaySelection)
            } else if readFailed {
                ContentUnavailableView {
                    Label("Schedule unavailable", systemImage: "calendar.badge.exclamationmark")
                } description: {
                    Text("Your saved plans could not be read. Try again to reload this week.")
                } actions: {
                    Button("Try again") { reload(at: readClock?() ?? now) }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityIdentifier(AccessibilityID.scheduleRoot)
        .task(id: RefreshKey(now: now, zone: timeZoneIdentifier, revision: reloadToken,
                             authoring: service?.permitsAuthoring ?? false)) {
            reload(at: now)
            editor?.refresh(at: now)
            inspectorSession.workdayEditor?.refresh(at: now)
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Schedule").font(.system(size: 30, weight: .semibold))
                if let state {
                    Text(state.weekLabel).font(.title3).foregroundStyle(.secondary)
                }
                Text(state.map { $0.timeZoneLabel(timeZoneIdentifier) } ?? timeZoneIdentifier)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Today") {
                reload(at: readClock?() ?? now)
                todayRequest += 1
            }
            .controlSize(.large)
            .accessibilityIdentifier("schedule.current-week.today")
            .accessibilityHint("Returns to today and the current time in the schedule time zone")
        }
        .padding(.horizontal, 28).padding(.vertical, 20)
    }

    private var legend: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 16) {
            legendItem(title: "Focus", detail: "Deep work & important tasks", symbol: "briefcase", color: ScheduleCalendarColor.focus)
            legendItem(title: "Rest", detail: "Breaks & recovery time", symbol: "leaf", color: ScheduleCalendarColor.rest)
            HStack(spacing: 12) {
                ScheduleNotTrackedPattern()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Not tracked").font(.headline)
                    Text("Outside your configured Workday").font(.callout).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 28).padding(.vertical, 18)
    }

    private func legendItem(title: String, detail: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 20))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func select(dayID: SelectedDayPlanDate, minute: Double) {
        guard editor == nil || closeEditor(), let service else { return }
        let instant = readClock?() ?? now
        guard reload(at: instant), let state, let day = state.days.first(where: { $0.id == dayID }) else { return }
        if let block = day.plan.blocks.first(where: { Double($0.startMinute) <= minute && minute < Double($0.endMinute) }) {
            inspectorSession.editor = ScheduleBlockInspector.edit(service: service, day: day, block: block, timeZone: state.timeZone, now: instant)
        } else {
            inspectorSession.editor = ScheduleBlockInspector.create(service: service, day: day, at: minute, timeZone: state.timeZone, now: instant)
        }
    }

    private func selectWorkday(_ date: SelectedDayPlanDate) {
        inspectorSession.requestDeparture {
            guard let workdayService else { return }
            do {
                let snapshot = try workdayService.load(for: date)
                let instant = readClock?() ?? now
                guard date.storageKey >= WorkdayCalendar.date(at: instant, in: snapshot.timeZone).storageKey else { return }
                inspectorSession.workdayEditor = FutureWorkdayEditor(service: workdayService, snapshot: snapshot, now: instant)
            } catch { workdayOpenError = "Your saved Workday could not be read. Try opening this date again." }
        }
    }

    private func saveWorkday() {
        guard let workdayEditor = inspectorSession.workdayEditor else { return }
        workdayEditor.refresh(at: readClock?() ?? now)
        guard workdayEditor.save() else { return }
        inspectorSession.finishEditing()
        reload(at: readClock?() ?? now)
        if let onWorkdayCommitted, let committed = workdayEditor.committedConfiguration {
            onWorkdayCommitted(committed)
        } else {
            onPlanChanged()
        }
    }

    private func closeEditor() -> Bool {
        inspectorSession.requestClose()
    }

    private func saveEditor() {
        editor?.refresh(at: readClock?() ?? now)
        guard editor?.save() == true else { return }
        inspectorSession.finishEditing()
        reload(at: readClock?() ?? now)
        onPlanChanged()
    }

    private func deleteEditor() {
        editor?.refresh(at: readClock?() ?? now)
        guard editor?.delete() == true else { return }
        inspectorSession.finishEditing()
        reload(at: readClock?() ?? now)
        onPlanChanged()
    }

    /// False when nothing current was read: the read failed, or plan
    /// authority moved and the superseded writer and grid zone must not be
    /// read or edited with. The new ones arrive with the owner's next render,
    /// which reloads this view.
    @discardableResult
    private func reload(at date: Date) -> Bool {
        if refreshPlanAuthority?() == true { return false }
        do {
            guard let service, let zone = TimeZone(identifier: timeZoneIdentifier) else {
                throw CurrentWeekScheduleReadError.invalidDate
            }
            state = try Self.loadState(service: service, workdayService: workdayService, timeZone: zone, now: date)
            readFailed = false
            return true
        } catch {
            // Do not show stale/empty data as a successful read.
            state = nil
            readFailed = true
            return false
        }
    }

    private struct RefreshKey: Equatable {
        let now: Date
        let zone: String
        let revision: Int
        /// A Reset can replace a read-only plan service with a writable one.
        let authoring: Bool
    }

    /// The grid zone the Today window hands this view: the Workday calendar
    /// anchor, else the display zone of the plan authority `service` was
    /// built from, else the store's display zone, else the session's zone.
    static func gridTimeZoneIdentifier(configuration: GentleLoopConfiguration, workdayService: FutureWorkdayService?,
                                       planTimeZone: TimeZone? = nil, fallback: String) -> String {
        configuration.workdayCalendar?.anchorTimeZoneIdentifier
            ?? planTimeZone?.identifier
            ?? (try? workdayService?.planTimeZones().displayTimeZone.identifier)
            ?? fallback
    }

    /// Every refresh's read: the week's plans and, in one ranged read, the
    /// zones their persisted blocks were authored in.
    static func loadState(service: PlanCommandService, workdayService: FutureWorkdayService?,
                          timeZone: TimeZone, now: Date) throws -> CurrentWeekScheduleState {
        var authoredTimeZones: ((SelectedDayPlanDate, SelectedDayPlanDate) throws -> [SelectedDayPlanDate: [UUID: String]])?
        if let workdayService {
            authoredTimeZones = { try workdayService.authoredTimeZones(from: $0, through: $1) }
        }
        return try CurrentWeekScheduleState.load(service: service, now: now, timeZone: timeZone,
                                                 authoredTimeZones: authoredTimeZones)
    }
}

struct CurrentWeekScheduleCanvas: NSViewRepresentable {
    let state: CurrentWeekScheduleState
    let todayRequest: Int
    var editor: ScheduleBlockInspector? = nil
    var select: (SelectedDayPlanDate, Double) -> Void = { _, _ in }
    var selectWorkday: ((SelectedDayPlanDate) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> CurrentWeekScheduleScrollView {
        CurrentWeekScheduleScrollView()
    }

    func updateNSView(_ view: CurrentWeekScheduleScrollView, context: Context) {
        view.update(state: state, todayRequest: todayRequest, colorScheme: colorScheme, editor: editor, select: select, selectWorkday: selectWorkday)
    }
}

/// The sole AppKit edge is scrolling. One native scroller drives the SwiftUI
/// grid and offsets two clipped, noninteractive hosts for the sticky axes.
final class CurrentWeekScheduleScrollView: NSView {
    override var isFlipped: Bool { true }
    let scrollView = NSScrollView()
    let headerClip = ScheduleClippingView()
    let axisClip = ScheduleClippingView()
    private let grid = NSHostingView(rootView: AnyView(EmptyView()))
    private let header = NSHostingView(rootView: AnyView(EmptyView()))
    private let axis = NSHostingView(rootView: AnyView(EmptyView()))
    private let corner = NSHostingView(rootView: AnyView(EmptyView()))
    private var state: CurrentWeekScheduleState?
    private var colorScheme = ColorScheme.light
    private var appliedLayout: CurrentWeekScheduleLayout?
    private var todayRequest: Int?
    private var needsTodayPosition = true
    private var editor: ScheduleBlockInspector?
    private var select: (SelectedDayPlanDate, Double) -> Void = { _, _ in }
    private var selectWorkday: ((SelectedDayPlanDate) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.setAccessibilityLabel("Current week schedule, scroll to browse seven days")
        scrollView.setAccessibilityIdentifier("schedule.current-week.scroll")
        for host in [grid, header, axis, corner] { host.sizingOptions = [] }
        scrollView.documentView = grid
        headerClip.addSubview(header)
        axisClip.addSubview(axis)
        addSubview(scrollView)
        addSubview(headerClip)
        addSubview(axisClip)
        addSubview(corner)
        headerClip.scrollTarget = scrollView
        axisClip.scrollTarget = scrollView
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(state: CurrentWeekScheduleState, todayRequest: Int, colorScheme: ColorScheme,
                editor: ScheduleBlockInspector? = nil, select: @escaping (SelectedDayPlanDate, Double) -> Void = { _, _ in },
                selectWorkday: ((SelectedDayPlanDate) -> Void)? = nil) {
        if self.todayRequest != todayRequest || self.state?.days.first?.id != state.days.first?.id {
            needsTodayPosition = true
        }
        self.editor = editor
        self.select = select
        self.selectWorkday = selectWorkday
        self.todayRequest = todayRequest
        self.state = state
        self.colorScheme = colorScheme
        appliedLayout = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let state, bounds.width > 0, bounds.height > 0 else { return }
        let axisWidth = CurrentWeekScheduleLayout.axisWidth
        let headerHeight = CurrentWeekScheduleLayout.headerHeight
        scrollView.frame = CGRect(x: axisWidth, y: headerHeight,
                                  width: max(0, bounds.width - axisWidth), height: max(0, bounds.height - headerHeight))
        headerClip.frame = CGRect(x: axisWidth, y: 0, width: scrollView.contentSize.width, height: headerHeight)
        axisClip.frame = CGRect(x: 0, y: headerHeight, width: axisWidth, height: scrollView.contentSize.height)
        corner.frame = CGRect(x: 0, y: 0, width: axisWidth, height: headerHeight)
        let layout = CurrentWeekScheduleLayout(viewport: scrollView.contentSize)
        if appliedLayout != layout {
            grid.rootView = AnyView(ScheduleWeekGrid(state: state, layout: layout, editor: editor, select: select).environment(\.colorScheme, colorScheme))
            header.rootView = AnyView(ScheduleWeekHeader(state: state, dayWidth: layout.dayWidth, selectWorkday: selectWorkday).environment(\.colorScheme, colorScheme))
            axis.rootView = AnyView(ScheduleWeekTimeAxis(state: state).environment(\.colorScheme, colorScheme))
            corner.rootView = AnyView(DaylightColor.surface(colorScheme: colorScheme).accessibilityHidden(true))
            grid.frame = CGRect(x: 0, y: 0, width: layout.gridWidth, height: CurrentWeekScheduleLayout.gridHeight)
            header.frame.size = CGSize(width: layout.gridWidth, height: headerHeight)
            axis.frame.size = CGSize(width: axisWidth, height: CurrentWeekScheduleLayout.gridHeight)
            appliedLayout = layout
        }
        if needsTodayPosition, layout.viewport.height > 0 {
            scrollView.contentView.scroll(to: layout.todayOrigin(dayIndex: state.todayIndex, minute: state.currentMinute))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            needsTodayPosition = false
        }
        didScroll()
    }

    @objc private func didScroll() {
        let origin = scrollView.contentView.bounds.origin
        header.frame.origin = CGPoint(x: -origin.x, y: 0)
        axis.frame.origin = CGPoint(x: 0, y: -origin.y)
    }
}

final class ScheduleClippingView: NSView {
    override var isFlipped: Bool { true }
    weak var scrollTarget: NSScrollView?
    override func scrollWheel(with event: NSEvent) {
        scrollTarget?.scrollWheel(with: event)
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct ScheduleWeekHeader: View {
    let state: CurrentWeekScheduleState
    let dayWidth: CGFloat
    let selectWorkday: ((SelectedDayPlanDate) -> Void)?
    @State private var explanation: SelectedDayPlanDate?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(state.days) { day in
                Button {
                    if day.isToday || day.date > state.now, let selectWorkday { selectWorkday(day.id) }
                    else { explanation = day.id }
                } label: {
                    VStack(spacing: 7) {
                    Text(state.dateLabel(day.date, template: "EEE")).font(.headline)
                    Text(state.dateLabel(day.date, template: "MMM d")).font(.body)
                    Text(state.workdayLabel(day)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let note = state.dayTimeZoneNote(day) {
                        Label(note, systemImage: "globe").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if day.isToday {
                        Text("TODAY").font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(ScheduleCalendarColor.focus, in: RoundedRectangle(cornerRadius: 6))
                    } else {
                        Color.clear.frame(height: 20)
                    }
                }
                .frame(width: dayWidth, height: CurrentWeekScheduleLayout.headerHeight)
                .background(day.isToday ? ScheduleCalendarColor.focus.opacity(0.055) : .clear)
                .background { if !day.workday.isEnabled { ScheduleNotTrackedPattern() } }
                .overlay(alignment: .top) {
                    if day.isToday { ScheduleCalendarColor.focus.frame(height: 3) }
                }
                .overlay(alignment: .trailing) { Color.primary.opacity(0.08).frame(width: 1) }
                .overlay(alignment: .bottom) { Color.primary.opacity(0.12).frame(height: 1) }
                .clipped()

                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.dayAccessibilityLabel(day, editable: (day.isToday || day.date > state.now) && selectWorkday != nil))
                .accessibilityHint((day.isToday || day.date > state.now) && selectWorkday != nil ? "Edit this date’s Workday" : explanationText(day))
                .help(explanationText(day))
                .accessibilityIdentifier("schedule.current-week.day.\(day.id.storageKey)")
                .popover(isPresented: Binding(get: { explanation == day.id }, set: { if !$0 { explanation = nil } })) {
                    Text(explanationText(day)).padding(18).frame(maxWidth: 320)
                }
            }
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
    }
    private func explanationText(_ day: CurrentWeekScheduleState.Day) -> String {
        if day.isToday {
            return selectWorkday == nil ? "Workday editing is not available here."
                : "Edit today’s Workday. Once it starts, its start stays fixed and its end can move."
        }
        if day.date < state.now { return "Past Workdays can’t be changed." }
        return selectWorkday == nil ? "Workday editing is not available here." : "Edit this date’s Workday. Applies only to this date."
    }

}

private struct ScheduleWeekGrid: View {
    let state: CurrentWeekScheduleState
    let layout: CurrentWeekScheduleLayout
    let editor: ScheduleBlockInspector?
    let select: (SelectedDayPlanDate, Double) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(state.days) { day in
                ZStack(alignment: .topLeading) {
                    if day.isToday { ScheduleCalendarColor.focus.opacity(0.055) }
                    notTrackedRegions(day)
                    rules
                    ForEach(day.plan.blocks) { block in
                        let frame = layout.blockFrame(block)
                        let face = state.blockFace(block, on: day)
                        let editable = state.permitsAuthoring
                            && (ScheduleBlockInspector.isEditable(block, in: day.plan, timeZone: state.timeZone, now: state.now)
                                || ScheduleBlockInspector.isEndEditable(block, in: day.plan, timeZone: state.timeZone, now: state.now))
                        let text = CurrentWeekScheduleLayout.blockText(height: frame.height)
                        ScheduleReadOnlyBlock(block: block, face: face, text: text)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(editor?.original?.id == block.id ? ScheduleCalendarColor.focus : .clear, lineWidth: 2))
                            .frame(width: frame.width, height: frame.height)
                            .clipped()
                            .modifier(ScheduleBlockHelp(text: state.blockHelp(block, on: day, text: text)))
                            .offset(x: frame.minX, y: frame.minY)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(state.blockAccessibilityLabel(block, on: day))
                            .accessibilityIdentifier("schedule.current-week.block.\(block.id)")
                            .focusable(editable)
                            .onKeyPress(.return) {
                                guard editable else { return .ignored }
                                select(day.id, Double(block.startMinute)); return .handled
                            }
                            .accessibilityAddTraits(editable ? [.isButton] : [])
                            .accessibilityAction { if editable { select(day.id, Double(block.startMinute)) } }
                    }
                    if let editor, editor.plan.date == day.id, editor.original == nil,
                       let start = editor.draft.start.minute, let end = editor.draft.endMinute, end > start {
                        let height = CGFloat(end - start) * CurrentWeekScheduleLayout.pointsPerMinute
                        let text = CurrentWeekScheduleLayout.blockText(height: height)
                        VStack(alignment: .leading, spacing: 3) {
                            if text != .none {
                                Text(editor.draft.displayTitle).font(.system(size: text == .smallTitle ? 9 : 11, weight: .medium)).lineLimit(1)
                            }
                            if text == .titleAndTime {
                                Text(ScheduleBlockInspector.timeRange(start, end)).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 6).padding(.vertical, text == .titleAndTime ? 6 : 0)
                        .frame(width: layout.dayWidth - 6, height: height, alignment: text == .titleAndTime ? .topLeading : .leading)
                        .background(ScheduleCalendarColor.focus.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ScheduleCalendarColor.focus, style: StrokeStyle(lineWidth: 1.5, dash: [4, 2])))
                        .clipped().offset(x: 3, y: CGFloat(start) * CurrentWeekScheduleLayout.pointsPerMinute)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .frame(width: layout.dayWidth, height: CurrentWeekScheduleLayout.gridHeight)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { value in
                    select(day.id, Double(value.location.y / CurrentWeekScheduleLayout.pointsPerMinute))
                })
                .clipped()
            }
        }
        .overlay(alignment: .topLeading) {
            Rectangle().fill(.red.opacity(0.65)).frame(height: 1)
                .offset(y: state.currentMinute * CurrentWeekScheduleLayout.pointsPerMinute)
                .accessibilityHidden(true)
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
    }

    private var rules: some View {
        Canvas { context, size in
            for minute in stride(from: 0, through: 1_440, by: 30) {
                let y = CGFloat(minute) * CurrentWeekScheduleLayout.pointsPerMinute
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(.primary.opacity(minute % 60 == 0 ? 0.12 : 0.06)),
                               style: StrokeStyle(lineWidth: 0.7, dash: minute % 60 == 0 ? [] : [3, 2]))
            }
            var edge = Path()
            edge.move(to: CGPoint(x: size.width - 0.5, y: 0))
            edge.addLine(to: CGPoint(x: size.width - 0.5, y: size.height))
            context.stroke(edge, with: .color(.primary.opacity(0.09)), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func notTrackedRegions(_ day: CurrentWeekScheduleState.Day) -> some View {
        if day.workday.isEnabled {
            ScheduleNotTrackedPattern().frame(height: CGFloat(day.workday.startMinute) * CurrentWeekScheduleLayout.pointsPerMinute)
            ScheduleNotTrackedPattern()
                .frame(height: CGFloat(1_440 - day.workday.endMinute) * CurrentWeekScheduleLayout.pointsPerMinute)
                .offset(y: CGFloat(day.workday.endMinute) * CurrentWeekScheduleLayout.pointsPerMinute)
        } else {
            ScheduleNotTrackedPattern()
        }
    }
}

/// Hover text where a block names another authored zone or is too short to
/// show its own time.
private struct ScheduleBlockHelp: ViewModifier {
    let text: String?
    @ViewBuilder func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

private struct ScheduleReadOnlyBlock: View {
    let block: SelectedDayPlanBlock
    let face: CurrentWeekScheduleState.BlockFace
    let text: CurrentWeekScheduleLayout.BlockText
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var color: Color {
        block.kind == .focus ? ScheduleCalendarColor.focus : ScheduleCalendarColor.rest
    }
    private var symbolColor: Color {
        block.kind == .focus ? ScheduleCalendarColor.focusForeground(colorScheme: colorScheme, contrast: contrast) : color
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: text == .none ? 2 : 6)
        // An overlay keeps the first row at the top when the padding below the
        // last row does not fit.
        Color.clear.overlay(alignment: text == .titleAndTime ? .topLeading : .leading) {
            if text != .none { label }
        }
        // Without text, the color alone has to show that a block is here.
        .background(color.opacity(text == .none ? 0.35 : 0.08), in: shape)
        .overlay(shape.stroke(color.opacity(0.5), lineWidth: 0.7))
        .overlay(alignment: .leading) { color.frame(width: 3) }
        .clipShape(shape)
        // Keeps the edges of two blocks in a row apart.
        .padding(.bottom, 1)
    }

    private var label: some View {
        HStack(alignment: text == .titleAndTime ? .top : .center, spacing: 6) {
            Image(systemName: block.kind == .focus ? "briefcase" : "leaf")
                .font(.system(size: text == .smallTitle ? 8 : 13)).foregroundStyle(symbolColor)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(face.title)
                        .font(.system(size: text == .smallTitle ? 9 : 11, weight: .medium)).lineLimit(1)
                    if let badge = face.zoneBadge {
                        // The title truncates first; the zone stays readable.
                        Label(badge, systemImage: "globe")
                            .font(.system(size: text == .smallTitle ? 8 : 9, weight: .semibold)).foregroundStyle(.secondary)
                            .lineLimit(1).fixedSize().layoutPriority(1)
                    }
                }
                if text == .titleAndTime {
                    Text(face.timeLabel)
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, text == .titleAndTime ? 8 : 0)
    }
}

private struct ScheduleWeekTimeAxis: View {
    let state: CurrentWeekScheduleState
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        ZStack(alignment: .topTrailing) {
            ForEach(0..<24) { hour in
                Text(CurrentWeekScheduleState.timeLabel(hour * 60))
                    .font(.callout).padding(.trailing, 12)
                    .offset(y: CGFloat(hour * 60) * CurrentWeekScheduleLayout.pointsPerMinute + (hour == 0 ? 3 : -8))
            }
            HStack(spacing: 4) {
                Text(CurrentWeekScheduleState.timeLabel(Int(state.currentMinute)))
                    .font(.system(size: 11, weight: .medium))
                Circle().frame(width: 6, height: 6)
            }
            .foregroundStyle(.red)
            .padding(.vertical, 2)
            .background(DaylightColor.surface(colorScheme: colorScheme))
            .offset(y: state.currentMinute * CurrentWeekScheduleLayout.pointsPerMinute - 8)
            .accessibilityLabel("Current time, \(CurrentWeekScheduleState.timeLabel(Int(state.currentMinute)))")
        }
        .frame(width: CurrentWeekScheduleLayout.axisWidth, height: CurrentWeekScheduleLayout.gridHeight, alignment: .topTrailing)
        .background(DaylightColor.surface(colorScheme: colorScheme))
    }
}

private struct ScheduleNotTrackedPattern: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.secondary.opacity(0.025)))
            for x in stride(from: -size.height, through: size.width, by: 9) {
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(path, with: .color(.secondary.opacity(0.07)), lineWidth: 0.6)
            }
        }
        .accessibilityHidden(true)
    }
}

// The approved Schedule tokens are violet Focus and green Rest. The older
// Today/ambient palette intentionally remains outside this page.
enum ScheduleCalendarColor {
    static let focus = Color(red: 0.31, green: 0.20, blue: 0.86)
    static let rest = Color(red: 0.43, green: 0.66, blue: 0.33)

    /// Focus as text or a symbol. The violet above is too dark to read on a
    /// dark surface.
    static func focusForeground(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        colorScheme == .dark ? DaylightColor.focus(colorScheme: colorScheme, contrast: contrast) : focus
    }
}
