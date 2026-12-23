#if DEBUG
import SwiftUI

import GentleLoopCore

struct M3AutoStartLabPanel: View {
    let sessionOwner: TemporalLabCompatibilitySessionOwner
    @State private var loadError: String?

    private var session: M3AutoStartLabSession? { sessionOwner.autoStartSession }

    var body: some View {
        GroupBox("Auto Start · A09 isolated Lab") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Ask First remains the default. Auto Start is an explicit opt-in for this isolated Lab fixture only.")
                    .font(.callout)
                Text("The countdown and started indication appear inline here. This slice has no notification, pointer popup, production setting, or macOS lifecycle hookup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let session {
                    fixture(session)
                } else {
                    Button("Load A09 Auto Start Scenario", action: loadScenario)
                        .accessibilityIdentifier("temporal-lab.a09-load")
                }

                if let loadError {
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("temporal-lab.a09-panel")
    }

    @ViewBuilder
    private func fixture(_ session: M3AutoStartLabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Reload A09 Scenario") { loadScenario() }
                    .accessibilityIdentifier("temporal-lab.a09-reload")
                Toggle("Enable Auto Start for this Lab fixture", isOn: Binding(
                    get: { session.autoStartEnabled },
                    set: { session.setAutoStartEnabled($0) }
                ))
                .disabled(session.strategyIsLocked)
                .accessibilityIdentifier("temporal-lab.a09-opt-in")
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Virtual time").foregroundStyle(.secondary)
                    Text(Self.timestamp(session.now)).monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a09-time")
                }
                GridRow {
                    Text("Lab policy").foregroundStyle(.secondary)
                    Text(session.autoStartEnabled ? "Auto Start · opted in" : "Ask First · default")
                }
                GridRow {
                    Text("Session evidence").foregroundStyle(.secondary)
                    Text(session.availabilityLabel)
                        .accessibilityIdentifier("temporal-lab.a09-availability")
                }
                GridRow {
                    Text("Next scheduled block").foregroundStyle(.secondary)
                    if let occurrence = session.nextScheduledBlock {
                        Text("\(session.nextScheduledBlockTitle ?? occurrence.kind.rawValue.capitalized) · \(Self.timestamp(occurrence.startsAt))–\(Self.timestamp(occurrence.endsAt))")
                            .accessibilityIdentifier("temporal-lab.a09-next-block")
                    } else {
                        Text("None")
                            .accessibilityIdentifier("temporal-lab.a09-next-block")
                    }
                }
            }
            .font(.callout)

            if let countdown = session.countdown {
                Label("\(countdown.secondsRemaining) · \(session.nextScheduledBlockTitle ?? countdown.occurrence.kind.rawValue.capitalized)", systemImage: "timer")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .accessibilityIdentifier("temporal-lab.a09-countdown")
            }
            if let confirmation = session.startedConfirmation {
                Label(confirmation, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("temporal-lab.a09-started")
            }
            if let message = session.suppressionMessage {
                Label(message, systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("temporal-lab.a09-suppressed")
            }
            if session.autoStartEnabled && session.strategyIsLocked {
                Text("Auto Start authorization is locked for this fixture; reload to begin a new experiment.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("The countdown has no cancel or keep-current action. A08 owns the Ask First action path.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("+1s") { perform { try session.stepClock(seconds: 1) } }
                    .accessibilityIdentifier("temporal-lab.a09-step-one-second")
                Button("+1m") { perform { try session.stepClock(seconds: 60) } }
                    .accessibilityIdentifier("temporal-lab.a09-step-one-minute")
                Button("Advance to next countdown") { perform { try session.advanceToNextCountdown() } }
                    .disabled(!session.canAdvanceToNextCountdown)
                    .accessibilityIdentifier("temporal-lab.a09-next-countdown")
                Button("Advance to next boundary") { perform { try session.advanceToNextBoundary() } }
                    .disabled(session.deadlineSchedulerIsArmed == false)
                    .accessibilityIdentifier("temporal-lab.a09-next-boundary")
            }

            HStack(spacing: 8) {
                Button(session.availability == .away ? "Return from Lab Away" : "Simulate Lab Away") {
                    perform { try session.simulateAway(isActive: session.availability != .away) }
                }
                .disabled(session.availability == .away ? !session.canReturnFromAway : !session.canSimulateAway)
                .accessibilityIdentifier("temporal-lab.a09-away")
                Button("Mark Lab Unavailable") { perform { try session.markUnavailable() } }
                    .disabled(!session.canMarkUnavailable)
                    .accessibilityIdentifier("temporal-lab.a09-unavailable")
                Text("Typed Lab evidence only; these controls do not signal macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = session.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Actual execution history")
                    .font(.caption.bold())
                if session.executionHistory.isEmpty {
                    Text("No executions recorded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.executionHistory, id: \.executionID) { interval in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(Self.actualTitle(interval, session: session))
                            Text("\(Self.timestamp(interval.startedAt))–\(interval.endedAt.map(Self.timestamp) ?? "open")")
                            Text("id …\(interval.executionID.uuidString.suffix(6))")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.monospaced())
                        .accessibilityIdentifier("temporal-lab.a09-execution-\(interval.executionID.uuidString)")
                    }
                }
            }
            .padding(.top, 3)

            Text("Temporary repository: \(session.storePath)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
    }

    private func loadScenario() {
        sessionOwner.autoStartSession?.close()
        sessionOwner.autoStartSession = nil
        loadError = nil
        do {
            sessionOwner.autoStartSession = try M3AutoStartLabSession.openIsolated()
        } catch {
            loadError = "A09 Lab fixture could not be opened. Existing Temporal Lab data is unchanged. \(error)"
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { loadError = String(describing: error) }
    }

    private static func actualTitle(_ interval: M3ActualInterval, session: M3AutoStartLabSession) -> String {
        guard let occurrenceID = interval.plannedOccurrenceID,
              let occurrence = session.snapshot.plannedOccurrences.first(where: {
                  $0.occurrenceID == occurrenceID
              })
        else {
            return interval.kind.rawValue.capitalized
        }
        return "\(interval.kind.rawValue.capitalized) · \(session.title(for: occurrence))"
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss 'UTC'"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
#endif
