import Foundation
import SwiftUI

import GentleLoopDesign

public struct StatusPopoverView: View {
    private let state: StatusPopoverViewState
    private let ambientSnapshot: AmbientSnapshot
    private let send: (AppAction) -> Void
    private let remindersPause: RemindersPausedTodayStore?
    private let executionStatus: ScheduleExecutionStatusSource?
    private let restPresentation: (any ScheduledRestPresentationControlling)?
    /// Today's plan, when the store can read it. Nil renders the panel's
    /// earlier layout, with the manual buttons on top.
    private let planOutlook: PanelPlanOutlook?
    #if DEBUG
    /// Debug/test-only: renders either edition's panel. Release always reads
    /// the edition from the bundle's Info.plist.
    private var founderBadgeOverride: Bool?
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
    private var remainingNumberSize: CGFloat = 38

    public init(
        state: StatusPopoverViewState,
        ambientSnapshot: AmbientSnapshot,
        send: @escaping (AppAction) -> Void,
        remindersPause: RemindersPausedTodayStore? = nil,
        executionStatus: ScheduleExecutionStatusSource? = nil,
        restPresentation: (any ScheduledRestPresentationControlling)? = nil,
        planOutlook: PanelPlanOutlook? = nil
    ) {
        self.state = state
        self.ambientSnapshot = ambientSnapshot
        self.send = send
        self.remindersPause = remindersPause
        self.executionStatus = executionStatus
        self.restPresentation = restPresentation
        self.planOutlook = planOutlook
    }

    #if DEBUG
    init(
        state: StatusPopoverViewState,
        ambientSnapshot: AmbientSnapshot,
        send: @escaping (AppAction) -> Void,
        showsFounderBadgeForTesting: Bool,
        remindersPause: RemindersPausedTodayStore? = nil,
        planOutlook: PanelPlanOutlook? = nil
    ) {
        self.init(state: state, ambientSnapshot: ambientSnapshot, send: send,
                  remindersPause: remindersPause, planOutlook: planOutlook)
        founderBadgeOverride = showsFounderBadgeForTesting
    }
    #endif

    /// The Founder mark follows the bundle's data edition.
    static func showsFounderBadge(for edition: GentleLoopDataEdition) -> Bool {
        edition == .founder
    }

    private var showsFounderBadge: Bool {
        #if DEBUG
        if let founderBadgeOverride { return founderBadgeOverride }
        #endif
        return Self.showsFounderBadge(for: .current)
    }

    public var body: some View {
        VStack(spacing: 0) {
            DaylightCurrentSceneView(
                snapshot: ambientSnapshot,
                compact: true
            )
            .frame(height: 92)
            .overlay(alignment: .topLeading) {
                if showsFounderBadge {
                    founderBadge
                }
            }
            .overlay(alignment: .topTrailing) {
                if state.isPreview {
                    Text(L10n.string("preview.data.uppercase"))
                        .font(.caption2.bold())
                        .tracking(0.7)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            previewBadgeBackground,
                            in: Capsule()
                        )
                        .padding(10)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                if let plan = displayedPlan {
                    planNowSection(plan)
                } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(phaseTitle)
                        .font(.headline)
                        .foregroundStyle(phaseColor)
                        .accessibilityIdentifier(
                            AccessibilityID.popoverPhase
                        )

                    if
                        state.phase == .focus
                            || state.phase == .focusPending
                            || state.phase == .breakPending
                            || state.phase == .rest
                    {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text(
                                state.remainingMinutes.formatted(
                                    .number.locale(.autoupdatingCurrent)
                                )
                            )
                                .font(.system(
                                    size: remainingNumberSize,
                                    weight: .light
                                ))
                                .foregroundStyle(.primary)
                                .monospacedDigit()
                            Text(
                                L10n.string(
                                    "duration.minutes.remaining.unit"
                                )
                            )
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(statusHeadline)
                            .font(.title2.weight(.light))
                            .foregroundStyle(.primary)
                    }

                    Text(transitionDescription)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(
                            AccessibilityID.popoverEndTime
                        )

                    Text(contextTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .accessibilityIdentifier(
                            AccessibilityID.popoverContext
                        )
                }
                // Focus/rest and ready/paused use different typography.
                // Reserve their normal-state height so a state transition
                // does not resize the live status-item window mid-click.
                .frame(
                    minHeight: 112,
                    alignment: .topLeading
                )
                }

                if let protectionDelay = state.protectionDelay {
                    ProtectionDelayNotice(
                        state: protectionDelay,
                        timeZoneIdentifier: state.timeZoneIdentifier
                    )
                }

                if
                    let protectionSuppression =
                        state.protectionSuppression
                {
                    ProtectionSuppressionNotice(
                        state: protectionSuppression,
                        dismiss: {
                            send(.dismissProtectionSuppression)
                        }
                    )
                }

                if let plan = displayedPlan {
                    if !primaryControls(plan).isEmpty {
                        adaptiveControls(primaryControls(plan))
                    }
                    planListSection(plan)
                    manualActionLinks(plan)
                } else {
                    adaptiveControls(state.controls)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 15)
            .padding(.bottom, 17)

            Divider()

            if showsScheduledReminders {
                VStack(alignment: .leading, spacing: 10) {
                    if let restPresentation {
                        ScheduledRestPresentationToggle(controller: restPresentation)
                    }
                    ScheduleExecutionStatusSection(
                        source: executionStatus,
                        remindersPause: remindersPause,
                        timeZone: TimeZone(identifier: state.timeZoneIdentifier)
                            ?? .autoupdatingCurrent
                    )
                    if let remindersPause {
                        RemindersPausedTodayToggle(
                            store: remindersPause,
                            showsExplanation: false
                        )
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                Divider()
            }

            todayTotals
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(todaySummary)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

            Divider()

            VStack(spacing: 2) {
                if footerActions.contains(.openToday) {
                    footerButton(
                        title: L10n.string("popover.open_app"),
                        systemImage: "macwindow",
                        action: .openToday,
                        identifier: AccessibilityID.popoverOpenMain
                    )
                }
                if footerActions.contains(.openSettings) {
                    footerButton(
                        title: L10n.string("popover.open_settings"),
                        systemImage: "gearshape",
                        action: .openSettings,
                        identifier: AccessibilityID.popoverSettings
                    )
                }

                if footerActions.count > 1 {
                    Divider().padding(.vertical, 3)
                }

                footerButton(
                    title: L10n.string("popover.quit"),
                    systemImage: "power",
                    action: .quit,
                    identifier: AccessibilityID.popoverQuit
                )
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
        }
        .frame(width: 370)
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.popoverRoot)
        .accessibilityLabel(L10n.string("status.popover.accessibility"))
        .accessibilityValue(accessibilityValue)
    }

    /// Absent until the scheduled-reminder executor wiring injects its
    /// sources, so existing launches render exactly as before.
    private var showsScheduledReminders: Bool {
        remindersPause != nil || executionStatus?.status != nil
            || restPresentation?.restPresentationMode != nil
    }

    private var phaseTitle: String {
        switch state.phase {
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
            state.showsHistoryDeletedNotice
                ? L10n.string("history.deleted.title")
                : L10n.string("phase.reminders_paused")
        }
    }

    private var statusHeadline: String {
        switch state.phase {
        case .paused:
            state.showsHistoryDeletedNotice
                ? L10n.string("history.deleted.resume")
                : L10n.string("status.take_your_time")
        default:
            L10n.string("status.start_gently")
        }
    }

    private var phaseColor: Color {
        switch state.phase {
        case .focus, .focusPending:
            DaylightColor.focus(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .breakPending, .rest:
            DaylightColor.rest(
                colorScheme: colorScheme,
                contrast: contrast
            )
        case .ready, .paused:
            .secondary
        }
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    /// Marks the maintainer's Founder edition, so its panel is never mistaken for a
    /// standard test bundle's.
    private var founderBadge: some View {
        HStack(spacing: 5) {
            GentleLoopBrandMarkView()
                .frame(width: 14, height: 14)
            Text(L10n.string("edition.founder.uppercase"))
                .font(.caption2.bold())
                .tracking(0.7)
        }
        .foregroundStyle(.primary)
        .padding(.leading, 5)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(founderBadgeBackground, in: Capsule())
        .padding(10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.string("edition.founder.accessibility"))
        .accessibilityIdentifier(AccessibilityID.popoverFounderBadge)
    }

    /// Opaque under Increase Contrast or Reduce Transparency.
    private var founderBadgeBackground: AnyShapeStyle {
        reduceTransparency || contrast == .increased
            ? AnyShapeStyle(DaylightColor.surface(colorScheme: colorScheme))
            : AnyShapeStyle(.ultraThinMaterial)
    }

    private var previewBadgeBackground: AnyShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(DaylightColor.surface(colorScheme: colorScheme))
            : AnyShapeStyle(.ultraThinMaterial)
    }

    private var transitionDescription: String {
        guard let transition = state.nextTransition else {
            return state.phase == .paused
                ? L10n.string("status.automatic_reminders_off")
                : L10n.string("status.no_active_phase")
        }
        let formattedTime = timeFormatter.string(from: transition.at)
        switch transition.destination {
        case .rest:
            if let duration = transition.plannedDurationSeconds {
                return L10n.format(
                    "transition.rest_at_with_duration",
                    arguments: [
                        formattedTime,
                        L10n.abbreviatedMinutes(duration / 60),
                    ]
                )
            }
            return L10n.format(
                "transition.rest_at",
                arguments: [formattedTime]
            )
        case .focus:
            return L10n.format(
                "transition.focus_at",
                arguments: [formattedTime]
            )
        case .end:
            return L10n.format(
                "transition.ends_at",
                arguments: [formattedTime]
            )
        }
    }

    private var contextTitle: String {
        if state.isOutsideWorkWindow {
            return L10n.string("status.outside_work_hours")
        }
        switch state.context {
        case .none:
            return state.phase == .paused
                ? L10n.string("status.manual_pause")
                : L10n.string("status.outside_work_hours")
        case .manual:
            return L10n.string("status.started_manually")
        case .routine:
            return L10n.string("status.routine_focus")
        case .schedule:
            return L10n.string("status.scheduled_phase")
        }
    }

    /// Two totals per line, so that none is split between lines.
    private var todayTotals: some View {
        let totals = TodaySummaryPresentation.components(for: state.todaySummary)
        return HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(L10n.string("summary.today"))
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 3) {
                ForEach(Array(stride(from: 0, to: totals.count, by: 2)), id: \.self) { row in
                    GridRow {
                        ForEach(totals[row..<min(row + 2, totals.count)], id: \.self) { Text($0).monospacedDigit() }
                    }
                }
            }
        }
    }

    private var todaySummary: String {
        ([L10n.string("summary.today")] + TodaySummaryPresentation.components(
            for: state.todaySummary
        ))
        .joined(separator: L10n.string("summary.separator"))
    }

    private func adaptiveControls(_ controls: [StatusControl]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                ForEach(controls, id: \.self) { control in
                    controlButton(control)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(controls, id: \.self) { control in
                    controlButton(control)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = TimeZone(
            identifier: state.timeZoneIdentifier
        ) ?? .autoupdatingCurrent
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }

    private var accessibilityValue: String {
        switch state.phase {
        case .focus:
            L10n.accessibilityRemainingMinutes(
                phaseKey: "phase.focus",
                minutes: state.remainingMinutes
            )
        case .focusPending:
            L10n.accessibilityRemainingMinutes(
                phaseKey: "phase.focus_pending",
                minutes: state.remainingMinutes
            )
        case .breakPending, .rest:
            L10n.accessibilityRemainingMinutes(
                phaseKey: "phase.rest",
                minutes: state.remainingMinutes
            )
        case .paused:
            state.showsHistoryDeletedNotice
                ? L10n.string("history.deleted.status")
                : L10n.string("phase.reminders_paused")
        case .ready:
            L10n.string("phase.ready")
        }
    }

    @ViewBuilder
    private func controlButton(_ control: StatusControl) -> some View {
        let title = controlTitle(control)
        let identifier = controlIdentifier(control)
        let action = controlAction(control)

        if control == shownControls.first {
            Button(title) {
                send(action)
            }
            .buttonStyle(DaylightPrimaryButtonStyle())
            .accessibilityIdentifier(identifier)
        } else {
            Button(title) {
                send(action)
            }
            .buttonStyle(.borderless)
            .font(.callout.weight(.medium))
            .foregroundStyle(
                DaylightColor.focus(
                    colorScheme: colorScheme,
                    contrast: contrast
                )
            )
            .padding(.horizontal, 8)
            .accessibilityIdentifier(identifier)
        }
    }

    private func footerButton(
        title: String,
        systemImage: String,
        action: AppAction,
        identifier: String
    ) -> some View {
        Button {
            send(action)
        } label: {
            Label(title, systemImage: systemImage)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityIdentifier(identifier)
    }

    private func controlTitle(_ control: StatusControl) -> String {
        switch control {
        case .endFocus:
            L10n.string("control.end_focus")
        case .endRest:
            L10n.string("control.end_rest")
        case .beginRest:
            state.protectionDelay?.confidence == .blocked
                ? L10n.string("control.begin_break_anyway")
                : L10n.string("control.begin_rest")
        case .beginScheduled:
            state.protectionDelay?.confidence == .blocked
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
            displayedPlan == nil
                ? L10n.string("control.start_focus")
                : PanelPlanCopy.startFocusRightAway
        case .startRest:
            displayedPlan == nil
                ? L10n.string("control.start_rest")
                : PanelPlanCopy.startRest
        case .showBreak:
            L10n.string("control.show_break")
        case .continueSetup:
            L10n.string("control.continue_setup")
        }
    }

    /// The footer's actions, in order. Quit is always offered; the window
    /// actions only while the store would perform them.
    var footerActions: [AppAction] {
        state.offersOpenAndSettings
            ? [.openToday, .openSettings, .quit]
            : [.quit]
    }

    func controlAction(_ control: StatusControl) -> AppAction {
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
                    (state.restExtensionMinutes ?? 5) * 60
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
        AccessibilityID.popoverControl(control)
    }

}

// MARK: - Plan layout

/// The panel's top card: what is happening now, in plan terms.
struct PanelNowCard: Equatable {
    let eyebrow: String
    let title: String
    /// Minutes shown large: left in a Focus or Rest, or to the next block.
    let remainingMinutes: Int?
    /// The words after the large number.
    var remainingUnit: String = L10n.string("duration.minutes.remaining.unit")
    let detail: String
    let tint: PanelPlanOutlook.Kind?
    /// The planned kind this card already shows, so the list leaves out
    /// the block in progress. Nil while a manual timer runs.
    let showsPlannedKind: PanelPlanOutlook.Kind?
}

/// One list under the card: the blocks still planned, or tomorrow's first.
struct PanelPlanList: Equatable {
    let title: String
    let segments: [PanelPlanOutlook.Segment]
}

/// Panel copy for the plan layout. English only, like the scheduled
/// reminder surfaces it sits beside.
enum PanelPlanCopy {
    static let now = "Now"
    static let nowManual = "Now · manual"
    static let upNext = "Up next"
    static let yourPlan = "Your plan"
    static let tomorrow = "Tomorrow"
    static let nothingMoreToday = "Nothing more planned today"
    static let startFocusRightAway = "Start focus right away"
    static let startRest = "Start rest"
    static let notStarted = "Not started"
    static let pausedToday = "Not started · reminders paused for today"
    static let nothingPlannedNow = "Nothing planned right now"
    static let planDone = "Today's plan is done"
    static let noPlan = "No plan for today"
    static let addBlocks = "Add Focus and Rest blocks in Schedule"

    static func kindName(_ kind: PanelPlanOutlook.Kind) -> String {
        kind == .focus ? L10n.string("phase.focus") : L10n.string("phase.rest")
    }
}

extension StatusPopoverView {
    /// The plan layout, while the store can read the plan. A paused
    /// panel keeps the earlier layout.
    var displayedPlan: PanelPlanOutlook? {
        state.phase == .paused ? nil : planOutlook
    }

    /// The controls drawn as buttons; the first is the primary one.
    var shownControls: [StatusControl] {
        displayedPlan.map(primaryControls) ?? state.controls
    }

    /// Manual Start Focus / Start Rest step back to links under the plan,
    /// unless nothing is planned today and they are all there is to do.
    static func splitControls(
        _ controls: [StatusControl],
        phase: StatusPhase,
        context: StatusContext = .none,
        plan: PanelPlanOutlook
    ) -> (primary: [StatusControl], manual: [StatusControl]) {
        if phase == .ready, plan.moment == .noPlan {
            return (controls, [])
        }
        let manual: Set<StatusControl> = [.startFocus, .startRest]
        // A planned Focus in progress needs no "Start focus", nor a planned
        // Rest a "Start rest".
        let redundant: StatusControl? = switch (phase, context) {
        case (.focus, .schedule): .startFocus
        case (.rest, .schedule): .startRest
        default: nil
        }
        return (
            controls.filter { !manual.contains($0) },
            controls.filter { manual.contains($0) && $0 != redundant }
        )
    }

    func primaryControls(_ plan: PanelPlanOutlook) -> [StatusControl] {
        Self.splitControls(state.controls, phase: state.phase, context: state.context, plan: plan).primary
    }

    func manualControls(_ plan: PanelPlanOutlook) -> [StatusControl] {
        Self.splitControls(state.controls, phase: state.phase, context: state.context, plan: plan).manual
    }

    func formattedTime(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    func nowCard(_ plan: PanelPlanOutlook) -> PanelNowCard {
        switch state.phase {
        case .focus, .rest:
            let kind: PanelPlanOutlook.Kind = state.phase == .focus ? .focus : .rest
            let name = PanelPlanCopy.kindName(kind)
            if state.context == .manual {
                return PanelNowCard(
                    eyebrow: PanelPlanCopy.nowManual,
                    title: "\(name) · \(L10n.string("status.started_manually").lowercased())",
                    remainingMinutes: state.remainingMinutes,
                    detail: state.nextTransition.map { "Ends at \(formattedTime($0.at))" }
                        ?? transitionDescription,
                    tint: kind,
                    showsPlannedKind: nil
                )
            }
            // The planned switch has passed but the block runs on: the next
            // block's Ask First is waiting for an answer.
            if let next = state.nextTransition, next.at <= plan.now {
                return PanelNowCard(
                    eyebrow: PanelPlanCopy.now,
                    title: "\(name) · continuing",
                    remainingMinutes: nil,
                    detail: next.destination == .end
                        ? contextTitle
                        : "\(PanelPlanCopy.kindName(next.destination == .focus ? .focus : .rest)) "
                            + "from \(formattedTime(next.at)) is waiting to start",
                    tint: kind,
                    showsPlannedKind: kind
                )
            }
            // This line carries the end time whenever one is known.
            var detail = state.nextTransition.map { "Ends at \(formattedTime($0.at))" } ?? contextTitle
            if case let .inBlock(block) = plan.moment, block.kind == kind {
                let range = "\(formattedTime(block.startsAt))–\(formattedTime(block.endsAt))"
                // Once the block runs past its planned end, say when it
                // really ends.
                if let end = state.nextTransition?.at, end != block.endsAt {
                    detail = "Ends at \(formattedTime(end)) · planned \(range)"
                } else {
                    detail = "Planned \(range)"
                }
            }
            return PanelNowCard(
                eyebrow: PanelPlanCopy.now,
                title: state.nextTransition.map { "\(name) · until \(formattedTime($0.at))" } ?? name,
                remainingMinutes: state.remainingMinutes,
                detail: detail,
                tint: kind,
                showsPlannedKind: kind
            )
        case .focusPending, .breakPending:
            let kind: PanelPlanOutlook.Kind = state.phase == .focusPending ? .focus : .rest
            return PanelNowCard(
                eyebrow: PanelPlanCopy.now,
                title: phaseTitle,
                remainingMinutes: state.remainingMinutes,
                detail: transitionDescription,
                tint: kind,
                showsPlannedKind: kind
            )
        case .ready, .paused:
            switch plan.moment {
            case let .inBlock(block):
                return PanelNowCard(
                    eyebrow: PanelPlanCopy.now,
                    title: "\(PanelPlanCopy.kindName(block.kind)) · planned until \(formattedTime(block.endsAt))",
                    remainingMinutes: nil,
                    detail: remindersPause?.isPausedToday == true
                        ? PanelPlanCopy.pausedToday : PanelPlanCopy.notStarted,
                    tint: block.kind,
                    showsPlannedKind: block.kind
                )
            case let .free(until):
                let next = plan.upcoming.first.map { PanelPlanCopy.kindName($0.kind) } ?? ""
                return PanelNowCard(
                    eyebrow: PanelPlanCopy.now,
                    title: "Free time · until \(formattedTime(until))",
                    remainingMinutes: Int((until.timeIntervalSince(plan.now) / 60).rounded(.up)),
                    remainingUnit: "min until \(next)",
                    detail: PanelPlanCopy.nothingPlannedNow,
                    tint: nil,
                    showsPlannedKind: nil
                )
            case let .dayDone(lastEndedAt):
                return PanelNowCard(
                    eyebrow: PanelPlanCopy.now,
                    title: PanelPlanCopy.planDone,
                    remainingMinutes: nil,
                    detail: "Last block ended at \(formattedTime(lastEndedAt))",
                    tint: nil,
                    showsPlannedKind: nil
                )
            case .noPlan:
                return PanelNowCard(
                    eyebrow: PanelPlanCopy.now,
                    title: PanelPlanCopy.noPlan,
                    remainingMinutes: nil,
                    detail: PanelPlanCopy.addBlocks,
                    tint: nil,
                    showsPlannedKind: nil
                )
            }
        }
    }

    func planList(_ plan: PanelPlanOutlook) -> PanelPlanList? {
        switch plan.moment {
        case .noPlan:
            return nil
        case .dayDone:
            return plan.tomorrowFirst.map {
                PanelPlanList(title: PanelPlanCopy.tomorrow, segments: [$0])
            }
        case .inBlock, .free:
            let card = nowCard(plan)
            return PanelPlanList(
                title: state.context == .manual
                    && (state.phase == .focus || state.phase == .rest)
                    ? PanelPlanCopy.yourPlan : PanelPlanCopy.upNext,
                segments: plan.listedSegments(currentCardShows: card.showsPlannedKind)
            )
        }
    }

    /// "15 min" for a Rest, "until 3:15" for a Focus.
    func rowDetail(_ segment: PanelPlanOutlook.Segment) -> String {
        switch segment.kind {
        case .rest:
            L10n.abbreviatedMinutes(
                Int((segment.endsAt.timeIntervalSince(segment.startsAt) / 60).rounded())
            )
        case .focus:
            "until \(formattedTime(segment.endsAt))"
        }
    }

    private func kindColor(_ kind: PanelPlanOutlook.Kind) -> Color {
        kind == .focus
            ? DaylightColor.focus(colorScheme: colorScheme, contrast: contrast)
            : DaylightColor.rest(colorScheme: colorScheme, contrast: contrast)
    }

    private func cardFill(_ kind: PanelPlanOutlook.Kind?) -> Color {
        guard let kind else {
            return Color.primary.opacity(contrast == .increased ? 0.10 : 0.05)
        }
        return kindColor(kind).opacity(contrast == .increased ? 0.24 : 0.12)
    }

    @ViewBuilder
    func planNowSection(_ plan: PanelPlanOutlook) -> some View {
        let card = nowCard(plan)
        VStack(alignment: .leading, spacing: 6) {
            Text(card.eyebrow)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(AccessibilityID.popoverContext)

            VStack(alignment: .leading, spacing: 2) {
                Text(card.title)
                    .font(.headline)
                    .foregroundStyle(card.tint.map(kindColor) ?? .primary)
                    .accessibilityIdentifier(AccessibilityID.popoverPhase)

                if let minutes = card.remainingMinutes {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(minutes.formatted(.number.locale(.autoupdatingCurrent)))
                            .font(.system(size: remainingNumberSize, weight: .light))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                        Text(card.remainingUnit)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(card.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(AccessibilityID.popoverEndTime)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            // Cards with and without the large number share one height, so
            // a state change does not resize the live status-item window
            // mid-click.
            .frame(
                maxWidth: .infinity, minHeight: 96,
                alignment: card.remainingMinutes == nil ? .leading : .topLeading
            )
            .background(cardFill(card.tint), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AccessibilityID.popoverNowCard)
        }
    }

    @ViewBuilder
    func planListSection(_ plan: PanelPlanOutlook) -> some View {
        if let list = planList(plan) {
            VStack(alignment: .leading, spacing: 4) {
                Text(list.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if list.segments.isEmpty {
                    Text(PanelPlanCopy.nothingMoreToday)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
                ForEach(Array(list.segments.enumerated()), id: \.offset) { index, segment in
                    if index > 0 { Divider() }
                    planRow(segment)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AccessibilityID.popoverPlanList)
        }
    }

    private func planRow(_ segment: PanelPlanOutlook.Segment) -> some View {
        HStack(spacing: 10) {
            Text(formattedTime(segment.startsAt))
                .font(.callout)
                .monospacedDigit()
                .frame(minWidth: 62, alignment: .leading)
            Circle()
                .fill(kindColor(segment.kind))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(PanelPlanCopy.kindName(segment.kind))
                .font(.callout.weight(.semibold))
                .foregroundStyle(kindColor(segment.kind))
            Spacer(minLength: 8)
            Text(rowDetail(segment))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AccessibilityID.popoverPlanRow)
    }

    @ViewBuilder
    func manualActionLinks(_ plan: PanelPlanOutlook) -> some View {
        let controls = manualControls(plan)
        if !controls.isEmpty {
            HStack(spacing: 14) {
                ForEach(controls, id: \.self) { control in
                    Button(controlTitle(control)) {
                        send(controlAction(control))
                    }
                    .buttonStyle(.borderless)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(kindColor(.focus))
                    .accessibilityIdentifier(controlIdentifier(control))
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(AccessibilityID.popoverManualActions)
        }
    }
}

enum TodaySummaryPresentation {
    static func components(for summary: TodaySummary) -> [String] {
        [
            L10n.format(
                "summary.active_use",
                arguments: [duration(summary.activeUseSeconds)]
            ),
            L10n.format(
                "summary.break_screen",
                arguments: [duration(summary.breakScreenSeconds)]
            ),
            L10n.format(
                "summary.away",
                arguments: [duration(summary.awaySeconds)]
            ),
            L10n.format(
                "summary.unknown",
                arguments: [duration(summary.unknownSeconds)]
            ),
        ]
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        L10n.compactDuration(seconds: seconds)
    }
}
