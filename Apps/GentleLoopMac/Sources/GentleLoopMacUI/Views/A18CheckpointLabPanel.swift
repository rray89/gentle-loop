#if DEBUG
import SwiftUI

/// A bounded, isolated A18 tracking-end and recovery example. The panel owns
/// only its dedicated temporary session; it never receives the primary Lab
/// repository.
struct A18CheckpointLabPanel: View {
    @State private var session: A18CheckpointLabSession?
    @State private var sessionIsClosed = false
    @State private var errorMessage: String?

    var body: some View {
        GroupBox("Tracking-End Checkpoint · A18") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Use a dedicated synthetic store to close the Monday Focus at its configured 17:00 tracking end, inspect the saved checkpoint and receipt, then reopen that same store and recover at a fixed time.")
                    .font(.callout)

                Text("In scope — test these: tracking-end close, persisted checkpoint and receipt, and fixed-time same-store recovery.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("a18.checkpoint.scope.in")
                Text("Out of scope — do not test these: real crash or Force Quit (no live hooks), production/shared stores (isolated fixture only), Pending/A11, same-instant open/checkpoint, backup adoption, or the D5 recovery page (outside this slice).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("a18.checkpoint.scope.out")

                Button(session == nil ? "Load A18 Example" : "New A18 Example") {
                    loadExample()
                }
                .accessibilityIdentifier("a18.checkpoint.load")

                if let session {
                    sessionDetails(session)
                } else {
                    Text("No A18 example is loaded. Loading creates a private temporary store; the shared Lab store is not used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("a18.checkpoint.empty")
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("a18.checkpoint.error")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("a18.checkpoint.panel")
    }

    @ViewBuilder
    private func sessionDetails(_ session: A18CheckpointLabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("Close Focus at 17:00") {
                    perform { try $0.closeTracking() }
                }
                .disabled(sessionIsClosed || !session.canCloseTracking)
                .accessibilityIdentifier("a18.checkpoint.close-tracking")

                Button("Replay Close") {
                    perform { try $0.replayClose() }
                }
                .disabled(sessionIsClosed || !session.hasCloseCommand)
                .accessibilityIdentifier("a18.checkpoint.replay-close")
            }

            HStack(spacing: 8) {
                Button("Reopen & Recover · Same Day 17:05") {
                    perform { try $0.reopenAndRecover(nextDay: false) }
                }
                .disabled(sessionIsClosed || !session.canRecover)
                .accessibilityIdentifier("a18.checkpoint.recover-same-day")

                Button("Reopen & Recover · Tuesday 09:35") {
                    perform { try $0.reopenAndRecover(nextDay: true) }
                }
                .disabled(sessionIsClosed || !session.canRecover)
                .accessibilityIdentifier("a18.checkpoint.recover-next-day")
            }

            Button("Replay Recovery") {
                perform { try $0.replayRecovery() }
            }
            .disabled(sessionIsClosed || !session.hasRecoveryCommand)
            .accessibilityIdentifier("a18.checkpoint.replay-recovery")

            HStack {
                Button("Close Isolated Session") {
                    closeSession(session)
                }
                .disabled(sessionIsClosed)
                .accessibilityIdentifier("a18.checkpoint.close-session")

                if sessionIsClosed {
                    Text("Session detached; its temporary store and evidence remain at the path below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("a18.checkpoint.closed")
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                GridRow {
                    Text("Synthetic current time").foregroundStyle(.secondary)
                    Text(Self.timestamp(session.currentDate))
                        .font(.callout.monospacedDigit())
                        .accessibilityIdentifier("a18.checkpoint.current-time")
                }
                GridRow {
                    Text("Current Actual").foregroundStyle(.secondary)
                    Text(currentActualDescription(session.snapshot))
                        .accessibilityIdentifier("a18.checkpoint.current-actual")
                }
                GridRow {
                    Text("Runtime active execution").foregroundStyle(.secondary)
                    Text(session.snapshot.runtime?.activeExecutionID?.uuidString ?? "None")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("a18.checkpoint.active-execution")
                }
                GridRow {
                    Text("Session status").foregroundStyle(.secondary)
                    Text(session.status)
                        .accessibilityIdentifier("a18.checkpoint.status")
                }
            }
            .font(.callout)

            DisclosureGroup("Schedule snapshot · \(session.snapshot.plannedOccurrences.count)") {
                VStack(alignment: .leading, spacing: 4) {
                    if session.snapshot.plannedOccurrences.isEmpty {
                        Text("No captured schedule occurrences")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.snapshot.plannedOccurrences, id: \.occurrenceID) { occurrence in
                        Text("\(occurrence.kind.rawValue.capitalized) · \(Self.timestamp(occurrence.startsAt))–\(Self.timestamp(occurrence.endsAt)) · day \(occurrence.dateKey) · revision \(occurrence.planRevision)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .accessibilityIdentifier("a18.checkpoint.schedule-history")
            }

            DisclosureGroup("Latest recovery checkpoint") {
                if let checkpoint = latestRecoveryCheckpoint(in: session.snapshot) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Captured at \(Self.timestamp(checkpoint.at)) · store revision \(checkpoint.storeRevision)")
                            .font(.caption.monospaced())
                        Text("Open execution: \(checkpoint.openExecutionID?.uuidString ?? "None") · kind: \(checkpoint.openKind?.rawValue.capitalized ?? "None")")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        ForEach(checkpoint.historicalDays, id: \.id) { day in
                            Text("Captured Workday \(day.workday.localDayKey) · \(Self.timestamp(day.workday.startsAt))–\(Self.timestamp(day.workday.endsAt)) · \(day.workday.timeZoneIdentifier)")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                } else {
                    Text("No valid recovery checkpoint is available in the stored lifecycle journal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("a18.checkpoint.latest-recovery-checkpoint")

            DisclosureGroup("Persisted Actual history · \(session.snapshot.actualIntervals.count)") {
                VStack(alignment: .leading, spacing: 5) {
                    if session.snapshot.actualIntervals.isEmpty {
                        Text("No Actual intervals recorded")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.snapshot.actualIntervals, id: \.executionID) { interval in
                        Text("\(interval.kind.rawValue.capitalized) · \(Self.timestamp(interval.startedAt))–\(interval.endedAt.map(Self.timestamp) ?? "open") · \(interval.reasonCode) · execution \(interval.executionID.uuidString)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .accessibilityIdentifier("a18.checkpoint.actual-history")
            }

            DisclosureGroup("Lifecycle evidence · \(session.snapshot.lifecycleIntervals.count)") {
                VStack(alignment: .leading, spacing: 5) {
                    if session.snapshot.lifecycleIntervals.isEmpty {
                        Text("No lifecycle intervals recorded")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.snapshot.lifecycleIntervals, id: \.intervalID) { interval in
                        Text("\(interval.kind.rawValue.capitalized) · \(Self.timestamp(interval.startedAt))–\(interval.endedAt.map(Self.timestamp) ?? "open") · \(interval.reasonCode)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .accessibilityIdentifier("a18.checkpoint.lifecycle-history")
            }

            DisclosureGroup("Persisted action receipts · \(session.snapshot.actionReceipts.count)") {
                VStack(alignment: .leading, spacing: 4) {
                    if session.snapshot.actionReceipts.isEmpty {
                        Text("No action receipts recorded")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(session.snapshot.actionReceipts, id: \.operationID) { receipt in
                        Text(receipt.operationID.uuidString)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .accessibilityIdentifier("a18.checkpoint.receipt-history")
            }

            Text("Temporary store: \(session.storePath)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .accessibilityIdentifier("a18.checkpoint.store-path")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func currentActualDescription(_ snapshot: M3DataSnapshot) -> String {
        guard let interval = snapshot.actualIntervals.last(where: { $0.endedAt == nil }) else {
            return "None · no open Actual interval"
        }
        return "\(interval.kind.rawValue.capitalized) since \(Self.timestamp(interval.startedAt)) · execution \(interval.executionID.uuidString)"
    }

    private func latestRecoveryCheckpoint(in snapshot: M3DataSnapshot) -> A17LastValidCheckpoint? {
        try? A17LifecycleJournal.latestCheckpoint(in: snapshot.actionEvents)?.checkpoint
    }

    private func loadExample() {
        errorMessage = nil
        if let session, !sessionIsClosed {
            do {
                try session.close()
                sessionIsClosed = true
            } catch {
                errorMessage = "Could not detach the previous A18 session: \(error)"
                return
            }
        }

        do {
            session = try A18CheckpointLabSession.openIsolated()
            sessionIsClosed = false
        } catch {
            errorMessage = "Could not open a new isolated A18 example: \(error)"
        }
    }

    private func closeSession(_ session: A18CheckpointLabSession) {
        do {
            try session.close()
            sessionIsClosed = true
            errorMessage = nil
        } catch {
            errorMessage = "Could not detach the isolated A18 session: \(error)"
        }
    }

    private func perform(_ action: (A18CheckpointLabSession) throws -> Void) {
        guard let session else { return }
        do {
            try action(session)
            errorMessage = nil
        } catch {
            errorMessage = "A18 operation failed: \(error)"
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
#endif
