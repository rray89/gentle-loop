#if DEBUG
import Foundation
import SwiftUI

struct M3B01ResolutionLabPanel: View {
    @State private var session: M3B01ResolutionLabSession?
    @State private var errorMessage: String?
    @State private var inspectorSession = ScheduleInspectorSession()
    @State private var scheduleIsExpanded = false

    var body: some View {
        GroupBox("Anchored Plan Travel · B01") {
            VStack(alignment: .leading, spacing: 12) {
                Text("In scope — test these: a saved Vancouver plan, simulated Tokyo device context, reopen, a future edit, empty-plan anchor retention and a separate Tokyo comparison.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Out of scope — do not test these: Mac time-zone changes, live/shared Lab data, historical timezone databases, legacy empty plans, rebase, mixed anchors in one store and runtime execution. This panel has its own fixed clock and private stores.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Load B01 Travel Example", action: load)
                        .disabled(session != nil)
                        .accessibilityIdentifier("b01.resolution.load")
                    if session != nil {
                        Button("Close B01 Example") { requestDeparture { try closeSession() } }
                            .accessibilityIdentifier("b01.resolution.close")
                    }
                }
                if let session { loaded(session) }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("b01.resolution.error")
                }
            }.padding(8)
        }
        .accessibilityIdentifier("b01.resolution.panel")
        .onDisappear(perform: close)
    }

    private func loaded(_ session: M3B01ResolutionLabSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Selected day: 2026-10-07 · Fixed clock: 2026-10-05 15:00:00 UTC · Fixed example")
                .font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow { Text("Plan anchor"); Text(session.plan.resolutionEvidence?.anchorTimeZoneIdentifier ?? "Unavailable") }
                GridRow { Text("Simulated device"); Text(session.deviceTimeZone.identifier) }
                GridRow { Text("Saved database"); Text(session.plan.resolutionEvidence?.timeZoneDatabaseVersion ?? "Unavailable") }
                GridRow { Text("System database"); Text(TimeZone.timeZoneDataVersion) }
                GridRow { Text("Evidence / plan revision"); Text("v\(session.plan.resolutionEvidence?.version ?? 0) / r\(session.plan.revision)") }
            }
            .font(.caption.monospaced()).textSelection(.enabled)
            .accessibilityIdentifier("b01.resolution.context")
            Text("Expected on travel and reopen: same anchor, database version, revision, block IDs and UTC. An intentional edit increments the revision; re-add creates a new ID.")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Simulate Tokyo Device") { requestDeparture { try session.simulateTokyoDevice() } }
                        .accessibilityIdentifier("b01.resolution.travel")
                    Button("Reopen & Verify") { requestDeparture { try session.reopenAndVerify() } }
                        .accessibilityIdentifier("b01.resolution.reopen")
                    Button("Edit Future Note") { requestDeparture { try session.editFutureNote() } }
                        .disabled(session.plan.blocks.count != 1)
                        .accessibilityIdentifier("b01.resolution.edit")
                }
                HStack {
                    Button("Delete Last Block") { requestDeparture { try session.deleteLastBlock() } }
                        .disabled(session.plan.blocks.count != 1)
                        .accessibilityIdentifier("b01.resolution.delete")
                    Button("Add Future Block") { requestDeparture { try session.addFutureBlock() } }
                        .disabled(!session.plan.blocks.isEmpty)
                        .accessibilityIdentifier("b01.resolution.add")
                    Button("Try Stale Workday Save") { requestDeparture { try session.tryStaleWorkdaySave() } }
                        .disabled(!session.canTryStaleWorkday)
                        .accessibilityIdentifier("b01.resolution.stale")
                }
            }.disabled(!session.isOpen)
            if let status = session.status {
                Text(status).font(.callout)
                    .accessibilityIdentifier("b01.resolution.result")
            }
            records(session)
            if let projection = session.timeline {
                DisclosureGroup("Production timeline · selected future day") {
                    M3TodayTimelineView(projection: projection, now: M3B01ResolutionLabScenario.now)
                    Text("Only the saved plan is shown. The fixed clock is before this day, so no Actual execution is expected.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if session.isOpen {
                DisclosureGroup("Production Schedule · isolated repository", isExpanded: $scheduleIsExpanded) {
                    CurrentWeekScheduleView(service: session.planService,
                        timeZoneIdentifier: session.anchorIdentifier, now: M3B01ResolutionLabScenario.now,
                        readClock: { M3B01ResolutionLabScenario.now }, reloadToken: session.generation,
                        onPlanChanged: { perform { try session.refreshAfterScheduleEdit() } },
                        inspectorSession: inspectorSession, hasNavigationOwner: false)
                        .id(session.generation)
                        .frame(minHeight: 460)
                    Text("Use October 7 for this check. Workday editing is not exposed in this embedded preview.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Load Separate Tokyo Plan") { requestDeparture { try session.loadTokyoExample() } }
                .disabled(session.tokyoExample != nil)
                .accessibilityIdentifier("b01.resolution.tokyo")
            if let tokyo = session.tokyoExample {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Separate authority: Asia/Tokyo · 2026-10-07 · 09:00–10:00")
                    Text("Tokyo UTC: \(utc(tokyo.occurrence.startsAt)) → \(utc(tokyo.occurrence.endsAt))")
                    Text("Vancouver reference UTC: \(utc(session.referenceOccurrence.startsAt)) → \(utc(session.referenceOccurrence.endsAt))")
                    Text("Same wall time; different instant. The stores are independent.")
                }.font(.caption.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("b01.resolution.tokyo-evidence")
            }
            DisclosureGroup("Private store paths") {
                Text(session.storeURL.path).textSelection(.enabled)
                if let tokyo = session.tokyoExample { Text(tokyo.storeURL.path).textSelection(.enabled) }
                Text("Closing detaches the stores and leaves their temporary files for inspection. A new load creates new authorities.")
            }.font(.caption)
        }
    }

    private func records(_ session: M3B01ResolutionLabSession) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Original: r\(session.referenceOccurrence.planRevision) · \(session.referenceOccurrence.occurrenceID.uuidString)")
            Text("Original UTC: \(utc(session.referenceOccurrence.startsAt)) → \(utc(session.referenceOccurrence.endsAt))")
            if session.occurrences.isEmpty {
                Text("Current: empty persisted plan · 0 occurrence rows · anchor retained above")
            }
            ForEach(session.occurrences, id: \.occurrenceID) { row in
                Text("Current: r\(row.planRevision) · \(row.occurrenceID.uuidString)")
                Text("Current UTC: \(utc(row.startsAt)) → \(utc(row.endsAt))")
            }
            if let note = session.plan.blocks.first?.note { Text("Note: \(note)") }
        }.font(.caption.monospaced()).textSelection(.enabled)
            .accessibilityIdentifier("b01.resolution.records")
    }

    private func utc(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
    private func perform(_ action: () throws -> Void) {
        session?.status = nil
        do { try action(); errorMessage = nil }
        catch { errorMessage = error.localizedDescription }
    }
    private func load() { perform { session = try M3B01ResolutionLabSession.openIsolated() } }
    private func requestDeparture(_ action: @escaping () throws -> Void) {
        if inspectorSession.editor?.isDirty == true { scheduleIsExpanded = true }
        inspectorSession.requestDeparture { perform(action) }
    }
    private func closeSession() throws {
        try session?.close()
        inspectorSession.finishEditing()
        session = nil
    }
    private func close() { perform { try closeSession() } }
}
#endif
