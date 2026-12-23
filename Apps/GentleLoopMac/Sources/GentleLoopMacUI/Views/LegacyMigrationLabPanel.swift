#if DEBUG
import SwiftUI

struct LegacyMigrationLabPanel: View {
    let session: LegacyMigrationLabSession

    var body: some View {
        GroupBox("Legacy migration · isolated example") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Try a fixed copy of example JSON data: two planned blocks, one completed Focus and one active Focus. Your real data and Lab timeline stay unchanged.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Run Successful Example") { Task { await session.runSuccess() } }
                        .accessibilityIdentifier("legacy-migration.success")
                    Button("Run Recoverable Failure") { Task { await session.runRecoverableFailure() } }
                        .accessibilityIdentifier("legacy-migration.failure")
                }
                .disabled(session.isBusy || session.phase == .blocked)
                result
                    .accessibilityIdentifier("legacy-migration.result")
                Text("Example only · Clear History safeguards and full recovery are still pending. These controls replace the previous example; Clear Lab Data removes its copies and results.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .accessibilityIdentifier("legacy-migration.panel")
    }

    @ViewBuilder private var result: some View {
        switch session.phase {
        case .ready:
            Text("Ready to copy and migrate the example.").foregroundStyle(.secondary)
        case .running:
            ProgressView("Copying, checking and reopening the example…")
        case .clearing:
            ProgressView("Clearing the example…")
        case .retryAvailable:
            VStack(alignment: .leading, spacing: 6) {
                Label("Example stopped safely before adoption", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text("The test interruption left the original example and its copy unchanged. The backup matches, and no new store was adopted. Retry resumes with this same copy.")
                Button("Retry") { Task { await session.retry() } }
                    .accessibilityIdentifier("legacy-migration.retry")
            }
        case .succeeded(let evidence):
            VStack(alignment: .leading, spacing: 6) {
                Label("Example migrated and reopened", systemImage: "checkmark.circle")
                    .font(.headline).foregroundStyle(.green)
                Text("\(evidence.plannedCount) planned blocks · \(evidence.actualCount) activity records · \(evidence.quarantinedCount) quarantined")
                Text("Settings, identities, time boundaries and counts match after reopening. Original example and copied JSON bytes are unchanged. \(evidence.backupCount) verified backup(s).")
            }
        case .blocked:
            VStack(alignment: .leading, spacing: 6) {
                Label("Example could not be verified", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text("No success is assumed. The isolated copy is kept for this session. Clear Lab Data before starting a fresh example. Your real data is outside this check.")
            }
        }
    }
}
#endif
