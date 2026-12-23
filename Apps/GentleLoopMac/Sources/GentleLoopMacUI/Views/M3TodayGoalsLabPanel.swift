#if DEBUG
import SwiftUI

struct M3TodayGoalsLabPanel: View {
    @State private var selected = M3TodayGoalsLabSession.Example.overGoals
    @State private var session: M3TodayGoalsLabSession?
    @State private var errorMessage: String?

    var body: some View {
        GroupBox("Today Goals & Daily Summary · A22") {
            VStack(alignment: .leading, spacing: 12) {
                Text("In scope — test these: isolated Focus goal, Rest goal, Rest Time, Away Time, numeric comparisons and recorded explanations. Human checks are deferred.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Out of scope — do not test these: production Today, T1/T2 controls, History, weekly or overall totals, plan editing, reminders, real lock/sleep, app protection and clock changes. These are detached synthetic examples; no runtime control is exposed here.")
                    .font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack { examplePicker; loadButton }
                    VStack(alignment: .leading) { examplePicker; loadButton }
                }
                if let session {
                    Text("Loaded: \(session.example.rawValue)").font(.caption.weight(.medium))
                    Text("\(session.day.dateKey) · \(session.day.timeZoneIdentifier) · fixed snapshot, no timer")
                        .font(.caption).foregroundStyle(.secondary)
                    if let projection = session.projection {
                        M3TodayGoalsView(projection: projection)
                    } else {
                        Label(session.errorMessage ?? "Goals are unavailable.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("a22.goals.unavailable")
                        Text("Missing evidence does not become zero totals. Load another example to continue.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    DisclosureGroup("Isolated snapshot evidence") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.sourceDescription)
                            Text("Source Actual records: \(session.snapshot.actualIntervals.count) · effective planned occurrences: \(session.snapshot.plannedOccurrences.count)")
                            Text("Rendering has no repository handle. Selecting an example does not load it until you press Load A22 Example. The shared Lab clock does not affect these totals.")
                        }.font(.caption)
                    }
                } else {
                    Text("Load a synthetic example. No A22 store is opened until a service example is explicitly loaded.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.red) }
            }.padding(8)
        }
        .accessibilityIdentifier("a22.goals.panel")
    }

    private var examplePicker: some View {
        Picker("Example", selection: $selected) {
            ForEach(M3TodayGoalsLabSession.Example.allCases) { Text($0.rawValue).tag($0) }
        }.frame(maxWidth: 360)
    }
    private var loadButton: some View {
        Button("Load A22 Example") {
            do {
                session = try M3TodayGoalsLabSession.openIsolated(example: selected)
                errorMessage = nil
            } catch {
                session = nil
                errorMessage = error.localizedDescription
            }
        }
        .accessibilityIdentifier("a22.goals.load")
    }
}
#endif
