#if DEBUG
import SwiftUI
import GentleLoopCore

private actor HistoryRetentionLabRunner {
    private var scenario: HistoryRetentionLabScenario?
    func open() throws -> M3DataSnapshot {
        if scenario == nil { scenario = try HistoryRetentionLabScenario(managed: true) }
        return try scenario!.repository.loadSnapshot()
    }
    func preview() throws -> M3HistoryClearPreview {
        guard let scenario else { throw M3HistoryRetentionError.contextUnavailable }
        return try scenario.service.preview(at: HistoryRetentionLabScenario.now)
    }
    func commit(_ preview: M3HistoryClearPreview) throws -> M3HistoryClearResult {
        guard let scenario else { throw M3HistoryRetentionError.contextUnavailable }
        return try scenario.service.commit(preview)
    }
    func reopen() throws -> M3DataSnapshot {
        guard let scenario else { throw M3HistoryRetentionError.contextUnavailable }
        return try scenario.reopen()
    }
    func clear() throws { try scenario?.clearOwnedExample(); scenario = nil }
}

@MainActor @Observable
final class HistoryRetentionLabSession {
    private let runner = HistoryRetentionLabRunner()
    private(set) var store: GentleLoopAppStore?
    private(set) var history = HistorySettingsModel()
    private(set) var evidence = "Ready: 3 old records, 1 crossing, 1 this week and 1 open record."
    private(set) var isBusy = false
    var showsSettings = false

    func open() async {
        guard !isBusy else { return }; isBusy = true
        defer { isBusy = false }
        do {
            let snapshot = try await runner.open()
            let session = try JSONDecoder().decode(SessionSnapshot.self, from: snapshot.runtime!.session!)
            let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: snapshot.runtime!.configuration)
            store = GentleLoopAppStore(sessionState: session.state,
                timeline: try TodayTimeline(axisStart: HistoryRetentionLabScenario.cutoff,
                    axisEnd: HistoryRetentionLabScenario.now.addingTimeInterval(3_600),
                    observationBoundary: HistoryRetentionLabScenario.now, segments: []),
                timeZone: TimeZone(identifier: "America/Vancouver")!, isPreview: true,
                clock: { session.lastDurableObservation }, configuration: configuration, makeID: UUID.init)
            let runner = runner
            history = HistorySettingsModel(prepare: { try await runner.preview() },
                                           commit: { try await runner.commit($0) })
            showsSettings = true
        } catch { evidence = "Example could not be opened safely. Your real data was not used." }
    }

    func reopen() async {
        guard !isBusy else { return }; isBusy = true
        defer { isBusy = false }
        do {
            let snapshot = try await runner.reopen()
            let cleared = snapshot.retentionState != nil
            evidence = cleared
                ? "Reopened: 3 records remain — crossing, this week and open. Plans/settings and started-block locks remain. Cleared records did not return."
                : "Reopened: all 6 original records remain. No clear was confirmed."
            guard snapshot.actualIntervals.count == (cleared ? 3 : 6) else {
                evidence = "Example count could not be verified. No success is assumed."; return
            }
        } catch { evidence = "Reopen blocked: retained evidence could not be verified. No empty store or legacy rollback was used." }
    }

    func clear() async throws {
        guard !isBusy else { throw M3HistoryRetentionError.interrupted }
        isBusy = true; defer { isBusy = false }
        showsSettings = false; try await runner.clear(); store = nil
        history = HistorySettingsModel(); evidence = "History example removed. Open it to start with fresh synthetic data."
    }
}

struct HistoryRetentionLabPanel: View {
    @Bindable var session: HistoryRetentionLabSession
    var body: some View {
        GroupBox("Clear History · isolated Settings example") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Review Monday's exact cutoff, cancel or confirm, then reopen the same example. Only fresh synthetic data is used. The normal app's Clear History remains unavailable.")
                HStack {
                    Button("Open Example Settings") { Task { await session.open() } }
                        .accessibilityIdentifier("history.lab.open")
                    Button("Reopen & Verify") { Task { await session.reopen() } }
                        .disabled(session.store == nil).accessibilityIdentifier("history.lab.reopen")
                }
                .disabled(session.isBusy)
                Text(session.evidence).foregroundStyle(.secondary)
                    .accessibilityIdentifier("history.lab.evidence")
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $session.showsSettings) {
            if let store = session.store {
                VStack(spacing: 0) {
                    HStack {
                        Label("ISOLATED EXAMPLE · real Settings page", systemImage: "flask")
                        Spacer()
                        Button("Done") { session.showsSettings = false }
                    }.padding(12).background(.orange.opacity(0.12))
                    GentleLoopSettingsView(store: store, historyExample: session.history)
                }.frame(width: 900, height: 640)
            }
        }
    }
}
#endif
