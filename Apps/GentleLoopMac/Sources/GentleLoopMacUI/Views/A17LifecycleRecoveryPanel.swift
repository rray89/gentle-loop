#if DEBUG
import SwiftUI

/// Standalone A17 fixture panel. The host owns the session and must not pass a
/// production repository into this view.
struct A17LifecycleRecoveryPanel: View {
    @Bindable var session: A17LifecycleRecoveryLabSession
    @State private var error: String?

    var body: some View {
        GroupBox("Lifecycle Recovery · A17") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Each example uses its own retained synthetic Core Data store. Clean Exit, Logout and Known Shutdown create Unavailable evidence; an unclean reopen, missing marker or malformed marker creates bounded Unknown evidence when a checkpoint exists.")
                    .font(.callout)

                Button("New A17 Example") {
                    perform { try session.createNewExample() }
                }
                .accessibilityIdentifier("a17.lifecycle.new-example")

                HStack {
                    DatePicker(
                        "Synthetic current time (UTC)",
                        selection: $session.currentTime,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .environment(\.calendar, utcCalendar)
                    .environment(\.timeZone, .gmt)
                    .accessibilityIdentifier("a17.lifecycle.now")
                    Spacer()
                    Button("Checkpoint Running") {
                        perform { try session.recordRunningCheckpoint() }
                    }
                    .accessibilityIdentifier("a17.lifecycle.checkpoint")
                }

                HStack {
                    Button("Record Clean Exit") {
                        perform { try session.recordCleanBoundary(.cleanExit) }
                    }
                    Button("Record Logout") {
                        perform { try session.recordCleanBoundary(.logout) }
                    }
                    Button("Record Known Shutdown") {
                        perform { try session.recordCleanBoundary(.knownShutdown) }
                    }
                }

                HStack {
                    Button("Write Malformed Marker") {
                        perform { try session.writeMalformedMarker() }
                    }
                    Button("Remove Marker") {
                        perform { try session.removeMarker() }
                    }
                    Button("Reopen Store Only") {
                        perform { try session.reopenWithoutRecovering() }
                    }
                    Button("Reopen & Recover") {
                        perform { try session.reopenAndRecover() }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("a17.lifecycle.recover")
                }

                Text("In scope — test these: move synthetic time forward, write a clean or running checkpoint, reopen the same A17 database, and inspect bounded intervals/current state. Unknown gaps should split at captured Workday edges and skip Away.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Out of scope — do not test these: real Quit/Force Quit hooks, production tracking or the normal Lab database, Pending/notification behavior, and extreme storage faults. This DEBUG fixture has no live lifecycle hooks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(session.status)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("a17.lifecycle.status")
                if let receipt = session.lastReceipt {
                    Text("Receipt \(receipt.operationID.uuidString) · revision \(receipt.resultingRevision)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("a17.lifecycle.error")
                }
                DisclosureGroup("Synthetic Actual history") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(session.snapshot.actualIntervals, id: \.executionID) { interval in
                            Text("\(interval.kind.rawValue) · \(A17LifecycleRecoveryLabSession.timestamp(interval.startedAt))–\(interval.endedAt.map(A17LifecycleRecoveryLabSession.timestamp) ?? "open") · \(interval.reasonCode)")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                }
                Text(session.storePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(session.isBusy)
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            error = nil
        } catch {
            self.error = "A17 operation failed safely; the Core Data transaction was rolled back when applicable. \(error)"
        }
    }
}
#endif
