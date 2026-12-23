#if DEBUG
import AppKit
import SwiftUI

struct M3TodayTimelineLabPanel: View {
    @State private var selected = M3TodayTimelineLabSession.Example.sixStates
    @State private var session: M3TodayTimelineLabSession?
    @State private var clock: M3TodayTimelineLabClock?
    @State private var now = Date.distantPast
    @State private var errorMessage: String?
    @State private var playing = false
    @State private var windowVisible = false
    @State private var panelVisible = true
    private var shouldTick: Bool { playing && windowVisible && panelVisible && session?.projection != nil }

    var body: some View {
        GroupBox("Planned & Actual Timeline · A21") {
            VStack(alignment: .leading, spacing: 12) {
                Text("In scope — test these: two aligned read-only lanes, six recorded states, record details, short executions and the visible open endpoint.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Out of scope — do not test these: production Today, goals, summaries or runtime controls. These use synthetic snapshots in a dedicated temporary store; the shared Lab clock does not control this panel.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Picker("Example", selection: $selected) {
                        ForEach(M3TodayTimelineLabSession.Example.allCases) { Text($0.rawValue).tag($0) }
                    }.frame(maxWidth: 320)
                    Button("Load A21 Example", action: load)
                        .accessibilityIdentifier("a21.timeline.load")
                }
                if let session {
                    Text("Loaded: \(session.example.rawValue) · synthetic date · database detached")
                        .font(.caption).foregroundStyle(.secondary)
                    if let projection = session.projection {
                        M3TodayTimelineView(projection: projection, now: now)
                        if projection.openActual != nil {
                            Toggle("Run presentation clock · 1×", isOn: $playing)
                                .toggleStyle(.switch)
                                .accessibilityIdentifier("a21.timeline.clock")
                            Text("Presentation time: \(now.formatted(Date.FormatStyle(date: .omitted, time: .standard, timeZone: TimeZone(identifier: projection.day.timeZoneIdentifier) ?? .gmt)))")
                                .font(.caption.monospacedDigit())
                                .accessibilityIdentifier("a21.timeline.presentation-time")
                            Text("Only the open endpoint and now marker advance. Hidden views stop sampling and catch up when shown. Turn off playback to pause. Boundary transitions require another recorded snapshot.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Label(session.errorMessage ?? "The timeline is unavailable.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("a21.timeline.unavailable")
                        Text("No execution is inferred for missing evidence. Load another example to continue.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    DisclosureGroup("Isolated snapshot evidence") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.storePath).textSelection(.enabled)
                            Text("Snapshot reads for rendering: \(session.snapshotReadCount) · projections: \(session.projectionCount) · source Actual records: \(session.snapshot.actualIntervals.count)")
                            Text("Fixture creation may call existing services before the final read. No database handle remains in this session.")
                        }.font(.caption.monospaced())
                    }
                } else {
                    Text("Load an example to create its own temporary store. No A21 store is opened until then.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).font(.caption) }
            }.padding(8)
        }
        .accessibilityIdentifier("a21.timeline.panel")
        .background(M3TodayTimelineLabWindowVisibility { windowVisible = $0 }.frame(width: 0, height: 0))
        .onScrollVisibilityChange(threshold: 0.01) { panelVisible = $0 }
        .onDisappear { panelVisible = false }
        .onAppear { panelVisible = true }
        .onChange(of: playing) { _, value in setPlayback(value) }
        .task(id: shouldTick) {
            guard shouldTick else { return }
            // Restore directly from the retained timestamp before the first
            // one-second wait. Visibility never changes playback state.
            sampleClock()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard shouldTick else { return }
                sampleClock()
            }
        }
    }

    private func load() {
        playing = false
        do {
            let newSession = try M3TodayTimelineLabSession.openIsolated(example: selected)
            session = newSession
            clock = .init(origin: newSession.observedAt)
            now = newSession.observedAt
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }
    private func setPlayback(_ playing: Bool) {
        let uptime = ProcessInfo.processInfo.systemUptime
        clock?.setPlaying(playing, uptime: uptime)
        now = clock?.now(uptime: uptime) ?? now
    }

    private func sampleClock() {
        now = clock?.now(uptime: ProcessInfo.processInfo.systemUptime) ?? now
    }
}

/// The sole AppKit boundary reports the owning window's occlusion lifecycle;
/// it never activates, orders or retains another app/window.
private struct M3TodayTimelineLabWindowVisibility: NSViewRepresentable {
    var changed: (Bool) -> Void
    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.changed = changed }
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.detach() }

    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var lastValue: Bool?
        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(report),
                    name: NSWindow.didChangeOcclusionStateNotification, object: window)
                NotificationCenter.default.addObserver(self, selector: #selector(report),
                    name: NSWindow.willCloseNotification, object: window)
            }
            report()
        }
        @objc private func report() {
            let visible = window?.occlusionState.contains(.visible) == true && window?.isMiniaturized == false
            guard visible != lastValue else { return }
            lastValue = visible
            // Avoid mutating SwiftUI state during its representable update.
            let callback = changed
            Task { @MainActor in callback(visible) }
        }
        func detach() { NotificationCenter.default.removeObserver(self) }
    }
}
#endif
