#if DEBUG
import SwiftUI

import GentleLoopCore

/// A08 actions are exposed only while the isolated A08 scenario is loaded.
/// They call the same runtime service and repository transaction as its clock
/// boundaries; the panel never edits Actual or Pending rows directly.
struct M3AskFirstLabPanel: View {
    let session: TemporalLabSession
    let onScenarioLoaded: (Date) -> Void
    @State private var message: String?
    @State private var error: String?

    func loadScenarioAndNotifyParent() throws {
        try session.loadAskFirstScenario()
        onScenarioLoaded(session.clock.read().wallTime)
    }

    var body: some View {
        GroupBox("Ask First · A08 isolated Lab") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Load A08 Ask First Scenario") {
                        perform {
                            try loadScenarioAndNotifyParent()
                            message = "A08 scenario loaded at 09:00 UTC. Existing named scenarios are preserved."
                        }
                    }
                    .accessibilityIdentifier("temporal-lab.a08-load")
                    Text("Replaces current Lab data with a fixed native-runtime scenario. It writes only to this Lab store.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if session.isAskFirstScenario {
                    HStack(spacing: 18) {
                        Picker("Topology", selection: Binding(
                            get: { session.askFirstTopology },
                            set: { session.configureAskFirst(topology: $0, retryDelay: session.askFirstRetryDelay) }
                        )) {
                            Text("Asymmetric").tag(M3AskFirstTopology.asymmetric)
                            Text("Symmetric").tag(M3AskFirstTopology.symmetric)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 300)
                        .accessibilityIdentifier("temporal-lab.a08-topology")

                        Picker("Final retry", selection: Binding(
                            get: { session.askFirstRetryDelay },
                            set: { session.configureAskFirst(topology: session.askFirstTopology, retryDelay: $0) }
                        )) {
                            Text("Off").tag(M3AskFirstRetryDelay.off)
                            Text("1 minute").tag(M3AskFirstRetryDelay.oneMinute)
                            Text("5 minutes").tag(M3AskFirstRetryDelay.fiveMinutes)
                            Text("10 minutes").tag(M3AskFirstRetryDelay.tenMinutes)
                        }
                        .frame(width: 180)
                        .accessibilityIdentifier("temporal-lab.a08-retry")
                        Button("Advance +1s") {
                            perform { try session.stepClock(seconds: 1) }
                        }
                        .accessibilityIdentifier("temporal-lab.a08-step-one-second")
                        Spacer()
                        Button("Sync Ask First at Current Time") {
                            perform { _ = try session.advanceAskFirstAtCurrentTime() }
                        }
                        .accessibilityIdentifier("temporal-lab.a08-sync")
                        .disabled(!session.awayCoordinator.activeReasons.isEmpty)
                    }

                    stateSummary(at: session.clock.read().wallTime)
                } else {
                    Text("Load the A08 scenario to compare topology and practice Start, Skip, Hide, retry, and no-response boundaries. It replaces current Lab data; named scenarios are preserved.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }

                if session.isAskFirstScenario {
                    Text("In this Lab, Start begins at the current virtual time. Hide keeps Pending and its original retry deadline. Advancing time does not replay a missed occurrence.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
        .onChange(of: session.repositoryGeneration, initial: true) { _, _ in
            message = nil
            error = nil
        }
    }

    @ViewBuilder
    private func stateSummary(at now: Date) -> some View {
        let snapshot = session.snapshot
        let currentActual = snapshot.actualIntervals.first { $0.endedAt == nil }
        let currentPending = try? M3PendingPayload.current(in: snapshot.actionEvents)
        let currentOutcomes = (try? M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).map(\.1)) ?? []

        VStack(alignment: .leading, spacing: 8) {
            if let confirmation = session.askFirstLightConfirmation {
                Label(confirmation, systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("temporal-lab.a08-light-confirmation")
            }

            Text("Actual: \(currentActual.map(actualLabel) ?? "Not tracked")")
                .font(.subheadline.bold())
            Text("Runtime execution: \(currentActual?.executionID.uuidString ?? "None")")
                .font(.caption.monospaced()).foregroundStyle(.secondary)

            if let pending = currentPending,
               pending.status != .closed,
               let details = pending.askFirst {
                let inWindow = details.occurrenceStartsAt <= now && now < details.occurrenceEndsAt
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pending: \(occurrenceTitle(pending.occurrenceID)) · \(pending.status.rawValue)")
                        .font(.subheadline.bold())
                    Text("Window: \(timestamp(details.occurrenceStartsAt)) → \(timestamp(details.occurrenceEndsAt)) · plan revision \(details.planRevision)")
                    Text("Ask boundary: \(timestamp(details.initialBoundary)) · retry: \(retryLabel(details.retryDelay))")
                    if let retryAt = details.finalRetryAt {
                        Text("Final retry delivered: \(timestamp(retryAt))")
                    }
                    if details.continuingFocusExecutionID != nil {
                        Text("Focus continues while this Rest is pending. Coming Next: \(occurrenceTitle(pending.occurrenceID))")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Waiting state: \(currentActual?.kind == .idle ? "Idle" : "none")")
                            .foregroundStyle(.secondary)
                    }
                    if pending.status == .awaitingDecision && inWindow
                        && details.promptState == .visible
                        && session.awayCoordinator.activeReasons.isEmpty {
                        let token = M3AskFirstPendingToken(pending)
                        let needsPositiveDuration = currentActual.map { now <= $0.startedAt } ?? false
                        HStack {
                            Button("Start \(details.targetKind.rawValue.capitalized)") {
                                perform { _ = try session.startAskFirstPending(token) }
                            }
                            .accessibilityIdentifier("temporal-lab.a08-start")
                            .disabled(needsPositiveDuration)
                            Button("Skip \(details.targetKind.rawValue.capitalized)") {
                                perform { _ = try session.skipAskFirstPending(token) }
                            }
                            .accessibilityIdentifier("temporal-lab.a08-skip")
                            Button("Hide for now") {
                                perform { _ = try session.hideAskFirstPending(token) }
                            }
                            .accessibilityIdentifier("temporal-lab.a08-hide")
                        }
                        if needsPositiveDuration {
                            Text("Advance the Lab clock at least one second before Start so the Idle interval has positive duration.")
                                .foregroundStyle(.secondary)
                        }
                    } else if pending.status == .awaitingDecision {
                        Text(details.promptState == .visible
                             ? "This occurrence is outside its Start/Skip window; Pending remains for its policy boundary."
                             : "Prompt hidden. Pending remains; a final retry may restore the prompt if it is still before the occurrence end.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This Pending is terminal and will not be replayed.")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .padding(8)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text("Pending: None")
                    .font(.subheadline)
            }

            if !currentOutcomes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ask First outcomes")
                        .font(.caption.bold())
                    ForEach(currentOutcomes.sorted { $0.resolvedAt < $1.resolvedAt }.suffix(5), id: \.generationID) { outcome in
                        Text("\(occurrenceTitle(outcome.occurrenceID)): \(outcomeLabel(outcome.kind)) · \(timestamp(outcome.resolvedAt))")
                            .font(.caption.monospaced())
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actualLabel(_ actual: M3ActualInterval) -> String {
        let kind = actual.kind.rawValue.capitalized
        guard let occurrenceID = actual.plannedOccurrenceID else { return "\(kind) · temporary/unbound" }
        return "\(kind) · \(occurrenceTitle(occurrenceID))"
    }

    private func occurrenceTitle(_ id: UUID) -> String {
        switch id {
        case M3AskFirstLabScenario.focusA: "Focus A"
        case M3AskFirstLabScenario.restB: "Rest B"
        case M3AskFirstLabScenario.restC: "Rest C"
        case M3AskFirstLabScenario.focusD: "Focus D"
        case M3AskFirstLabScenario.focusE: "Focus E"
        case M3AskFirstLabScenario.restF: "Rest F"
        case M3AskFirstLabScenario.focusG: "Focus G"
        case M3AskFirstLabScenario.restH: "Rest H"
        case M3AskFirstLabScenario.focusI: "Focus I"
        case M3AskFirstLabScenario.restJ: "Rest J"
        case M3AskFirstLabScenario.focusK: "Focus K"
        case M3AskFirstLabScenario.restL: "Rest L"
        default: "Unknown occurrence"
        }
    }

    private func retryLabel(_ delay: M3AskFirstRetryDelay) -> String {
        switch delay {
        case .off: "Off"
        case .oneMinute: "1 minute"
        case .fiveMinutes: "5 minutes"
        case .tenMinutes: "10 minutes"
        }
    }

    private func outcomeLabel(_ kind: M3AskFirstOutcomeKind) -> String {
        switch kind {
        case .started: "Started"
        case .skipped: "Skipped by user"
        case .expiredNoResponse: "Expired · no response"
        case .missedNoResponse: "Missed · no response"
        }
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "HH:mm:ss 'UTC'"
        return formatter.string(from: date)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil }
        catch { self.error = "Ask First Lab operation failed: \(error)"; message = nil }
    }
}
#endif
