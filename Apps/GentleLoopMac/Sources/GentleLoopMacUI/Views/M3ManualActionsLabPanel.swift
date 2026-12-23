#if DEBUG
import SwiftUI

import GentleLoopCore

struct M3ManualActionsLabPanel: View {
    let sessionOwner: TemporalLabCompatibilitySessionOwner
    @State private var errorMessage: String?

    private var session: M3ManualActionsLabSession? {
        sessionOwner.manualActionsSession
    }

    var body: some View {
        GroupBox("A11 · Manual State Actions & Rest Extension") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Run Focus Now, Rest Now, and +1/+5 Rest extensions through the production runtime action service and SQLite repository.")
                    .font(.callout)
                Text("Load creates a private temporary store. Closing the run or Temporal Lab removes it. The fixture never reads or writes production data or named/shared Lab scenarios.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let session {
                    fixture(session)
                } else {
                    Button("Load A11 Scenario") { loadScenario() }
                        .accessibilityIdentifier("temporal-lab.a11-load")
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("temporal-lab.a11-error")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("temporal-lab.a11-panel")
    }

    private func fixture(_ session: M3ManualActionsLabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Virtual time").foregroundStyle(.secondary)
                    Text(Self.timestamp(session.now)).monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a11-time")
                }
                GridRow {
                    Text("Current Actual").foregroundStyle(.secondary)
                    Text(currentSummary(session))
                        .accessibilityIdentifier("temporal-lab.a11-current")
                }
                GridRow {
                    Text("Next state boundary").foregroundStyle(.secondary)
                    Text(session.nextBoundaryAt.map(Self.timestamp) ?? "None")
                        .monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a11-next-boundary")
                }
                if let current = session.currentExtension {
                    GridRow {
                        Text("Rest extension").foregroundStyle(.secondary)
                        Text("\(current.totalSeconds / 60) / 15 min · ends \(Self.timestamp(current.effectiveEndAt))")
                            .monospacedDigit()
                            .accessibilityIdentifier("temporal-lab.a11-extension")
                    }
                } else if let deadline = session.extensionDeadline,
                          session.currentActual?.kind == .rest {
                    GridRow {
                        Text("Rest deadline").foregroundStyle(.secondary)
                        Text(Self.timestamp(deadline)).monospacedDigit()
                            .accessibilityIdentifier("temporal-lab.a11-extension")
                    }
                }
            }
            .font(.callout)

            HStack(spacing: 8) {
                if session.canStartFocusNow {
                    Button("Focus Now") { perform { try session.startFocusNow() } }
                        .accessibilityIdentifier("temporal-lab.a11-focus-now")
                }
                if session.canStartRestNow {
                    Button("Rest Now") { perform { try session.startRestNow() } }
                        .accessibilityIdentifier("temporal-lab.a11-rest-now")
                }
                if session.canEndTemporary {
                    Button("End temporary execution") { perform { try session.endTemporary() } }
                        .accessibilityIdentifier("temporal-lab.a11-end-temporary")
                }
                if session.currentActual?.kind == .rest {
                    if session.availableExtensions.contains(60) {
                        Button("+1 minute") { perform { try session.extendRest(bySeconds: 60) } }
                            .accessibilityIdentifier("temporal-lab.a11-extend-one")
                    }
                    if session.availableExtensions.contains(5 * 60) {
                        Button("+5 minutes") { perform { try session.extendRest(bySeconds: 5 * 60) } }
                            .accessibilityIdentifier("temporal-lab.a11-extend-five")
                    }
                    if session.availableExtensions.isEmpty {
                        Text("No legal extension remains for this Rest.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("temporal-lab.a11-no-extension")
                    }
                }
            }

            HStack(spacing: 8) {
                Button("+1 second") { perform { try session.stepClock(seconds: 1) } }
                    .accessibilityIdentifier("temporal-lab.a11-step-second")
                Button("+5 seconds") { perform { try session.stepClock(seconds: 5) } }
                    .accessibilityIdentifier("temporal-lab.a11-step-five-seconds")
                Button("+1 minute") { perform { try session.stepClock(seconds: 60) } }
                    .accessibilityIdentifier("temporal-lab.a11-step-minute")
                Button("Advance to next boundary") { perform { try session.advanceToNextBoundary() } }
                    .disabled(session.nextBoundaryAt == nil)
                    .accessibilityIdentifier("temporal-lab.a11-advance-boundary")
                Spacer()
                Button("Reload A11 Scenario") { loadScenario() }
                    .accessibilityIdentifier("temporal-lab.a11-reload")
                Button("Close A11 run") {
                    session.close()
                    sessionOwner.manualActionsSession = nil
                    errorMessage = nil
                }
                .accessibilityIdentifier("temporal-lab.a11-close")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Persisted Actual intervals · \(session.executionHistory.count)")
                    .font(.caption.bold())
                if session.executionHistory.isEmpty {
                    Text("No Actual intervals recorded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.executionHistory, id: \.executionID) { actual in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(actual.kind.rawValue.capitalized) · \(session.title(for: actual))")
                            Text("\(Self.timestamp(actual.startedAt))–\(actual.endedAt.map(Self.timestamp) ?? "open") · execution …\(actual.executionID.uuidString.suffix(6))")
                                .foregroundStyle(.secondary)
                            if actual.plannedOccurrenceID == nil,
                               actual.kind == .focus || actual.kind == .rest {
                                Text("temporary")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption.monospaced())
                        .accessibilityIdentifier("temporal-lab.a11-actual-\(actual.executionID.uuidString)")
                    }
                }
            }

            Text("Scheduled blocks unchanged · \(session.snapshot.plannedOccurrences.count) planned blocks")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("temporal-lab.a11-plan-count")
            Text("Temporary repository: \(session.storePath)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
    }

    private func currentSummary(_ session: M3ManualActionsLabSession) -> String {
        guard let current = session.currentActual else {
            return "None · no Actual yet"
        }
        let binding = current.plannedOccurrenceID == nil
            ? "temporary"
            : "bound to \(session.title(for: current))"
        return "\(current.kind.rawValue.capitalized) · \(binding) · execution …\(current.executionID.uuidString.suffix(6))"
    }

    private func loadScenario() {
        sessionOwner.manualActionsSession?.close()
        sessionOwner.manualActionsSession = nil
        errorMessage = nil
        do {
            sessionOwner.manualActionsSession = try M3ManualActionsLabSession.openIsolated()
        } catch {
            errorMessage = "A11 Lab fixture could not be opened. Production and shared Lab data are unchanged. \(error)"
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss 'UTC'"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
#endif
