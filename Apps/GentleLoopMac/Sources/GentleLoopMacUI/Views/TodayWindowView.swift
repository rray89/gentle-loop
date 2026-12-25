import Foundation
import SwiftUI

import GentleLoopCore

public enum MainNavigationDestination: Hashable, Sendable {
    case today
    case schedule
    case insights

    public static func appLaunchDestination(
        isFixtureHost: Bool
    ) -> Self {
        isFixtureHost ? .today : .schedule
    }
}

struct TodayWindowNavigationState: Equatable, Sendable {
    var selection: MainNavigationDestination
    var scheduleBaseConfiguration: GentleLoopConfiguration
    var scheduleDraft: GentleLoopConfigurationDraft
    var scheduleIsSaving = false

    init(
        configuration: GentleLoopConfiguration,
        initialDestination: MainNavigationDestination
    ) {
        selection = initialDestination
        scheduleBaseConfiguration = configuration
        scheduleDraft = GentleLoopConfigurationDraft(configuration)
    }

    mutating func select(_ destination: MainNavigationDestination) {
        guard !scheduleIsSaving else {
            return
        }
        selection = destination
    }

    mutating func reconcile(
        with configuration: GentleLoopConfiguration
    ) {
        guard scheduleBaseConfiguration != configuration else {
            return
        }
        scheduleDraft = scheduleDraft.rebasingScheduleEdits(
            from: scheduleBaseConfiguration,
            onto: configuration
        )
        scheduleBaseConfiguration = configuration
    }
}

public struct TodayWindowView: View {
    private let state: TodayWindowViewState
    private let configuration: GentleLoopConfiguration
    private let makeInsightsState: () -> InsightsViewState?
    private let makeHistoryCSV: () -> String
    private let send: (AppAction) -> Void
    private let saveConfiguration:
        @MainActor (GentleLoopConfiguration) async throws -> Void
    private let reloadConfiguration: @MainActor () async throws -> Void
    private let adoptCommittedConfiguration:
        @MainActor (GentleLoopConfiguration) async -> Void
    private let makeID: () -> UUID
    private let planCommandService: PlanCommandService?
    private let futureWorkdayService: FutureWorkdayService?
    private let selectedDayReminder: SelectedDayPlanReminderCoordinator?
    private let planTimeZone: TimeZone?
    private let refreshPlanAuthority: @MainActor () -> Bool
    private let scheduleInitialDate: Date
    private let scheduleClock: (() -> Date)?
    private let onScheduleChanged: (@MainActor () -> Void)?
    private let executionStatus: ScheduleExecutionStatusSource?
    private let remindersPause: RemindersPausedTodayStore?
    private let scheduledExecutor: ScheduledPlanExecutor?

    #if DEBUG
    @Environment(\.gentleLoopFounderEditionOverride)
    private var founderEditionOverride
    #endif
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.accessibilityReduceTransparency)
    private var systemReduceTransparency
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride
    @Environment(\.gentleLoopReduceTransparencyOverride)
    private var reduceTransparencyOverride
    @ScaledMetric(relativeTo: .largeTitle)
    private var remainingNumberSize: CGFloat = 64
    @State private var navigation: TodayWindowNavigationState
    @State private var scheduleInspector = ScheduleInspectorSession()
    @State private var showsInsightDefinitions = false

    public init(
        state: TodayWindowViewState,
        insightsState:
            @escaping () -> InsightsViewState? = { nil },
        historyCSV: @escaping () -> String = { "" },
        configuration: GentleLoopConfiguration,
        send: @escaping (AppAction) -> Void,
        saveConfiguration:
            @escaping @MainActor
            (GentleLoopConfiguration) async throws -> Void,
        reloadConfiguration: @escaping @MainActor () async throws -> Void = {},
        adoptCommittedConfiguration:
            @escaping @MainActor (GentleLoopConfiguration) async -> Void = { _ in },
        makeID: @escaping () -> UUID = UUID.init,
        planCommandService: PlanCommandService? = nil,
        futureWorkdayService: FutureWorkdayService? = nil,
        selectedDayReminder: SelectedDayPlanReminderCoordinator? = nil,
        planTimeZone: TimeZone? = nil,
        refreshPlanAuthority: @escaping @MainActor () -> Bool = { false },
        scheduleInitialDate: Date = Date(),
        scheduleClock: (() -> Date)? = nil,
        initialDestination: MainNavigationDestination = .today,
        onScheduleChanged: (@MainActor () -> Void)? = nil,
        executionStatus: ScheduleExecutionStatusSource? = nil,
        remindersPause: RemindersPausedTodayStore? = nil,
        scheduledExecutor: ScheduledPlanExecutor? = nil
    ) {
        self.state = state
        makeInsightsState = insightsState
        makeHistoryCSV = historyCSV
        self.configuration = configuration
        self.send = send
        self.saveConfiguration = saveConfiguration
        self.reloadConfiguration = reloadConfiguration
        self.adoptCommittedConfiguration = adoptCommittedConfiguration
        self.makeID = makeID
        self.planCommandService = planCommandService
        self.futureWorkdayService = futureWorkdayService
        self.selectedDayReminder = selectedDayReminder
        self.planTimeZone = planTimeZone
        self.refreshPlanAuthority = refreshPlanAuthority
        self.scheduleInitialDate = scheduleInitialDate
        self.scheduleClock = scheduleClock
        self.onScheduleChanged = onScheduleChanged
        self.executionStatus = executionStatus
        self.remindersPause = remindersPause
        self.scheduledExecutor = scheduledExecutor
        _navigation = State(
            initialValue: TodayWindowNavigationState(
                configuration: configuration,
                initialDestination: initialDestination
            )
        )
    }

    public var body: some View {
        HStack(spacing: 0) {
            navigationSidebar

            switch navigation.selection {
            case .today:
                if let scheduled = state.scheduled {
                    TodayScheduledView(
                        state: scheduled,
                        executionStatus: executionStatus,
                        remindersPause: remindersPause,
                        timeZone: planTimeZone ?? .autoupdatingCurrent,
                        readClock: scheduleClock ?? Date.init,
                        onAction: { perform($0, owner: scheduled.currentOwner) }
                    )
                } else {
                    todayDetail
                }
            case .schedule:
                VStack(spacing: 0) {
                if ScheduleExecutionStatusSection.displayedStatus(
                    source: executionStatus?.status,
                    pausedToday: remindersPause?.isPausedToday == true
                ) != nil {
                    ScheduleExecutionStatusSection(
                        source: executionStatus, remindersPause: remindersPause,
                        timeZone: planTimeZone ?? .autoupdatingCurrent
                    )
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    Divider()
                }
                CurrentWeekScheduleView(
                    service: planCommandService, workdayService: futureWorkdayService,
                    timeZoneIdentifier: CurrentWeekScheduleView.gridTimeZoneIdentifier(
                        configuration: configuration, workdayService: futureWorkdayService,
                        planTimeZone: planTimeZone, fallback: state.status.timeZoneIdentifier),
                    now: scheduleInitialDate,
                    readClock: scheduleClock,
                    reloadToken: configuration.revision,
                    onPlanChanged: {
                        try? selectedDayReminder?.refresh()
                        onScheduleChanged?()
                        Task { try? await reloadConfiguration() }
                    },
                    onWorkdayCommitted: { committed in
                        try? selectedDayReminder?.refresh()
                        onScheduleChanged?()
                        Task {
                            await Self.deliverWorkdayCommit(
                                committed,
                                adopt: adoptCommittedConfiguration,
                                reload: reloadConfiguration
                            )
                        }
                    },
                    refreshPlanAuthority: refreshPlanAuthority,
                    inspectorSession: scheduleInspector
                )
                }
            case .insights:
                if let insightsState = makeInsightsState() {
                    InsightsView(
                        state: insightsState,
                        makeCSV: makeHistoryCSV,
                        send: send
                    )
                } else {
                    ContentUnavailableView(
                        L10n.string("insights.no_data"),
                        systemImage: "chart.bar"
                    )
                }
            }
        }
        .frame(minWidth: 860, minHeight: 640)
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityElement(children: .contain)
        .sheet(isPresented: $showsInsightDefinitions) {
            InsightDefinitionsView {
                showsInsightDefinitions = false
            }
        }
        .onChange(of: configuration) { _, newValue in
            navigation.reconcile(with: newValue)
        }
    }

    /// The Schedule Workday sheet's hand-off to Settings: adopt that save's
    /// own committed result, then reconcile. One sequence, so delivery never
    /// depends on how separate tasks are scheduled, and a failed reload can
    /// no longer leave Settings on the superseded revision.
    @MainActor
    static func deliverWorkdayCommit(
        _ committed: GentleLoopConfiguration,
        adopt: @MainActor (GentleLoopConfiguration) async -> Void,
        reload: @MainActor () async throws -> Void
    ) async {
        await adopt(committed)
        try? await reload()
    }

    /// The run's own Rest and its prompts belong to the scheduled executor;
    /// a timer started by hand is the store's, as in the menu-bar panel.
    private func perform(_ action: M3TodayCurrentAction, owner: TodayScheduledViewState.CurrentOwner) {
        switch action.intent {
        case .startPending, .skipPending:
            scheduledExecutor?.perform(action)
        case .restNow:
            send(.startRest)
        case .endTemporary:
            send(.endCurrentPhase)
        case .focusNow:
            // Offered on a run's Rest (never on its Focus), or on no run at all.
            if owner == .run { scheduledExecutor?.perform(action) } else { send(.startFocus) }
        case .onScreenRest, .offScreenRest:
            if owner == .run { scheduledExecutor?.perform(action) } else { send(.showBreakPresentation) }
        case .hidePending:
            break
        }
    }

    private var isFounderEdition: Bool {
        #if DEBUG
        return GentleLoopDataEdition.showsFounder(override: founderEditionOverride)
        #else
        return GentleLoopDataEdition.showsFounder(override: nil)
        #endif
    }

    private var navigationSidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                // The selected app-icon shape, in Focus and Rest colors.
                GentleLoopBrandMarkView()
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.string("app.name"))
                        .font(.headline)
                        .accessibilityLabel(GentleLoopLocalization.appName(
                            for: isFounderEdition ? .founder : .standard))
                        .accessibilityIdentifier(AccessibilityID.todayAppName)
                    if isFounderEdition {
                        // Already in the name's accessibility label.
                        Text(L10n.string("edition.founder.uppercase"))
                            .font(.caption2.bold())
                            .tracking(0.7)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 18)

            navigationButton(
                .today,
                titleKey: "nav.today",
                systemImage: "sun.max"
            )
            navigationButton(
                .schedule,
                titleKey: "nav.schedule",
                systemImage: "calendar"
            )

            Spacer()

            Divider()

            Button {
                if navigation.selection == .schedule {
                    scheduleInspector.requestDeparture { send(.openSettings) }
                } else {
                    send(.openSettings)
                }
            } label: {
                Label(
                    L10n.string("settings.title"),
                    systemImage: "gearshape"
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .disabled(navigation.scheduleIsSaving)
            .accessibilityIdentifier(AccessibilityID.navSettings)
        }
        .padding(.vertical, 18)
        .frame(width: 196)
        .background(sidebarBackground)
    }

    private func navigationButton(
        _ destination: MainNavigationDestination,
        titleKey: String,
        systemImage: String
    ) -> some View {
        Button {
            guard destination != navigation.selection, !navigation.scheduleIsSaving else { return }
            if navigation.selection == .schedule {
                scheduleInspector.requestDeparture { navigation.select(destination) }
            } else {
                navigation.select(destination)
            }
        } label: {
            Label(L10n.string(titleKey), systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(
            navigation.selection == destination
                ? .primary
                : .secondary
        )
        .background(
            navigation.selection == destination
                ? DaylightColor.lilac.opacity(0.16)
                : Color.clear,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .padding(.horizontal, 8)
        .disabled(navigation.scheduleIsSaving)
        .accessibilityAddTraits(
            navigation.selection == destination ? .isSelected : []
        )
        .accessibilityIdentifier(
            navigationIdentifier(destination)
        )
    }

    private func navigationIdentifier(
        _ destination: MainNavigationDestination
    ) -> String {
        switch destination {
        case .today:
            AccessibilityID.navToday
        case .schedule:
            AccessibilityID.navSchedule
        case .insights:
            AccessibilityID.navInsights
        }
    }

    private var todayDetail: some View {
        VStack(spacing: 0) {
            header

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.string("today.workday.title"))
                            .font(.headline)
                        Text(L10n.string("today.workday.subtitle"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        showsInsightDefinitions = true
                    } label: {
                        Label(
                            L10n.string("insights.definitions"),
                            systemImage: "info.circle"
                        )
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(
                        AccessibilityID.todayDefinitions
                    )

                    if state.status.isPreview {
                        Label(
                            L10n.string("preview.data"),
                            systemImage: "sparkles"
                        )
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            previewBadgeBackground,
                            in: Capsule()
                        )
                    }
                }

                TodayTimelineView(
                    timeline: state.timeline,
                    timeZoneIdentifier: state.status.timeZoneIdentifier
                )
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 24)
            .background(
                DaylightColor.surface(colorScheme: colorScheme)
            )
        }
        .accessibilityIdentifier(AccessibilityID.todayRoot)
    }

    private var header: some View {
        ZStack {
            DaylightCurrentSceneView(
                snapshot: state.ambientSnapshot
            )

            VStack(alignment: .leading, spacing: 0) {
                Text(L10n.string("today.title"))
                    .font(.largeTitle.weight(.light))
                    .padding(.bottom, 28)

                Text(phaseTitle)
                    .font(.headline)
                    .foregroundStyle(phaseColor)

                if
                    state.status.phase == .focus
                        || state.status.phase == .focusPending
                        || state.status.phase == .breakPending
                        || state.status.phase == .rest
                {
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(
                            state.status.remainingMinutes.formatted(
                                .number.locale(.autoupdatingCurrent)
                            )
                        )
                            .font(.system(
                                size: remainingNumberSize,
                                weight: .ultraLight
                            ))
                            .monospacedDigit()
                        Text(L10n.string("duration.minutes.unit.short"))
                            .font(.title.weight(.light))
                    }
                    .padding(.top, 2)
                } else {
                    Text(
                        state.status.phase == .paused
                            ? state.status.showsHistoryDeletedNotice
                                ? L10n.string("history.deleted.status")
                                : L10n.string("today.paused_headline")
                            : L10n.string("today.ready_headline")
                    )
                    .font(.largeTitle.weight(.light))
                    .padding(.vertical, 14)
                }

                Text(transitionDescription)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                    .accessibilityIdentifier(
                        AccessibilityID.todayNextEvent
                    )

                if let protectionDelay = state.status.protectionDelay {
                    ProtectionDelayNotice(
                        state: protectionDelay,
                        timeZoneIdentifier:
                            state.status.timeZoneIdentifier
                    )
                    .frame(maxWidth: 430, alignment: .leading)
                    .padding(.top, 12)
                }

                if
                    let protectionSuppression =
                        state.status.protectionSuppression
                {
                    ProtectionSuppressionNotice(
                        state: protectionSuppression,
                        dismiss: {
                            send(.dismissProtectionSuppression)
                        }
                    )
                    .frame(maxWidth: 430, alignment: .leading)
                    .padding(.top, 12)
                }

                if !state.status.controls.isEmpty {
                    adaptiveHeaderControls
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            DaylightColor.surface(colorScheme: colorScheme)
                                .opacity(0.9),
                            in: RoundedRectangle(
                                cornerRadius: 12,
                                style: .continuous
                            )
                        )
                        .padding(.top, 18)
                }

                Spacer()
            }
            .padding(.leading, 64)
            .padding(.top, 36)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 360)
    }

    private var phaseTitle: String {
        switch state.status.phase {
        case .ready:
            L10n.string("phase.ready")
        case .focus:
            L10n.string("phase.focus")
        case .focusPending:
            L10n.string("phase.focus_pending")
        case .breakPending:
            L10n.string("phase.break_pending")
        case .rest:
            L10n.string("phase.rest")
        case .paused:
            L10n.string("phase.paused")
        }
    }

    private var phaseColor: Color {
        state.status.phase == .rest
            || state.status.phase == .breakPending
            ? DaylightColor.rest(
                colorScheme: colorScheme,
                contrast: contrast
            )
            : DaylightColor.focus(
                colorScheme: colorScheme,
                contrast: contrast
            )
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    private var previewBadgeBackground: AnyShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(DaylightColor.surface(colorScheme: colorScheme))
            : AnyShapeStyle(.thinMaterial)
    }

    private var sidebarBackground: AnyShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(DaylightColor.surface(colorScheme: colorScheme))
            : AnyShapeStyle(.ultraThinMaterial)
    }

    private var transitionDescription: String {
        guard let transition = state.status.nextTransition else {
            return state.status.phase == .paused
                ? L10n.string("status.resume_when_ready")
                : L10n.string("status.start_interval")
        }
        let formatted = timeFormatter.string(from: transition.at)
        switch transition.destination {
        case .rest:
            return L10n.format(
                "transition.rest_at",
                arguments: [formatted]
            )
        case .focus:
            return L10n.format(
                "transition.focus_at",
                arguments: [formatted]
            )
        case .end:
            return L10n.format(
                "transition.ends_at",
                arguments: [formatted]
            )
        }
    }

    @ViewBuilder
    private func headerControl(_ control: StatusControl) -> some View {
        let title = controlTitle(control)
        let action = controlAction(control)

        if control == state.status.controls.first {
            Button(title) {
                send(action)
            }
            .buttonStyle(DaylightPrimaryButtonStyle())
            .accessibilityIdentifier(controlIdentifier(control))
        } else {
            Button(title) {
                send(action)
            }
            .buttonStyle(.borderless)
            .font(.callout.weight(.semibold))
            .foregroundStyle(
                DaylightColor.focus(
                    colorScheme: colorScheme,
                    contrast: contrast
                )
            )
            .accessibilityIdentifier(controlIdentifier(control))
        }
    }

    private var adaptiveHeaderControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                ForEach(state.status.controls, id: \.self) { control in
                    headerControl(control)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(state.status.controls, id: \.self) { control in
                    headerControl(control)
                }
            }
        }
    }

    private func controlTitle(_ control: StatusControl) -> String {
        switch control {
        case .endFocus:
            L10n.string("control.end_focus")
        case .endRest:
            L10n.string("control.end_rest")
        case .beginRest:
            state.status.protectionDelay?.confidence == .blocked
                ? L10n.string("control.begin_break_anyway")
                : L10n.string("control.begin_rest")
        case .beginScheduled:
            state.status.protectionDelay?.confidence == .blocked
                ? L10n.string("control.begin_break_anyway")
                : L10n.string("control.begin_scheduled")
        case .snooze:
            L10n.string("control.snooze")
        case .snoozeSchedule:
            L10n.string("control.snooze")
        case .skip:
            L10n.string("control.skip")
        case .skipSchedule:
            L10n.string("control.skip")
        case .extend:
            L10n.string("control.extend")
        case .stopToday:
            L10n.string("control.stop_today")
        case .pause:
            L10n.string("control.pause")
        case .resume:
            L10n.string("control.resume")
        case .startFocus:
            L10n.string("control.start_focus")
        case .startRest:
            L10n.string("control.start_rest")
        case .showBreak:
            L10n.string("control.show_break")
        case .continueSetup:
            L10n.string("control.continue_setup")
        }
    }

    private func controlAction(_ control: StatusControl) -> AppAction {
        switch control {
        case .endFocus, .endRest:
            .endCurrentPhase
        case .beginRest:
            .beginRoutineRest
        case .beginScheduled:
            .beginScheduledOccurrence
        case .snooze:
            .snoozeRoutineRest
        case .snoozeSchedule:
            .snoozeScheduledOccurrence
        case .skip:
            .skipRoutineRest
        case .skipSchedule:
            .skipScheduledOccurrence
        case .extend:
            .extendRest(
                by: TimeInterval(
                    (state.status.restExtensionMinutes ?? 5) * 60
                )
            )
        case .stopToday:
            .stopForToday
        case .pause:
            .pauseReminders
        case .resume:
            .resume
        case .startFocus:
            .startFocus
        case .startRest:
            .startRest
        case .showBreak:
            .showBreakPresentation
        case .continueSetup:
            .openOnboarding
        }
    }

    private func controlIdentifier(_ control: StatusControl) -> String {
        AccessibilityID.todayControl(control)
    }

    private var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(
            identifier: state.status.timeZoneIdentifier
        ) ?? .autoupdatingCurrent
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }
}
