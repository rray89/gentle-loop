#if DEBUG
import SwiftUI
import GentleLoopCore

@MainActor
struct M3DayBoundaryLabPanel: View {
    @State private var scenario: M3DayBoundaryLabScenario = .focusAsk
    @State private var session: M3DayBoundaryLabSession?
    @State private var errorMessage: String?

    var body: some View {
        GroupBox("Two-day Execution · B02") {
            VStack(alignment: .leading, spacing: 14) {
                Text("In scope — test these: isolated midnight execution, independent Ask First / Auto entry, old Pending cleanup, temporary Focus, bounded Rest extension, one Away and each day's recorded totals.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Out of scope — do not test these: live runtime, system notifications or overlays, backup/recovery, update handoff, Rebase, recurring schedules and Mac clock or time-zone changes. Human GUI acceptance is deferred.")
                    .font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack { scenarioPicker; loadButton }
                    VStack(alignment: .leading) { scenarioPicker; loadButton }
                }
                if let session {
                    Text("Loaded: \(session.scenario.rawValue)")
                        .font(.callout.weight(.medium))
                    Text("Paused clock: \(timestamp(session.now)) · anchor: America/Vancouver · simulated device: Asia/Tokyo")
                        .font(.caption.monospacedDigit())
                        .accessibilityIdentifier("b02.boundary.clock")
                    Text("Day D: October 7, 23:30–End of day · Day D+1: October 8, 00:00–01:00. Both Workdays and plans were saved through production commands.")
                        .font(.caption).foregroundStyle(.secondary)
                    clockControls(session)
                    if session.waitingForRetry {
                        Label("Boundary result is unacknowledged. Readouts are withheld until the retained command succeeds.", systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                        Button("Retry Retained Boundary") { perform { try session.retryBoundary() } }
                            .accessibilityIdentifier("b02.boundary.retry")
                    } else {
                        dayReadouts(session)
                    }
                    if let message = session.message {
                        Text(message).font(.callout)
                            .accessibilityIdentifier("b02.boundary.result")
                    }
                    if let error = session.errorMessage {
                        Text(error).font(.caption).foregroundStyle(.red)
                            .accessibilityIdentifier("b02.boundary.runtime-error")
                    }
                    evidence(session)
                    Button("Close B02 Example") {
                        session.close()
                        self.session = nil
                        errorMessage = nil
                    }.accessibilityIdentifier("b02.boundary.close")
                } else {
                    Text("Load creates a new UUID temporary store. The shared Lab clock never advances this example.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("b02.boundary.error")
                }
            }.padding(8)
        }
        .accessibilityIdentifier("b02.boundary.panel")
        .onDisappear {
            session?.close()
            session = nil
        }
    }

    private var scenarioPicker: some View {
        Picker("Example", selection: $scenario) {
            ForEach(M3DayBoundaryLabScenario.allCases) { Text($0.rawValue).tag($0) }
        }.frame(maxWidth: 390)
            .accessibilityIdentifier("b02.boundary.example")
    }

    private var loadButton: some View {
        Button("Load B02 Example") {
            session?.close()
            session = nil
            do { session = try .openIsolated(scenario); errorMessage = nil }
            catch { errorMessage = "The private B02 example could not open: \(error)" }
        }.accessibilityIdentifier("b02.boundary.load")
    }

    private func clockControls(_ session: M3DayBoundaryLabSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Advance to Midnight") { perform { try session.advance(to: session.midnight) } }
                    .disabled(session.now >= session.midnight)
                    .accessibilityIdentifier("b02.boundary.midnight")
                Button("Advance +1 Second") { perform { try session.advance(seconds: 1) } }
                    .disabled(session.now.addingTimeInterval(1) > session.nextEnd)
                    .accessibilityIdentifier("b02.boundary.second")
                Button("Advance +1 Minute") { perform { try session.advance(seconds: 60) } }
                    .disabled(session.now.addingTimeInterval(60) > session.nextEnd)
                    .accessibilityIdentifier("b02.boundary.minute")
                Button("Advance to Tracking End") { perform { try session.advance(to: session.nextEnd) } }
                    .disabled(session.now >= session.nextEnd)
                    .accessibilityIdentifier("b02.boundary.end")
                if session.isAway {
                    Button("Return from Away") { perform { try session.returnFromAway() } }
                        .disabled(session.currentActual.map { session.now <= $0.startedAt } ?? true)
                        .accessibilityIdentifier("b02.boundary.return")
                }
            }
            Text("At an exact entry boundary, use Advance +1 Second before runtime actions so the current interval has positive duration.")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Retry and stale-callback checks") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button("Fail Before Next Commit") { perform { try session.failNextBoundary() } }
                            .disabled(session.now >= session.midnight || session.isAway)
                        Button("Lose Next Acknowledgement") { perform { try session.failNextBoundary(afterCommit: true) } }
                            .disabled(session.now >= session.midnight || session.isAway)
                    }
                    HStack {
                        Button("Replay Boundary") { perform { try session.replayBoundary() } }
                            .disabled(session.lastBoundaryCommand == nil || session.isAway)
                        Button("Fire Old Deadline") { perform { try session.fireOldDeadline() } }
                            .disabled(session.now < session.midnight || session.oldDeadlineToken == nil)
                        if session.oldPendingToken != nil {
                            Button("Try Old Pending Start") { perform { try session.tryOldPendingStart() } }
                                .disabled(session.now < session.midnight)
                        }
                        if session.oldAction != nil {
                            Button("Try Old T1 Action") { perform { try session.tryOldPresentedAction() } }
                                .disabled(session.now < session.midnight)
                        }
                    }
                    Text("These checks use the real private transaction and captured Lab callback/action guards. They create no system notification or Rest overlay.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.top, 5)
            }
        }
        .disabled(session.isClosed || session.waitingForRetry)
        .accessibilityIdentifier("b02.boundary.controls")
    }

    private func dayReadouts(_ session: M3DayBoundaryLabSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("View Day D") { perform { try session.selectDay(session.authority.day) } }
                    .disabled(session.selectedDate == session.authority.day)
                Button("View Day D+1") { perform { try session.selectDay(session.authority.nextDay) } }
                    .disabled(session.selectedDate == session.authority.nextDay)
                Text("Selected: \(session.selectedDate.storageKey)").font(.caption.weight(.medium))
                    .accessibilityIdentifier("b02.boundary.selected-day")
            }
            if session.selectedDayIsCurrent, let current = session.currentStatus {
                M3TodayCurrentStatusView(presentation: current.presentation(at: session.now)) { action in
                    perform { try session.perform(action) }
                }
            } else {
                Text("T1 describes the current civil day. Select that day to see its current execution and actions; T2/T3 below remain scoped to the selected date.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let timeline = session.timeline {
                M3TodayTimelineView(projection: timeline, now: session.now)
            }
            if let goals = session.goals { M3TodayGoalsView(projection: goals) }
        }.accessibilityIdentifier("b02.boundary.readouts")
    }

    private func evidence(_ session: M3DayBoundaryLabSession) -> some View {
        DisclosureGroup("Persisted identity and local metadata evidence") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Private store: \(session.storeURL.path)")
                Text("Session revision: \(session.snapshot.runtime?.sessionRevision ?? -1) · local generation: \(session.deadlineGeneration)")
                Text("Active execution: \(identifier(session.currentActual?.executionID))")
                Text("Current Pending: \(identifier(session.pending?.generationID)) · \(session.pending?.status.rawValue ?? "none")")
                Text("Old Pending: \(identifier(session.oldPendingToken?.generationID))")
                Text("Old deadline: \(identifier(session.oldDeadlineToken)) · active: \(identifier(session.activeDeadlineToken))")
                Text("Rest metadata execution: \(identifier(session.restPresentationExecutionID)) · revoked: \(identifier(session.invalidatedRestExecutionID))")
                ForEach(session.snapshot.plannedOccurrences, id: \.occurrenceID) { occurrence in
                    Text("Plan \(occurrence.dateKey) · \(occurrence.kind.rawValue) · \(occurrence.occurrenceID.uuidString)")
                }
                ForEach(session.snapshot.actualIntervals, id: \.executionID) { actual in
                    Text("Actual \(actual.workdaySnapshot?.localDayKey ?? "missing day") · \(actual.kind.rawValue) · \(actual.executionID.uuidString) · \(timestamp(actual.startedAt)) → \(actual.endedAt.map(timestamp) ?? "open") · bound \(identifier(actual.plannedOccurrenceID))")
                }
                ForEach(session.snapshot.lifecycleIntervals, id: \.intervalID) { interval in
                    Text("Lifecycle \(interval.kind.rawValue) · \(interval.intervalID.uuidString) · \(timestamp(interval.startedAt)) → \(interval.endedAt.map(timestamp) ?? "open")")
                }
                Text("Closing detaches this private store and leaves its files for inspection. No real/shared Lab location is opened.")
            }.font(.caption.monospaced()).textSelection(.enabled).padding(.top, 6)
        }.accessibilityIdentifier("b02.boundary.evidence")
    }

    private func identifier(_ id: UUID?) -> String { id?.uuidString ?? "none" }
    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/Vancouver")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return formatter.string(from: date)
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); errorMessage = nil }
        catch { errorMessage = "B02 operation did not complete: \(error)" }
    }
}
#endif
