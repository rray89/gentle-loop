#if DEBUG
import SwiftUI

import GentleLoopCore

struct M3ProtectedRestLabPanel: View {
    @State private var origin: M3ProtectedRestLabOrigin = .focus
    @State private var resolution: M3ProtectedRestLabResolution = .nextFocus
    @State private var useAutoStart = false
    @State private var session: M3ProtectedRestLabSession?
    @State private var loadError: String?

    var body: some View {
        GroupBox("Protected Rest · A15 isolated Lab") {
            VStack(alignment: .leading, spacing: 10) {
                Text("This fixture persists Protected Rest decisions in its own SQLite store. Signals are injected by these controls; no native application listener is active.")
                    .font(.callout)
                Text("In scope: Focus or Idle origin, Ask First or Auto Start, five continuous seconds, the 180-second boundary, Rest Now, Away cleanup, and the final suppression boundary.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let session {
                    loadedFixture(session)
                } else {
                    fixtureOptions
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
        .accessibilityIdentifier("temporal-lab.a15-panel")
        .onDisappear {
            session?.close()
            session = nil
        }
    }

    private var fixtureOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Origin Actual", selection: $origin) {
                Text("Focus").tag(M3ProtectedRestLabOrigin.focus)
                Text("Idle").tag(M3ProtectedRestLabOrigin.idle)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("temporal-lab.a15-origin")

            Picker("Resolution boundary", selection: $resolution) {
                Text("Next Focus").tag(M3ProtectedRestLabResolution.nextFocus)
                Text("Tracking end").tag(M3ProtectedRestLabResolution.trackingEnd)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("temporal-lab.a15-resolution")

            Toggle("Use Auto Start policy", isOn: $useAutoStart)
                .accessibilityIdentifier("temporal-lab.a15-auto-policy")

            Button("Load isolated A15 fixture", action: loadScenario)
                .accessibilityIdentifier("temporal-lab.a15-load")

            Text("Adjacent Rest fixtures are rejected before the store is installed and have no control here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func loadedFixture(_ session: M3ProtectedRestLabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Change fixture") { changeFixture() }
                    .accessibilityIdentifier("temporal-lab.a15-change-fixture")
                Button("Reload fixture") { loadScenario() }
                    .accessibilityIdentifier("temporal-lab.a15-reload")
                Button("Reopen SQLite") { perform { try session.reopenRepository() } }
                    .accessibilityIdentifier("temporal-lab.a15-reopen")
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Virtual time").foregroundStyle(.secondary)
                    Text(Self.timestamp(session.now)).monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a15-time")
                }
                GridRow {
                    Text("Policy").foregroundStyle(.secondary)
                    Text(session.strategyLabel)
                        .accessibilityIdentifier("temporal-lab.a15-policy")
                }
                GridRow {
                    Text("Protected state").foregroundStyle(.secondary)
                    Text(session.protectedStateDescription)
                        .accessibilityIdentifier("temporal-lab.a15-state")
                }
                GridRow {
                    Text("Ask First Pending").foregroundStyle(.secondary)
                    Text(session.pendingDescription)
                        .accessibilityIdentifier("temporal-lab.a15-pending")
                }
                GridRow {
                    Text("Current Actual").foregroundStyle(.secondary)
                    Text(session.currentActualDescription)
                        .accessibilityIdentifier("temporal-lab.a15-actual")
                }
                GridRow {
                    Text("Protected outcome").foregroundStyle(.secondary)
                    Text(session.outcomeDescription)
                        .accessibilityIdentifier("temporal-lab.a15-outcome")
                }
                GridRow {
                    Text("Ask First outcome").foregroundStyle(.secondary)
                    Text(session.askOutcomeDescription)
                        .accessibilityIdentifier("temporal-lab.a15-ask-outcome")
                }
                GridRow {
                    Text("Clear timer").foregroundStyle(.secondary)
                    Text(session.clearCandidateDescription)
                        .accessibilityIdentifier("temporal-lab.a15-clear")
                }
            }
            .font(.callout)

            HStack(spacing: 8) {
                Button("Ask First at T") { perform { try session.offerAskFirstAtBoundary() } }
                    .disabled(!session.usesAskFirst || session.protectedState != nil || session.pending != nil)
                    .accessibilityIdentifier("temporal-lab.a15-ask-at-t")
                Button("Protected app") { perform { try session.signalProtectedApp() } }
                    .accessibilityIdentifier("temporal-lab.a15-signal-protected")
                Button("Gentle Loop") { perform { try session.signalGentleLoop() } }
                    .accessibilityIdentifier("temporal-lab.a15-signal-gentle-loop")
                Button("Other app") { perform { try session.signalOtherNonProtectedApp() } }
                    .accessibilityIdentifier("temporal-lab.a15-signal-other")
            }

            HStack(spacing: 8) {
                Button("Remove protection") { perform { try session.removeSelectedProtection() } }
                    .disabled(session.protectedState == nil || session.isAway)
                    .accessibilityIdentifier("temporal-lab.a15-remove-protection")
                Button("Unknown") { perform { try session.signalUnknown() } }
                    .accessibilityIdentifier("temporal-lab.a15-signal-unknown")
                Button("Unavailable") { perform { try session.signalUnavailable() } }
                    .accessibilityIdentifier("temporal-lab.a15-signal-unavailable")
                Button("Check clear timer") { perform { try session.checkStableClear() } }
                    .disabled(session.clearCandidate == nil)
                    .accessibilityIdentifier("temporal-lab.a15-check-clear")
            }

            HStack(spacing: 8) {
                Button("+1s") { perform { try session.advanceClock(seconds: 1) } }
                    .accessibilityIdentifier("temporal-lab.a15-step-one-second")
                Button("+4.999s") { perform { try session.advanceClock(seconds: 4.999) } }
                    .accessibilityIdentifier("temporal-lab.a15-step-4999ms")
                Button("+5s") { perform { try session.advanceClock(seconds: 5) } }
                    .accessibilityIdentifier("temporal-lab.a15-step-five-seconds")
                Button("+1m") { perform { try session.advanceClock(seconds: 60) } }
                    .accessibilityIdentifier("temporal-lab.a15-step-one-minute")
                Button("+180s") { perform { try session.advanceClock(seconds: 180) } }
                    .accessibilityIdentifier("temporal-lab.a15-step-180-seconds")
                Button("Next resolution") { perform { try session.advanceToNextResolution() } }
                    .accessibilityIdentifier("temporal-lab.a15-next-resolution")
            }

            HStack(spacing: 8) {
                Button("Rest Now") { perform { try session.restNow() } }
                    .disabled(!session.canRestNow)
                    .accessibilityIdentifier("temporal-lab.a15-rest-now")
                Button("Start Ask First Rest") {
                    perform { try session.startReleasedAskRest() }
                }
                .disabled(!session.canStartReleasedAskRest)
                .accessibilityIdentifier("temporal-lab.a15-start-released-ask")
                Button(session.isAway ? "Return from Away" : "Simulate Away") {
                    perform { try session.simulateAway(isActive: !session.isAway) }
                }
                .accessibilityIdentifier("temporal-lab.a15-away")
            }

            if let message = session.lastActionMessage {
                Text(message)
                    .font(.caption)
                    .accessibilityIdentifier("temporal-lab.a15-last-action")
            }
            if let error = session.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Actual execution history")
                    .font(.caption.bold())
                ForEach(session.executionHistory, id: \.executionID) { interval in
                    Text(session.actualHistoryRow(interval))
                        .font(.caption.monospaced())
                        .accessibilityIdentifier("temporal-lab.a15-execution-" + interval.executionID.uuidString)
                }
            }
            .padding(.top, 3)

            Text("Temporary SQLite store: " + session.storePath)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
            Text("Out of scope: native frontmost observation, production selection, notifications, overlays, adjacent Rest, and relaunch time recovery.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func loadScenario() {
        session?.close()
        session = nil
        loadError = nil
        do {
            let strategy: M3ProtectedRestStrategy = useAutoStart
                ? .autoStart
                : .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
            session = try M3ProtectedRestLabSession.openIsolated(
                origin: origin,
                resolution: resolution,
                strategy: strategy
            )
        } catch {
            loadError = "The A15 isolated fixture was not opened. No existing Temporal Lab store was changed. "
                + String(describing: error)
        }
    }

    private func changeFixture() {
        session?.close()
        session = nil
        loadError = nil
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { loadError = String(describing: error) }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss 'UTC'"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
#endif
