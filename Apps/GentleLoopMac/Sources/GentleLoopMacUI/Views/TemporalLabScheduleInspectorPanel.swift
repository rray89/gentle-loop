#if DEBUG
import SwiftUI
import GentleLoopCore

/// An explicitly loaded isolated scenario, using the production page and rules.
struct TemporalLabScheduleInspectorPanel: View {
    let session: TemporalLabSession
    @State private var service: PlanCommandService?
    @State private var workdayService: FutureWorkdayService?
    @State private var error: String?

    var body: some View {
        GroupBox("Schedule Inspector · A06") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Load Schedule Inspector Sample") {
                        do {
                            try session.loadScheduleInspectorSample()
                        } catch { self.error = "Couldn’t load the isolated Schedule sample: \(error)" }
                    }
                    Text("Replaces current Lab data; saved scenarios are preserved.").font(.caption).foregroundStyle(.secondary)
                }
                Text("Wednesday 10:10 AM UTC: consecutive blocks, 3-minute and 2-minute gaps, a started block, and a previously bound future block. Friday’s Workday ends at midnight. Open a tracked future header to edit only that date; Wednesday and past dates stay fixed. Clock changes only affect this Lab.")
                    .font(.caption).foregroundStyle(.secondary)
                if let service {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        CurrentWeekScheduleView(service: service, workdayService: workdayService, timeZoneIdentifier: "GMT", now: session.scheduleInspectorNow(),
                                                readClock: { session.scheduleInspectorNow() }, onPlanChanged: { try? session.refreshStoredSnapshot() })
                    }
                    .id(session.repositoryGeneration).frame(height: 740)
                    .overlay(Rectangle().stroke(.quaternary))
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .padding(8)
        }
        .onChange(of: session.repositoryGeneration, initial: true) { _, _ in
            // A reopened Lab or a restored scenario has its own repository
            // content. Never require loading (and overwriting with) the sample.
            service = nil
            workdayService = nil
            error = nil
            guard session.snapshot.runtime?.configuration != nil else { return }
            do { service = try session.makeScheduleInspectorService(); workdayService = try session.makeFutureWorkdayService() }
            catch { self.error = "Couldn’t read the isolated Schedule: \(error)" }
        }
    }
}
#endif
