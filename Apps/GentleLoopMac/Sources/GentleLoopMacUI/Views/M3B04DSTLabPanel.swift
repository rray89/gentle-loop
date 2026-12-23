#if DEBUG
import Foundation
import SwiftUI

struct M3B04DSTLabPanel: View {
    @State private var scenario = M3B04DSTLabSample.Scenario.gapStart
    @State private var session: M3B04DSTLabSession?
    @State private var errorMessage: String?

    var body: some View {
        GroupBox("Selected-day DST · B04") {
            VStack(alignment: .leading, spacing: 12) {
                Text("In scope — test these: one-time gap rejection, first-only fold authoring, stable reopen and real elapsed duration in the production Inspector and Today readers.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Out of scope — do not test these: recurring skips, live execution or second-hour replay, Rebase, historical database adoption, an occurrence chooser, short-civil proposal/File support, current-week tiny-grid interaction and Mac clock/zone changes. Each example owns a new private store and fixed clock.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Picker("Example", selection: $scenario) {
                        ForEach(M3B04DSTLabSample.Scenario.allCases) { Text($0.rawValue).tag($0) }
                    }.frame(maxWidth: 220).disabled(session != nil)
                    Button("Load B04 DST Example") { perform { session = try M3B04DSTLabSession(scenario: scenario) } }
                        .disabled(session != nil).accessibilityIdentifier("b04.dst.load")
                    if session != nil {
                        Button("Close B04 Example") { perform { try session?.close(); session = nil } }
                            .disabled(session?.editor?.isDirty == true)
                    }
                }
                if let session { loaded(session) }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).textSelection(.enabled) }
            }.padding(8)
        }
        .accessibilityIdentifier("b04.dst.panel")
        .onDisappear { perform { try session?.close(); session = nil } }
    }

    private func loaded(_ session: M3B04DSTLabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(session.sample.date.storageKey) · \(session.sample.zone.identifier) · System tzdb \(session.sample.databaseVersion)")
            Text("Fixed clock: \(session.sample.now.ISO8601Format()) · Transition: \(session.sample.transition.ISO8601Format())")
            Text("Private store: \(session.storeURL.path)").textSelection(.enabled)
            Text(session.status).accessibilityIdentifier("b04.dst.result")
            if let editor = session.editor {
                HStack(alignment: .top) {
                    ZStack {
                        ScheduleBlockInspectorView(editor: editor, close: {
                            if editor.requestClose() { session.cancelDraft() }
                        }, saved: { perform { try session.save() } })
                        if editor.confirmation != nil {
                            ScheduleInspectorConfirmation(editor: editor,
                                keepEditing: { editor.confirmation = nil },
                                discard: { session.cancelDraft() },
                                delete: { perform { try session.deleteSavedBlock() } })
                        }
                    }
                    .frame(width: 320, height: 800)
                    .background(Color(nsColor: .windowBackgroundColor))
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Gap drafts stay visible. Save is disabled until both endpoints exist. Repeated endpoints always select the first occurrence shown with its UTC offset.")
                        Button("Verify Rejected Draft") { perform { try session.verifyRejectedDraft() } }
                            .disabled(editor.canSave)
                            .accessibilityIdentifier("b04.dst.verify-gap")
                    }.frame(maxWidth: 280)
                }
            } else {
                HStack {
                    Button("Edit Saved Block") { perform { try session.editSavedBlock() } }.disabled(session.plan.blocks.isEmpty)
                    Button("Reopen & Verify") { perform { try session.reopenAndVerify() } }.disabled(session.plan.blocks.count != 1)
                }
            }
            ForEach(session.snapshot.plannedOccurrences, id: \.occurrenceID) { row in
                Text("Occurrence \(row.occurrenceID) · r\(row.planRevision) · \(row.startsAt.ISO8601Format()) → \(row.endsAt.ISO8601Format()) · elapsed \(Int(row.endsAt.timeIntervalSince(row.startsAt) / 60)) min")
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            if let timeline = session.timeline, let goals = session.goals {
                DisclosureGroup("Production Today · saved plan") {
                    M3TodayTimelineView(projection: timeline, now: session.sample.now)
                    M3TodayGoalsView(projection: goals)
                    Text("The fixed clock precedes this date. Planned elapsed duration is visible; no Actual is generated.")
                }
            }
        }.font(.callout).disabled(!session.isOpen)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); errorMessage = nil }
        catch { errorMessage = error.localizedDescription }
    }
}
#endif
