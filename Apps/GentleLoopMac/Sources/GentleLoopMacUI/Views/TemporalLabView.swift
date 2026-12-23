#if DEBUG
import AppKit
import Observation
import SwiftUI

public struct TemporalLabCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    public init() {}

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Temporal Lab…") {
                openWindow(id: "temporal-lab")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut("t", modifiers: [.command, .option, .control])
        }
    }
}

/// Lazily opens only the Lab store, and only when the Debug window is opened.
public struct TemporalLabWindow: View {
    @State private var session: TemporalLabSession?
    @State private var error: String?
    public init() {}

    public var body: some View {
        Group {
            if let session {
                TemporalLabView(session: session)
            } else {
                VStack(spacing: 16) {
                    Text("TEMPORAL LAB").font(.title.bold())
                    Text(error ?? "Opening isolated Lab data…")
                    if error != nil { Button("Retry", action: open) }
                }
                .padding(32)
                .onAppear(perform: open)
            }
        }
        .frame(minWidth: 800, minHeight: 660)
    }

    private func open() {
        do {
            session = try TemporalLabSession.open()
            error = nil
        } catch {
            self.error = "Lab data could not be opened safely. Existing data is unchanged. \(error)"
        }
    }
}

public struct TemporalLabView: View {
    let session: TemporalLabSession
    @State private var jumpDate: Date
    @State private var name = "My experiment"
    @State private var selectedScenario: UUID?
    @State private var showsClearConfirmation = false
    @State private var isClearingLabData = false
    @State private var legacyMigration = LegacyMigrationLabSession()
    @State private var historyRetention = HistoryRetentionLabSession()
    @State private var lifecycleRecovery: A17LifecycleRecoveryLabSession?
    @State private var lifecycleRecoveryError: String?
    @State private var navigationState = TemporalLabNavigationState()
    @State private var compatibilitySessions = TemporalLabCompatibilitySessionOwner()
    @State private var showsDiagnostics = false
    @State private var feedback = TemporalLabActionFeedbackState()
    @State private var historyDockHeight = TemporalLabDockLayout.initialHeight
    @State private var historyDockDragOrigin: CGFloat?
    @FocusState private var scenarioNameIsFocused: Bool

    public init(session: TemporalLabSession) {
        self.init(session: session, diagnosticsExpandedForTesting: false)
    }

    init(session: TemporalLabSession, diagnosticsExpandedForTesting: Bool) {
        self.init(
            session: session,
            diagnosticsExpandedForTesting: diagnosticsExpandedForTesting,
            historyDockHeightForTesting: nil,
            invalidScenarioNameFeedbackForTesting: false
        )
    }

    init(
        session: TemporalLabSession,
        diagnosticsExpandedForTesting: Bool,
        historyDockHeightForTesting: CGFloat?,
        invalidScenarioNameFeedbackForTesting: Bool
    ) {
        self.session = session
        _jumpDate = State(initialValue: session.clock.read().wallTime)
        _showsDiagnostics = State(initialValue: diagnosticsExpandedForTesting)
        _historyDockHeight = State(initialValue: historyDockHeightForTesting ?? TemporalLabDockLayout.initialHeight)
        if invalidScenarioNameFeedbackForTesting {
            var testFeedback = TemporalLabActionFeedbackState()
            testFeedback.recordInvalidScenarioName()
            _feedback = State(initialValue: testFeedback)
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 10)

            primaryClockBar
                .padding(.horizontal, 20)
                .padding(.bottom, 10)

            if feedback.presentation != nil {
                actionFeedback
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            Divider()

            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    navigationBar { target in
                        navigationState.select(target)
                        withAnimation(.easeInOut(duration: 0.18)) {
                            proxy.scrollTo(target.anchorID, anchor: .top)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)

                    Divider()

                    GeometryReader { geometry in
                        let bottomInset: CGFloat = 8
                        let availableHeight = max(0, geometry.size.height - bottomInset)
                        let dockHeight = TemporalLabDockLayout.constrainedHeight(
                            historyDockHeight,
                            availableHeight: availableHeight,
                            diagnosticsExpanded: showsDiagnostics
                        )
                        VStack(spacing: 0) {
                            // Navigation only scrolls between anchors; the
                            // compatibility panels stay mounted and owned here.
                            ScrollView {
                                VStack(alignment: .leading, spacing: 22) {
                                    scenarioSection.id(TemporalLabNavigationTarget.scenario.anchorID)
                                    todaySection.id(TemporalLabNavigationTarget.today.anchorID)
                                    calendarSection.id(TemporalLabNavigationTarget.calendar.anchorID)
                                    otherLabsAndToolsSection.id(TemporalLabNavigationTarget.otherLabsAndTools.anchorID)
                                }
                                .padding(20)
                            }
                            .accessibilityIdentifier("temporal-lab.content")
                            .frame(
                                minHeight: TemporalLabDockLayout.minimumWorkspaceHeight,
                                maxHeight: .infinity
                            )

                            dockResizeHandle(
                                currentHeight: dockHeight,
                                availableHeight: availableHeight
                            )
                            .padding(.horizontal, 20)

                            executionHistoryDock(
                                dockHeight: dockHeight,
                                availableHeight: availableHeight
                            )
                            .padding(.horizontal, 20)
                            .frame(height: dockHeight)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: availableHeight, alignment: .top)
                        .padding(.bottom, bottomInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .onChange(of: showsDiagnostics) { _, isExpanded in
                            if isExpanded {
                                historyDockHeight = max(historyDockHeight, TemporalLabDockLayout.expandedHeight)
                            }
                        }
                    }
                    .coordinateSpace(name: TemporalLabDockLayout.resizeCoordinateSpace)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 800, minHeight: 660)
        .accessibilityIdentifier("temporal-lab.root")
        .disabled(isClearingLabData)
        .confirmationDialog("Clear all Lab data and saved scenarios?",
                            isPresented: $showsClearConfirmation,
                            titleVisibility: .visible) {
            Button("Clear Lab Data", role: .destructive) {
                isClearingLabData = true
                Task {
                    defer { isClearingLabData = false }
                    do {
                        try await legacyMigration.clearLabData()
                        try await historyRetention.clear()
                        try session.clearLabData()
                        selectedScenario = nil
                        feedback.message = "Lab data cleared. Lab clock returned to Mac time at 1×."
                        feedback.error = nil
                    } catch {
                        feedback.recordFailure(error)
                    }
                }
            }
            .disabled(legacyMigration.isBusy)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes this Lab's sample data and named scenarios. Production data and settings are outside this Lab.")
        }
        .onDisappear {
            compatibilitySessions.close()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("TEMPORAL LAB", systemImage: "clock.badge.checkmark")
                .font(.title.bold()).foregroundStyle(.orange)
            Text("Isolated Lab data · no production reminders · Mac clock unchanged.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var primaryClockBar: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = session.clock.read().wallTime
            clockControls(now: now)
                .onChange(of: now) { _, _ in
                    guard session.isAskFirstScenario,
                          session.awayCoordinator.activeReasons.isEmpty,
                          !session.clock.isPaused else { return }
                    perform { _ = try session.advanceAskFirstAtCurrentTime() }
                }
        }
    }

    private func navigationBar(select: @escaping (TemporalLabNavigationTarget) -> Void) -> some View {
        HStack(spacing: 8) {
            ForEach(TemporalLabNavigationTarget.allCases) { target in
                Button {
                    select(target)
                } label: {
                    Label(target.title, systemImage: target.systemImage)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(navigationState.selection == target ? .orange : .accentColor)
                .accessibilityIdentifier(target.accessibilityIdentifier)
            }
            Spacer(minLength: 0)
        }
        .accessibilityIdentifier("temporal-lab.navigation")
    }

    private var scenarioSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeading("Scenario", subtitle: "Choose or save a fixture, then use native runtime actions at the primary Lab time.")
            scenarioControls
            if !session.isAskFirstScenario {
                runtimeExecutionControls
            }
            M3AskFirstLabPanel(session: session) { loadedAt in
                jumpDate = loadedAt
            }
        }
    }

    private var todaySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeading("Today", subtitle: "Current primary Lab state and the production planned timeline preview.")
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = session.clock.read().wallTime
                VStack(alignment: .leading, spacing: 12) {
                    primaryCurrentState(at: now)
                    if let timeline = session.plannedTimeline(at: now) {
                        GroupBox("Planned preview · production timeline view") {
                            TodayTimelineView(timeline: timeline, timeZoneIdentifier: "GMT")
                                .padding(12)
                        }
                    } else {
                        GroupBox("Planned preview") {
                            Text("Load a scenario to see its planned timeline.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                    }
                }
            }
        }
    }

    private var calendarSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeading("Calendar", subtitle: "The production Schedule Inspector uses the primary Lab repository and clock.")
            TemporalLabScheduleInspectorPanel(session: session)
        }
    }

    private var otherLabsAndToolsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeading("Other Labs & Tools", subtitle: "Compatibility examples and maintenance tools remain available here.")
            Text("A09, A10, A11, A12, A15, A17, A18, A20, A21, A22 and Deadline use independent examples. A18, A20 and A21 use dedicated temporary stores with fixed UTC times. A22 shows detached synthetic snapshots with no timer. The fixed toolbar above controls only the shared primary Lab clock.")
                .font(.callout)
                .foregroundStyle(.secondary)
            M3AutoStartLabPanel(sessionOwner: compatibilitySessions)
            M3TransitionLabPanel(sessionOwner: compatibilitySessions)
            M3ManualActionsLabPanel(sessionOwner: compatibilitySessions)
            M3RestPresentationLabPanel()
            M3DisplayOwnershipLabPanel()
            M3ProtectedRestLabPanel()
            awayLifecycleControls
            lifecycleRecoveryControls
            A18CheckpointLabPanel()
            M3TodayCurrentStatusLabPanel()
            M3TodayTimelineLabPanel()
            M3TodayGoalsLabPanel()
            M3B01ResolutionLabPanel()
            M3DayBoundaryLabPanel()
            M3B04DSTLabPanel()
            TemporalLabDeadlinePanel()
            LegacyMigrationLabPanel(session: legacyMigration)
            HistoryRetentionLabPanel(session: historyRetention)
            HStack {
                Button("Return to Real Time") {
                    perform {
                        try session.returnToRealTimeAndReconcile()
                        feedback.message = "Lab clock follows Mac time at 1×. Lab data and saved scenarios are preserved."
                    }
                }
                .accessibilityIdentifier("temporal-lab.return")
                Spacer()
                Button("Clear Lab Data…", role: .destructive) {
                    showsClearConfirmation = true
                }
                .accessibilityIdentifier("temporal-lab.clear")
                .disabled(legacyMigration.isBusy || historyRetention.isBusy)
            }
        }
    }

    @ViewBuilder
    private var actionFeedback: some View {
        switch feedback.presentation {
        case .operationalError(let text), .scenarioNameValidation(let text):
            actionFeedbackLine(text, systemImage: "exclamationmark.circle.fill", isError: true)
        case .successMessage(let text):
            actionFeedbackLine(text, systemImage: "checkmark.circle", isError: false)
        case nil:
            EmptyView()
        }
    }

    private func actionFeedbackLine(_ text: String, systemImage: String, isError: Bool) -> some View {
        Label {
            Text(text)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(text)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: systemImage)
        }
        .foregroundStyle(isError ? Color.red : Color.secondary)
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("temporal-lab.action-feedback")
    }

    private func sectionHeading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold())
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func primaryCurrentState(at date: Date) -> some View {
        let activeInterval = TemporalLabLayoutData.currentActual(in: session.snapshot, at: date)
        let planned = session.snapshot.plannedOccurrences.first {
            $0.startsAt <= date && date < $0.endsAt
        }

        return GroupBox("Current state · Primary Lab") {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Actual").font(.caption).foregroundStyle(.secondary)
                    Text(activeInterval?.kind.rawValue.capitalized ?? "No active execution")
                        .font(.headline)
                    if let activeInterval {
                        Text("Since \(Self.timestamp(activeInterval.startedAt))")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Planned now").font(.caption).foregroundStyle(.secondary)
                    Text(planned?.kind.rawValue.capitalized ?? "No planned occurrence")
                        .font(.headline)
                    if let planned {
                        Text("\(Self.timestamp(planned.startsAt))–\(Self.timestamp(planned.endsAt))")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var primaryExecutionHistory: [M3ActualInterval] {
        TemporalLabLayoutData.executionHistory(from: session.snapshot)
    }

    private func dockResizeHandle(currentHeight: CGFloat, availableHeight: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.025))
            Capsule()
                .fill(Color.secondary.opacity(0.52))
                .frame(width: 38, height: 3)
        }
        .frame(height: TemporalLabDockLayout.splitterHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(
                minimumDistance: 2,
                coordinateSpace: .named(TemporalLabDockLayout.resizeCoordinateSpace)
            )
                .onChanged { value in
                    if historyDockDragOrigin == nil {
                        historyDockDragOrigin = currentHeight
                    }
                    historyDockHeight = TemporalLabDockLayout.draggedHeight(
                        historyDockDragOrigin ?? currentHeight,
                        verticalTranslation: value.translation.height,
                        availableHeight: availableHeight,
                        diagnosticsExpanded: showsDiagnostics
                    )
                }
                .onEnded { _ in historyDockDragOrigin = nil }
        )
        .accessibilityElement()
        .accessibilityLabel("Resize execution history dock")
        .accessibilityValue("\(Int(currentHeight)) points")
        .accessibilityAdjustableAction { direction in
            let delta: CGFloat
            switch direction {
            case .increment: delta = TemporalLabDockLayout.adjustmentStep
            case .decrement: delta = -TemporalLabDockLayout.adjustmentStep
            @unknown default: return
            }
            adjustHistoryDockHeight(by: delta, currentHeight: currentHeight, availableHeight: availableHeight)
        }
        .accessibilityIdentifier("temporal-lab.dock.splitter")
        .help("Drag up or down to resize the dock. Use the minus or plus buttons to adjust it without dragging.")
    }

    private func adjustHistoryDockHeight(by delta: CGFloat, currentHeight: CGFloat, availableHeight: CGFloat) {
        historyDockHeight = TemporalLabDockLayout.adjustedHeight(
            currentHeight,
            by: delta,
            availableHeight: availableHeight,
            diagnosticsExpanded: showsDiagnostics
        )
    }

    private func executionHistoryDock(dockHeight: CGFloat, availableHeight: CGFloat) -> some View {
        GroupBox {
            GeometryReader { geometry in
                let hasHistory = !primaryExecutionHistory.isEmpty
                let historyHeight = TemporalLabDockLayout.historyViewportHeight(
                    availableContentHeight: geometry.size.height,
                    diagnosticsExpanded: showsDiagnostics,
                    hasHistory: hasHistory
                )
                VStack(alignment: .leading, spacing: 8) {
                    if hasHistory {
                        ScrollView(.vertical) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(primaryExecutionHistory, id: \.executionID) { interval in
                                    HStack(spacing: 10) {
                                        Text(interval.kind.rawValue.capitalized).bold()
                                        Text("\(Self.timestamp(interval.startedAt))–\(interval.endedAt.map(Self.timestamp) ?? "open")")
                                        Spacer(minLength: 0)
                                        Text("…\(interval.executionID.uuidString.suffix(6))")
                                            .foregroundStyle(.secondary)
                                    }
                                    .font(.caption.monospaced())
                                    .accessibilityIdentifier("temporal-lab.history-\(interval.executionID.uuidString)")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: historyHeight)
                    } else {
                        Text("No execution intervals recorded in the primary Lab.")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    DisclosureGroup("Diagnostics and store scope", isExpanded: $showsDiagnostics) {
                        if showsDiagnostics {
                            ScrollView(.vertical) {
                                diagnostics(at: session.clock.read().wallTime)
                                    .padding(.top, 5)
                            }
                            .frame(height: TemporalLabDockLayout.diagnosticsViewportHeight(
                                availableContentHeight: geometry.size.height,
                                historyViewportHeight: historyHeight,
                                hasHistory: hasHistory
                            ))
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.diagnostics")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } label: {
            HStack {
                Text("Execution history")
                Text("Primary Lab · read only · \(primaryExecutionHistory.count)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    adjustHistoryDockHeight(
                        by: -TemporalLabDockLayout.adjustmentStep,
                        currentHeight: dockHeight,
                        availableHeight: availableHeight
                    )
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .help("Reduce execution history dock height")
                .accessibilityLabel("Reduce execution history dock height")
                .accessibilityIdentifier("temporal-lab.dock.reduce")
                .disabled(dockHeight <= TemporalLabDockLayout.minimumHeight(diagnosticsExpanded: showsDiagnostics))

                Button {
                    adjustHistoryDockHeight(
                        by: TemporalLabDockLayout.adjustmentStep,
                        currentHeight: dockHeight,
                        availableHeight: availableHeight
                    )
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .help("Increase execution history dock height")
                .accessibilityLabel("Increase execution history dock height")
                .accessibilityIdentifier("temporal-lab.dock.increase")
                .disabled(dockHeight >= TemporalLabDockLayout.maximumAllowedHeight(
                    availableHeight: availableHeight,
                    diagnosticsExpanded: showsDiagnostics
                ))
            }
        }
        .accessibilityIdentifier("temporal-lab.execution-history")
    }

    private func clockControls(now: Date) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(Self.timestamp(now)).font(.title2.monospacedDigit())
                        .accessibilityIdentifier("temporal-lab.time")
                    Spacer()
                    Text(session.clock.isPaused ? "PAUSED" : "RUNNING \(session.clock.speed.rawValue)×")
                        .font(.caption.bold()).foregroundStyle(.secondary)
                }
                HStack {
                    Button(session.clock.isPaused ? "Run Lab Clock" : "Pause Lab Clock") {
                        session.clock.setPaused(!session.clock.isPaused)
                    }
                    .accessibilityIdentifier("temporal-lab.pause")
                    ForEach([1, 60, 300], id: \.self) { seconds in
                        Button(seconds == 1 ? "+1s" : "+\(seconds / 60)m") {
                            perform { try session.stepClock(seconds: Double(seconds)) }
                        }
                        .accessibilityIdentifier("temporal-lab.step-\(seconds)")
                    }
                    Spacer()
                    Picker("Speed", selection: Binding(
                        get: { session.clock.speed }, set: { session.clock.setSpeed($0) }
                    )) {
                        ForEach(TemporalLabClock.Speed.allCases, id: \.self) { speed in
                            Text("\(speed.rawValue)×").tag(speed)
                        }
                    }
                    .pickerStyle(.segmented).frame(width: 210)
                }
                HStack {
                    DatePicker("Jump to (UTC)", selection: $jumpDate,
                               displayedComponents: [.date, .hourAndMinute])
                        .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
                        .labelsHidden()
                        .accessibilityLabel("Jump date and time in UTC")
                    Button("Jump") { perform { try session.jumpClock(toMinutePrecision: jumpDate) } }
                    Button("Jump to Next Boundary") { perform { try session.jumpToNextBoundaryAndReconcile() } }
                        .disabled(session.nextBoundary == nil)
                        .accessibilityIdentifier("temporal-lab.next-boundary")
                    Spacer()
                    Text("UTC").foregroundStyle(.secondary)
                }
                Text("Step and Jump pause the Lab clock. Speed takes effect when running. The Mac clock is never changed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
        } label: {
            HStack(spacing: 12) {
                Label(TemporalLabClockScope.primaryLab.title, systemImage: "clock")
                Text(TemporalLabClockScope.primaryLab.toolbarDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func diagnostics(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Primary Lab identity: \(session.identity.uuidString)")
            Text("Primary Lab store: \(session.storePath)")
            Text("Active execution ID: \(session.snapshot.runtime?.activeExecutionID?.uuidString ?? "None")")
            Text("Planned: \(session.snapshot.plannedOccurrences.count) · Execution history: \(session.snapshot.actualIntervals.count) · Lifecycle evidence: \(session.snapshot.lifecycleIntervals.count)")

            ForEach(session.snapshot.plannedOccurrences, id: \.occurrenceID) { plan in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(plan.kind.rawValue.capitalized) · \(Self.timestamp(plan.startsAt)) → \(Self.timestamp(plan.endsAt))\(plan.startsAt <= date && date < plan.endsAt ? " · at virtual time" : "")")
                    Text("Occurrence \(plan.occurrenceID) · revision \(plan.planRevision)")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(session.snapshot.lifecycleIntervals, id: \.intervalID) { interval in
                Text("Lifecycle · \(interval.kind.rawValue): \(interval.reasonCode)")
            }
            Text(session.isAskFirstScenario
                 ? "In A08, advancing time applies Ask First at planned boundaries. It can close or start Actual executions, but it does not backfill missed intervals or start an unanswered occurrence. The production timeline's Observed lane remains empty in this Lab slice."
                 : "Only explicit Lab actions change Actual records. Advancing time moves the planned preview; it never invents execution transitions. The production timeline's Observed lane remains empty in this Lab slice.")
                .foregroundStyle(.secondary)
        }
        .font(.caption.monospaced())
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var scenarioControls: some View {
        GroupBox("Named scenarios") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Load Foundation Sample") {
                        perform {
                            try session.loadFoundationSample()
                            jumpDate = session.clock.read().wallTime
                        feedback.message = "Foundation sample loaded at 09:10 UTC, paused. Saved scenarios are preserved."
                        }
                    }
                    Text("Replaces current Lab data with two planned blocks and one fixed Actual record.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Scenario name", text: $name)
                        .focused($scenarioNameIsFocused)
                        .onChange(of: name) { _, updatedName in
                            feedback.scenarioNameDidChange(to: updatedName)
                        }
                        .accessibilityIdentifier("temporal-lab.scenario-name")
                    Button("Save Scenario", action: saveScenario)
                }
                HStack {
                    Picker("Saved", selection: $selectedScenario) {
                        Text("Select a scenario").tag(UUID?.none)
                        ForEach(session.scenarios) { scenario in
                            Text(scenario.name).tag(Optional(scenario.id))
                        }
                    }
                    Button("Load Scenario") {
                        if let selectedScenario {
                            perform {
                                try session.loadScenario(id: selectedScenario)
                                jumpDate = session.clock.read().wallTime
                                feedback.message = "Saved scenario restored in the Lab."
                            }
                        }
                    }
                    .disabled(selectedScenario == nil)
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private var lifecycleRecoveryControls: some View {
        if let lifecycleRecovery {
            A17LifecycleRecoveryPanel(session: lifecycleRecovery)
        } else {
            GroupBox("Lifecycle Recovery · A17") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Open a separate synthetic recovery example. The current Lab scenario is preserved.")
                        .font(.callout)
                    Button("Open A17 Recovery Example") {
                        do {
                            lifecycleRecovery = try A17LifecycleRecoveryLabSession.open()
                            lifecycleRecoveryError = nil
                        } catch {
                            lifecycleRecoveryError = "Could not open the A17 example: \(error)"
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.a17-open")
                    if let lifecycleRecoveryError {
                        Text(lifecycleRecoveryError).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var runtimeExecutionControls: some View {
        GroupBox("Runtime execution · native Lab") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Load Fresh Native Scenario") {
                        perform {
                            try session.loadRuntimeExecutionSample()
                            jumpDate = session.clock.read().wallTime
                            feedback.message = "Fresh native runtime loaded at 09:00 UTC. No Actual is open; choose an action at the explicit virtual time."
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-load")
                    Text("Creates a new native runtime with Focus and Rest occurrences, no compatibility session payload, and no Actual history.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Button("Load A03 Contract Scenario") {
                        perform {
                            try session.loadRuntimeContractSample()
                            jumpDate = session.clock.read().wallTime
                            feedback.message = "A03 contract scenario loaded at 09:00:01 UTC with a persisted Idle interval."
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-contract-load")
                    Text("Starts from an explicit persisted Idle row so the temporary/manual and tracking-end contract can be checked.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Load A16 Multi-day Scenario") {
                        perform {
                            try session.loadAwayLifecycleSample(focusWithPending: false)
                            jumpDate = session.clock.read().wallTime
                            feedback.message = "Two ordinary GMT Workdays loaded in the isolated native Lab. Start Focus, Rest or Idle, then simulate definite Away signals."
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.a16-load")
                    Button("Load Focus + Pending Scenario") {
                        perform {
                            try session.loadAwayLifecycleSample(focusWithPending: true)
                            jumpDate = session.clock.read().wallTime
                            feedback.message = "Extended Focus and its versioned Pending loaded. Away should interrupt it without a missed outcome."
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.a16-pending-load")
                    Text("Both A16 fixtures use two valid Workdays and an isolated native runtime.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Button("Start Focus") {
                        runRuntimeAction(
                            target: .focus,
                            plannedOccurrenceID: session.manualPlannedOccurrenceID(for: .focus)
                        )
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-focus")
                    Button("Start Rest") {
                        runRuntimeAction(
                            target: .rest,
                            plannedOccurrenceID: session.manualPlannedOccurrenceID(for: .rest)
                        )
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-rest")
                    Button("Set Idle") {
                        runRuntimeAction(target: .idle, plannedOccurrenceID: nil)
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-idle")
                    Button("Start Temporary Focus") {
                        runRuntimeRequest(.manualSwitch(
                            target: .focus,
                            plannedOccurrenceID: nil
                        ))
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-temporary-focus")
                    Button("Apply Tracking End Boundary") {
                        runRuntimeRequest(.leaveTracking)
                    }
                    .accessibilityIdentifier("temporal-lab.runtime-tracking-end")
                }
                .disabled(!session.canRunNativeRuntimeActions)

                if let inspector = session.runtimeInspector {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Current state: \(inspector.currentState?.rawValue.capitalized ?? "No active interval")")
                            .font(.subheadline.bold())
                        Text("Projection: \(Self.projectionLabel(inspector.projection))")
                        Text("Current occurrence: \(inspector.currentOccurrenceID?.uuidString ?? "Unbound")")
                        Text("Current execution: \(inspector.currentExecutionID?.uuidString ?? "None")")
                        if let action = inspector.lastAction {
                            Text("Last action: \(action.targetKind?.rawValue.capitalized ?? "End") · \(action.id.uuidString)")
                            Text("Action execution: \(action.executionID?.uuidString ?? "None") at \(Self.timestamp(action.transition.at))")
                        } else {
                            Text("Last action: None")
                        }
                    }
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                } else {
                    Text("Load the fresh native scenario to enable this action path.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Runtime actions use the explicit virtual time. Focus, Rest and Idle actions are serialized with the same Away coordinator used by the system boundary adapter.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
        }
    }

    private var awayLifecycleControls: some View {
        GroupBox("A16 definite Away · isolated Lab simulation") {
            VStack(alignment: .leading, spacing: 10) {
                Text("These controls send typed lock, machine sleep, display sleep and switched-session events through the real coordinator and atomic repository command. They do not signal macOS or the compatibility live runtime.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Active reasons: \(session.awayCoordinator.sortedActiveReasons.map(\.rawValue).joined(separator: ", ").isEmpty ? "None" : session.awayCoordinator.sortedActiveReasons.map(\.rawValue).joined(separator: ", "))")
                    .font(.caption.monospaced())
                Text("Away lifecycle: \(session.awayCoordinator.lifecycleIntervalID?.uuidString ?? "None")")
                    .font(.caption.monospaced())
                ForEach(M3AwayReason.allCases, id: \.self) { reason in
                    HStack {
                        Text(Self.awayReasonLabel(reason)).frame(width: 180, alignment: .leading)
                        Button("Begin") {
                            perform { try session.changeAwayReason(reason, isActive: true) }
                        }
                        .disabled(session.awayCoordinator.activeReasons.contains(reason))
                        Button("Return") {
                            perform { try session.changeAwayReason(reason, isActive: false) }
                        }
                        .disabled(!session.awayCoordinator.activeReasons.contains(reason))
                    }
                    .accessibilityIdentifier("temporal-lab.a16-\(reason.rawValue)")
                }
                HStack {
                    Button("Reconcile Workday Edges") {
                        perform { try session.reconcileAwayWorkdayEdges() }
                    }
                    .accessibilityIdentifier("temporal-lab.a16-workday-edges")
                    .disabled(session.awayCoordinator.activeReasons.isEmpty)
                    let pending = try? M3PendingPayload.current(in: session.snapshot.actionEvents)
                    Text("Pending: \(pending?.status.rawValue ?? "None") · Away Actual slices: \(session.snapshot.actualIntervals.filter { $0.kind == .away }.count)")
                        .font(.caption.monospaced())
                }
                Text("On final return, the coordinator closes Away and selects only the current Focus, On-screen Rest, Idle gap, or no Actual outside Workday. Advancing across tracking edges splits Away Actual while retaining one lifecycle row.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
        }
    }

    private static func awayReasonLabel(_ reason: M3AwayReason) -> String {
        switch reason {
        case .locked: "Lock"
        case .machineSleeping: "Whole-machine sleep"
        case .displaySleeping: "Display sleep"
        case .switchedAwayFromThisSession: "Switched away from this session"
        }
    }

    private func runRuntimeAction(target: M3ActualKind, plannedOccurrenceID: UUID?) {
        switch target {
        case .focus:
            runRuntimeRequest(.manualSwitch(
                target: .focus,
                plannedOccurrenceID: plannedOccurrenceID
            ))
        case .rest:
            runRuntimeRequest(.manualSwitch(
                target: .rest,
                plannedOccurrenceID: plannedOccurrenceID
            ))
        case .idle:
            runRuntimeRequest(.syncTrackedState(
                target: .idle,
                plannedOccurrenceID: nil
            ))
        case .away, .unavailable, .unknown:
            feedback.error = "Lab lifecycle actions are provided by later producers."
            feedback.message = nil
        }
    }

    private func runRuntimeRequest(_ request: M3RuntimeRequest) {
        perform {
            let action = try session.prepareRuntimeAction(request)
            _ = try session.applyRuntimeAction(action)
            feedback.message = "\(action.targetKind?.rawValue.capitalized ?? "Tracking end") committed at \(Self.timestamp(action.transition.at))."
        }
    }

    private static func projectionLabel(_ projection: M3RuntimeProjection?) -> String {
        switch projection {
        case let .tracked(kind): kind.rawValue.capitalized
        case .notTracked: "Not tracked"
        case .uninitialized: "Not started"
        case nil: "Unavailable"
        }
    }

    private func saveScenario() {
        do {
            try session.saveScenario(named: name)
            selectedScenario = session.scenarios.last?.id
            feedback.scenarioSaveSucceeded(
                message: "Saved current Lab data, virtual time, speed and pause state."
            )
        } catch TemporalLabStorageError.invalidScenarioName {
            feedback.recordInvalidScenarioName()
            scenarioNameIsFocused = true
        } catch {
            feedback.recordFailure(error)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            feedback.actionSucceeded()
        } catch {
            feedback.recordFailure(error)
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        return formatter.string(from: date)
    }
}
#endif
