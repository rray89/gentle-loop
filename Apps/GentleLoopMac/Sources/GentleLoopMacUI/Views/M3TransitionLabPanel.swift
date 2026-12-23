#if DEBUG
import SwiftUI

import GentleLoopCore

struct M3TransitionLabPanel: View {
    @State private var firstKind: M3PlanKind = .focus
    @State private var secondKind: M3PlanKind = .focus
    @State private var gap: M3TransitionLabGap = .long
    let sessionOwner: TemporalLabCompatibilitySessionOwner
    @State private var errorMessage: String?

    private var session: M3AutoStartLabSession? { sessionOwner.transitionSession }

    var body: some View {
        GroupBox("A10 · Gaps, Adjacent Occurrences & Workday End") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Run a fresh two-block transition experiment through the Lab runtime and SQLite repository. Ask First is the default; Auto Start applies only to this fixture.")
                    .font(.callout)
                Text("Each Load creates a private temporary store. Close this run or the Temporal Lab window to remove it. This does not write named or shared Lab scenarios and sends no notification, toast, or pointer popup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                scenarioControls
                if let session {
                    fixture(session)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("temporal-lab.a10-panel")
    }

    private var scenarioControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Block A", selection: $firstKind) {
                    Text("Focus").tag(M3PlanKind.focus)
                    Text("Rest").tag(M3PlanKind.rest)
                }
                Picker("Block B", selection: $secondKind) {
                    Text("Focus").tag(M3PlanKind.focus)
                    Text("Rest").tag(M3PlanKind.rest)
                }
                Picker("Gap", selection: $gap) {
                    ForEach(M3TransitionLabGap.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }
                Button(session == nil ? "Load A10 Scenario" : "Reload A10 Scenario") {
                    loadScenario()
                }
                .accessibilityIdentifier("temporal-lab.a10-load")
            }
            Text("Blocks are 3 minutes each. This fixture uses minute-precision plan data; the existing countdown function also covers sub-minute tails in tests.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func fixture(_ session: M3AutoStartLabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Lab policy", selection: Binding(
                    get: { session.transitionStrategy },
                    set: { session.setTransitionStrategy($0) }
                )) {
                    Text("Ask First").tag(M3TransitionLabStrategy.askFirst)
                    Text("Auto Start").tag(M3TransitionLabStrategy.autoStart)
                }
                .disabled(session.strategyIsLocked)
                .accessibilityIdentifier("temporal-lab.a10-policy")

                if session.transitionStrategy == .askFirst {
                    Picker("Ask First topology", selection: Binding(
                        get: { session.askFirstTopology },
                        set: { session.setAskFirstTopology($0) }
                    )) {
                        Text("Asymmetric").tag(M3AskFirstTopology.asymmetric)
                        Text("Symmetric").tag(M3AskFirstTopology.symmetric)
                    }
                    .disabled(session.strategyIsLocked)
                    .accessibilityIdentifier("temporal-lab.a10-topology")
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Virtual time").foregroundStyle(.secondary)
                    Text(Self.timestamp(session.now)).monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a10-time")
                }
                GridRow {
                    Text("Current Actual").foregroundStyle(.secondary)
                    if let actual = session.currentActual {
                        Text("\(actual.kind.rawValue.capitalized) · \(actual.plannedOccurrenceID.flatMap(session.occurrenceTitle(for:)) ?? "unbound")")
                            .accessibilityIdentifier("temporal-lab.a10-current")
                    } else {
                        Text("None · outside tracked Actual")
                            .accessibilityIdentifier("temporal-lab.a10-current")
                    }
                }
                GridRow {
                    Text("Next occurrence").foregroundStyle(.secondary)
                    if let occurrence = session.nextScheduledBlock {
                        Text("\(session.nextScheduledBlockTitle ?? occurrence.kind.rawValue.capitalized) · \(Self.timestamp(occurrence.startsAt))")
                            .accessibilityIdentifier("temporal-lab.a10-next")
                    } else {
                        Text("None")
                            .accessibilityIdentifier("temporal-lab.a10-next")
                    }
                }
                GridRow {
                    Text("Boundary heads-up").foregroundStyle(.secondary)
                    if session.headsUpIsVisible, let occurrence = session.nextScheduledBlock {
                        Text("\(session.nextScheduledBlockTitle ?? occurrence.kind.rawValue.capitalized) starts at \(Self.timestamp(occurrence.startsAt))")
                            .accessibilityIdentifier("temporal-lab.a10-heads-up")
                    } else if session.nextHeadsUpAt == nil {
                        Text("None for a zero gap")
                            .accessibilityIdentifier("temporal-lab.a10-heads-up")
                    } else if let headsUpAt = session.nextHeadsUpAt {
                        Text("Scheduled at \(Self.timestamp(headsUpAt))")
                            .accessibilityIdentifier("temporal-lab.a10-heads-up")
                    }
                }
            }
            .font(.callout)

            if let countdown = session.countdown {
                Label("Auto Start countdown · \(countdown.secondsRemaining) · \(session.nextScheduledBlockTitle ?? countdown.occurrence.kind.rawValue.capitalized)", systemImage: "timer")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .accessibilityIdentifier("temporal-lab.a10-countdown")
            }
            if let confirmation = session.sameTypeConfirmation {
                Label(confirmation, systemImage: "checkmark.circle")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("temporal-lab.a10-same-type-confirmation")
            }
            if let confirmation = session.startedConfirmation {
                Label(confirmation, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("temporal-lab.a10-started")
            }
            if session.transitionStrategy == .askFirst,
               let pending = session.currentPending,
               pending.status == .awaitingDecision,
               let token = session.pendingToken,
               let details = pending.askFirst {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Pending · Start \(details.targetKind.rawValue.capitalized)", systemImage: "questionmark.circle")
                        .accessibilityIdentifier("temporal-lab.a10-pending")

                    if session.pendingActionControlsVisible {
                        HStack {
                            Button("Start next") { perform { try session.startPending(token) } }
                                .disabled(!session.canStartPendingAction)
                                .accessibilityIdentifier("temporal-lab.a10-start")
                            Button("Skip next") { perform { try session.skipPending(token) } }
                                .accessibilityIdentifier("temporal-lab.a10-skip")
                            Button("Hide for now") { perform { try session.hidePending(token) } }
                                .accessibilityIdentifier("temporal-lab.a10-hide")
                        }
                        .accessibilityIdentifier("temporal-lab.a10-pending-actions")
                        if session.pendingStartRequiresClockAdvance {
                            Text("Advance virtual time at least one second before Start so the current Actual has positive duration.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("temporal-lab.a10-start-time-hint")
                        }
                    } else if details.promptState != .visible {
                        Text(details.retryDelay == .off
                             ? "Prompt hidden. Pending remains; retry is off for this fixture, so the prompt will not reappear automatically."
                             : (details.promptState == .hiddenAfterFinalRetry
                                ? "Prompt hidden after its final retry. Pending remains until its policy boundary."
                                : "Prompt hidden. Pending remains until its configured final retry boundary."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("temporal-lab.a10-pending-hidden")
                    } else if session.availability != .activeUnlocked {
                        Text("Actions are suppressed while \(session.availabilityLabel).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This occurrence is outside its Start/Skip window; Pending remains for its policy boundary.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                Button("+1s") { perform { try session.stepClock(seconds: 1) } }
                    .accessibilityIdentifier("temporal-lab.a10-step-one-second")
                Button("+15s") { perform { try session.stepClock(seconds: 15) } }
                    .accessibilityIdentifier("temporal-lab.a10-step-fifteen-seconds")
                Button("+1m") { perform { try session.stepClock(seconds: 60) } }
                    .accessibilityIdentifier("temporal-lab.a10-step-one-minute")
                Button("Advance to next heads-up") { perform { try session.advanceToNextHeadsUp() } }
                    .disabled(!session.canAdvanceToNextHeadsUp)
                    .accessibilityIdentifier("temporal-lab.a10-next-heads-up")
                Button("Advance to next countdown") { perform { try session.advanceToNextCountdown() } }
                    .disabled(!session.canAdvanceToNextCountdown)
                    .accessibilityIdentifier("temporal-lab.a10-next-countdown")
                Button("Advance to next boundary") { perform { try session.advanceToNextBoundary() } }
                    .disabled(!session.deadlineSchedulerIsArmed)
                    .accessibilityIdentifier("temporal-lab.a10-next-boundary")
            }

            if !session.askFirstOutcomes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ask First outcomes").font(.caption.bold())
                    ForEach(Array(session.askFirstOutcomes.enumerated()), id: \.offset) { _, outcome in
                        Text("\(outcome.kind.rawValue) · occurrence …\(outcome.occurrenceID.uuidString.suffix(6)) · resolved \(Self.timestamp(outcome.resolvedAt))")
                            .font(.caption.monospaced())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Persisted Actual intervals · \(session.executionHistory.count)")
                    .font(.caption.bold())
                if session.executionHistory.isEmpty {
                    Text("No Actual intervals recorded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.executionHistory, id: \.executionID) { interval in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(interval.kind.rawValue.capitalized) · \(Self.timestamp(interval.startedAt))–\(interval.endedAt.map(Self.timestamp) ?? "open") · execution …\(interval.executionID.uuidString.suffix(6))")
                            Text("\(interval.plannedOccurrenceID.flatMap(session.occurrenceTitle(for:)) ?? "unbound") · occurrence …\(interval.plannedOccurrenceID?.uuidString.suffix(6) ?? "none") · \(interval.reasonCode)")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.monospaced())
                        .accessibilityIdentifier("temporal-lab.a10-actual-\(interval.executionID.uuidString)")
                    }
                }
            }

            HStack {
                Text("Receipts · \(session.snapshot.actionReceipts.count) · Pending/outcome events · \(session.snapshot.actionEvents.count)")
                Spacer()
                Button("Close A10 run") {
                    session.close()
                    sessionOwner.transitionSession = nil
                }
                .accessibilityIdentifier("temporal-lab.a10-close")
            }
            .font(.caption)

            Text("Temporary repository: \(session.storePath)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
            if let error = session.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func loadScenario() {
        sessionOwner.transitionSession?.close()
        sessionOwner.transitionSession = nil
        errorMessage = nil
        do {
            let configuration = M3TransitionLabConfiguration(
                firstKind: firstKind,
                secondKind: secondKind,
                gap: gap
            )
            sessionOwner.transitionSession = try M3AutoStartLabSession.openTransitionScenario(configuration: configuration)
        } catch {
            errorMessage = "A10 Lab fixture could not be opened. Shared Lab and production data are unchanged. \(error)"
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { errorMessage = String(describing: error) }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss 'UTC'"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

private extension M3AutoStartLabSession {
    func occurrenceTitle(for id: UUID) -> String? {
        guard let occurrence = snapshot.plannedOccurrences.first(where: {
            $0.occurrenceID == id
        }) else { return nil }
        return title(for: occurrence)
    }
}
#endif
