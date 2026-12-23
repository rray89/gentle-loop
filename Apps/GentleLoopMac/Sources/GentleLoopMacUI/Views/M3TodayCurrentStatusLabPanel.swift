#if DEBUG
import SwiftUI

@MainActor
struct M3TodayCurrentStatusLabPanel: View {
    @State private var example: M3TodayCurrentStatusLabSession.Example = .focusPendingRest
    @State private var session: M3TodayCurrentStatusLabSession?
    @State private var loadError: String?

    var body: some View {
        GroupBox("A20 · Current Status & Actions") {
            VStack(alignment: .leading, spacing: 14) {
                Text("Private Debug Lab · real A08/A11/A12/A16/A17 services. Virtual time stays paused until an explicit Lab advance. No system monitor or overlay is created.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top) {
                    Picker("Example", selection: $example) {
                        ForEach(M3TodayCurrentStatusLabSession.Example.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .accessibilityIdentifier("a20.lab.example")
                    Button("Load example", action: load)
                        .accessibilityIdentifier("a20.lab.load")
                }
                if let session {
                    if let status = session.status {
                        M3TodayCurrentStatusView(presentation: status.presentation(at: session.now)) { action in
                            perform { try session.perform(action) }
                        }
                    } else {
                        Text("Current status is unavailable. Load a fresh example to continue.")
                            .foregroundStyle(.secondary)
                    }
                    labControls(session)
                    Text("Private store: \(session.storePath)")
                        .font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    if [.unknown, .unavailable].contains(session.example) {
                        Text("Synthetic read-only presentation fixture. No lifecycle event or crash is claimed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if session.example.isRecovery {
                        Text("A17 uses a synthetic initial Idle/Focus baseline and real same-store marker/recovery transactions. Historical Unknown or Unavailable is not the current execution. Runtime controls are unavailable for this recovery adapter.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error = session.errorMessage {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                if let loadError { Text(loadError).font(.caption).foregroundStyle(.red) }
            }
            .padding(8)
        }
        .onDisappear { session?.close(); session = nil }
    }

    @ViewBuilder
    private func labControls(_ session: M3TodayCurrentStatusLabSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Debug controls · \(timestamp(session.now)) fixture")
                .font(.caption.bold())
            if session.supportsClockControls {
                HStack {
                    Button("Advance +1s") { perform { try session.advance(seconds: 1) } }
                    Button("Advance +5m") { perform { try session.advance(seconds: 5 * 60) } }
                    if session.example != .restModes {
                        boundary("Adjacent Rest C", minute: 30, session: session)
                        boundary("Rest-end gap", minute: 45, session: session)
                    }
                }
                if session.example != .restModes {
                    HStack {
                        boundary("Next Focus D", minute: 50, session: session)
                        Button("Tracking end") {
                            perform { try session.advance(to: M3AskFirstLabScenario.workdayEnd.addingTimeInterval(1)) }
                        }
                        .disabled(session.now >= M3AskFirstLabScenario.workdayEnd)
                        if session.supportsAway {
                            if session.isAway {
                                Button("Return from Away") { perform { try session.returnFromAway() } }
                            } else {
                                Button("Simulate Away") { perform { try session.enterAway() } }
                            }
                        }
                    }
                    Text("After Start, a manual switch, or Away, Advance +1s before the next transition. All intervals must have positive duration.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if session.example == .recoveryReady, session.recoveryReceipt == nil {
                HStack {
                    Button("Record clean exit & recover") {
                        recover(session, cleanExit: true)
                    }
                    Button("Recover running marker") {
                        recover(session, cleanExit: false)
                    }
                }
            }
        }
        .disabled(session.isBusy || session.isClosed)
        .accessibilityIdentifier("a20.lab.controls")
    }

    private func boundary(_ title: String, minute: Int, session: M3TodayCurrentStatusLabSession) -> some View {
        let target = M3AskFirstLabScenario.start.addingTimeInterval(Double(minute) * 60)
        return Button(title) { perform { try session.advance(to: target) } }
            .disabled(session.now >= target)
    }

    private func recover(_ session: M3TodayCurrentStatusLabSession, cleanExit: Bool) {
        perform { try session.reopenAndRecover(
            at: M3AskFirstLabScenario.start.addingTimeInterval(65 * 60), cleanExit: cleanExit) }
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        return formatter.string(from: date)
    }

    private func load() {
        session?.close()
        session = nil
        do {
            session = try M3TodayCurrentStatusLabSession.openIsolated(example)
            loadError = nil
        } catch { loadError = "The private A20 example could not open: \(error)" }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); loadError = nil }
        catch { loadError = "Lab operation did not complete: \(error)" }
    }
}
#endif
