import SwiftUI

import GentleLoopDesign

/// Today while scheduled reminders run the day: what is in progress now, the
/// plan beside what was recorded, and the day's goals. It only formats the
/// passing time; the state changes when the store publishes new facts.
struct TodayScheduledView: View {
    let state: TodayScheduledViewState
    let executionStatus: ScheduleExecutionStatusSource?
    let remindersPause: RemindersPausedTodayStore?
    let timeZone: TimeZone
    let readClock: () -> Date
    let onAction: (M3TodayCurrentAction) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(L10n.string("today.title"))
                    .font(.largeTitle.weight(.light))
                    .accessibilityAddTraits(.isHeader)
                if showsExecutionStatus {
                    ScheduleExecutionStatusSection(
                        source: executionStatus, remindersPause: remindersPause, timeZone: timeZone
                    )
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    M3TodayCurrentStatusView(presentation: state.status.presentation(at: now), onAction: onAction)
                }
                TimelineView(.periodic(from: .now, by: 15)) { _ in
                    M3TodayTimelineView(projection: state.timeline, now: now, showsRecordIdentity: false)
                }
                M3TodayGoalsView(projection: state.goals)
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityIdentifier(AccessibilityID.todayRoot)
    }

    /// Never earlier than the facts shown.
    private var now: Date { max(readClock(), state.status.observedAt) }

    /// Only what the current status does not already say.
    private var showsExecutionStatus: Bool {
        switch ScheduleExecutionStatusSection.displayedStatus(
            source: executionStatus?.status, pausedToday: remindersPause?.isPausedToday == true
        ) {
        case .remindersPausedToday, .setupNotFinished, .waitingForActiveDisplay, .blocked, .couldNotRun: true
        case .running, .noPlanToday, .waitingForNextWorkday, nil: false
        }
    }
}
