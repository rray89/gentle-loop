import Foundation
import GentleLoopCore
import Observation
import SwiftUI

enum M3ApplicationHistoryFailure: Error {
    case pending, unsettledActivity
    /// History was cleared, but older scheduled-breaks days are not removed
    /// yet. Carries the completed clear's result when there is one.
    case scheduledBreaksPending(M3HistoryClearResult?)
}

@MainActor @Observable
final class HistorySettingsModel {
    private(set) var preview: M3HistoryClearPreview?
    private(set) var result: String?
    private(set) var error: String?
    private(set) var isBusy = false
    private(set) var requiresRecovery = false
    /// Older scheduled-breaks days still need to be removed for the last clear.
    private(set) var scheduledBreaksPending = false
    let legacyHistoryManagement: Bool
    let unavailableReason: String
    private let prepare: (@Sendable () async throws -> M3HistoryClearPreview)?
    private let commit: (@Sendable (M3HistoryClearPreview) async throws -> M3HistoryClearResult)?
    private let retry: (@Sendable () async throws -> M3HistoryClearResult)?
    private let retryScheduledBreaks: (@Sendable () async throws -> Void)?

    init(legacyHistoryManagement: Bool = false,
         unavailableReason: String = "History clearing is not supported for this data folder. Your data remains available and unchanged.") {
        prepare = nil; commit = nil; retry = nil; retryScheduledBreaks = nil
        self.legacyHistoryManagement = legacyHistoryManagement
        self.unavailableReason = unavailableReason
    }

    init(prepare: @escaping @Sendable () async throws -> M3HistoryClearPreview,
         commit: @escaping @Sendable (M3HistoryClearPreview) async throws -> M3HistoryClearResult,
         retry: (@Sendable () async throws -> M3HistoryClearResult)? = nil,
         retryScheduledBreaks: (@Sendable () async throws -> Void)? = nil,
         scheduledBreaksPending: Bool = false) {
        self.prepare = prepare; self.commit = commit; self.retry = retry
        self.retryScheduledBreaks = retryScheduledBreaks
        legacyHistoryManagement = false
        unavailableReason = ""
        if scheduledBreaksPending, retryScheduledBreaks != nil { markScheduledBreaksPending(nil) }
    }

    private static func cleared(_ result: M3HistoryClearResult) -> String {
        "\(result.removedCount) older records removed; \(result.retainedCount) records kept."
    }

    private func markScheduledBreaksPending(_ completed: M3HistoryClearResult?) {
        scheduledBreaksPending = true
        result = nil
        let done = completed.map { "Gentle Loop history was cleared (\(Self.cleared($0))) " } ?? "Gentle Loop history was cleared. "
        error = done + "Older scheduled-breaks days are not fully cleared yet: another calendar operation may be in progress, or some of their files could not be removed. Clear History is not complete. Retry in a moment; this also continues when Gentle Loop reopens or scheduled breaks next start."
    }

    func retryScheduledBreaksClear() async {
        guard !isBusy, scheduledBreaksPending, let retryScheduledBreaks else { return }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            try await retryScheduledBreaks()
            scheduledBreaksPending = false
            result = "History cleared. Older scheduled-breaks days were removed."
        } catch {
            markScheduledBreaksPending(nil)
        }
    }

    var isAvailable: Bool { prepare != nil && commit != nil }

    func openPreview() async {
        guard !isBusy, !requiresRecovery, !scheduledBreaksPending, let prepare else { return }
        isBusy = true; error = nil; result = nil
        defer { isBusy = false }
        do { preview = try await prepare() }
        catch { self.error = Self.unavailableReason(for: error) }
    }

    func cancel() { guard !isBusy else { return }; preview = nil }

    func confirm() async {
        guard !isBusy, let preview, let commit else { return }
        isBusy = true; error = nil
        defer { isBusy = false; self.preview = nil }
        do {
            let cleared = try await commit(preview)
            result = "History cleared. \(cleared.removedCount) older records removed; \(cleared.retainedCount) records kept. Backup and managed copies verified."
        } catch M3ApplicationHistoryFailure.scheduledBreaksPending(let cleared) {
            markScheduledBreaksPending(cleared)
        } catch M3HistoryRetentionError.stalePreview {
            error = "Saved activity or tracking settings changed. Open Clear History again to review the current cutoff."
        } catch M3ApplicationHistoryFailure.unsettledActivity {
            error = "An earlier activity still needs attention. Check Today, then open Clear History again. Nothing was cleared."
        } catch M3ApplicationHistoryFailure.pending {
            requiresRecovery = true
            error = "History clearing has not finished. Retry the saved request, or quit and reopen Gentle Loop to recover it. Changes are paused until recovery finishes."
        } catch {
            self.error = "History could not be cleared. Nothing is reported as complete. Try again after other activity finishes."
        }
    }

    func retryRecovery() async {
        guard !isBusy, requiresRecovery, let retry else { return }
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            let cleared = try await retry()
            requiresRecovery = false
            result = "History cleared. \(cleared.removedCount) older records removed; \(cleared.retainedCount) records kept. Backup and managed copies verified."
        } catch M3ApplicationHistoryFailure.scheduledBreaksPending(let cleared) {
            requiresRecovery = false
            markScheduledBreaksPending(cleared)
        } catch M3HistoryRetentionError.stalePreview {
            requiresRecovery = false
            error = "The interrupted request was stopped before any history changed. Open Clear History again to confirm a new request."
        } catch {
            self.error = "Recovery could not finish. The saved request is retained; retry after other activity finishes, or quit and reopen Gentle Loop."
        }
    }

    static func unavailableReason(for error: any Error) -> String {
        switch error {
        case M3HistoryRetentionError.ownershipUnavailable:
            "History clearing is not supported for this data folder. A verified upgrade path is needed; your data remains available and unchanged."
        case M3HistoryRetentionError.contextUnavailable:
            "A saved Workday tracking time zone is required. Finish Workday setup before clearing history."
        case M3ApplicationHistoryFailure.pending, StorageRootAdmissionError.pending:
            "A saved operation needs recovery before history can be cleared. Quit and reopen Gentle Loop to continue recovery."
        default:
            "Some saved data, managed copies or recovery information could not be verified for history clearing. Nothing was cleared."
        }
    }
}

/// The same page is used by ordinary Settings and the injected Debug example.
/// Production supplies its admitted application service or a specific reason.
struct HistorySettingsView: View {
    let model: HistorySettingsModel

    var body: some View {
        Form {
            Section("Local history") {
                if model.legacyHistoryManagement {
                    Text("Your history stays on this Mac. Your existing Keep History setting and Delete History control are available in Insights → More Actions.")
                    Text("These controls manage live activity history. Backup copies are kept. Clearing history across backups needs a verified upgrade path for this data folder.")
                        .foregroundStyle(.secondary)
                } else if model.isAvailable {
                    Text("Your history stays on this Mac. History is kept until you explicitly clear it.")
                    Text("Clear completed activity before this week. This week's records, records crossing the cutoff, open activity, plans and settings are kept.")
                    Button("Clear History…") { Task { await model.openPreview() } }
                        .disabled(model.isBusy || model.requiresRecovery || model.scheduledBreaksPending)
                        .accessibilityIdentifier("history.clear.preview")
                } else {
                    Text("Your history stays on this Mac. History is kept until you explicitly clear it.")
                    Label("Clear History is unavailable", systemImage: "lock")
                    Text(model.unavailableReason)
                        .foregroundStyle(.secondary)
                }
            }
            if model.isBusy { ProgressView("Verifying history…") }
            if let result = model.result {
                Section { Label(result, systemImage: "checkmark.circle").foregroundStyle(.green) }
                    .accessibilityIdentifier("history.clear.result")
            }
            if let error = model.error {
                Section { Text(error).foregroundStyle(.red) }
                    .accessibilityIdentifier("history.clear.error")
            }
            if model.requiresRecovery {
                Button("Retry saved clear") { Task { await model.retryRecovery() } }
                    .disabled(model.isBusy)
                    .accessibilityIdentifier("history.clear.retry")
            }
            if model.scheduledBreaksPending {
                Button("Retry clearing scheduled-breaks days") { Task { await model.retryScheduledBreaksClear() } }
                    .disabled(model.isBusy)
                    .accessibilityIdentifier("history.clear.retry-scheduled-breaks")
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: Binding(get: { model.preview != nil }, set: { if !$0 { model.cancel() } })) {
            if let preview = model.preview { confirmation(preview) }
        }
        .accessibilityIdentifier("history.settings.page")
    }

    private func confirmation(_ preview: M3HistoryClearPreview) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Clear older history?").font(.title2.bold())
            Text("\(preview.totalEligibleCount) completed activity records ending on or before:")
            Text(Self.cutoffText(preview.retention.historyClearedBefore, zone: preview.retention.sampledTimeZoneIdentifier))
                .font(.headline).textSelection(.enabled)
            Text("Tracking time zone: \(preview.context.anchorTimeZoneIdentifier)\nSaved settings revision: \(preview.context.configurationRevision)")
                .foregroundStyle(.secondary)
            if preview.retention.historyClearedBefore > preview.sampledCutoff {
                Text("An earlier clear already reached this later absolute cutoff. Changing time zones cannot bring that history back.")
            }
            Text("Keep \(preview.totalRetainedCount) records, including this week, open activity and any record crossing the cutoff. Keep plans, Workdays, settings and current reminder/protection state.")
            Text("Clear also removes eligible history from managed backups and legacy copies. Unreadable retired copies and all quarantined records are removed, including items of unknown age. This cannot be undone.")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancel() }
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("history.clear.cancel")
                Button("Clear History", role: .destructive) { Task { await model.confirm() } }
                    .accessibilityIdentifier("history.clear.confirm")
            }
            .disabled(model.isBusy)
        }
        .padding(28).frame(width: 520)
        .interactiveDismissDisabled(model.isBusy)
        .accessibilityIdentifier("history.clear.confirmation")
    }

    static func cutoffText(_ cutoff: Date, zone: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: zone)
        formatter.dateFormat = "EEEE, MMMM d, yyyy 'at' HH:mm:ss zzz"
        let absolute = ISO8601DateFormatter().string(from: cutoff)
        return "\(formatter.string(from: cutoff))\n\(zone) · \(absolute)"
    }
}
