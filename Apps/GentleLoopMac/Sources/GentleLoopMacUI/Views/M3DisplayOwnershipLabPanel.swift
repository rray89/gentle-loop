#if DEBUG
import SwiftUI

@MainActor
struct M3DisplayOwnershipLabPanel: View {
    @State private var session: M3DisplayOwnershipLabSession

    init(session: M3DisplayOwnershipLabSession = M3DisplayOwnershipLabSession()) {
        _session = State(initialValue: session)
    }

    var body: some View {
        GroupBox("A13 · Display Ownership") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Injected displays and window hosts drive the production coordinator. No physical overlay or live Rest runs here. The 2:59 countdown is a fixed sample.")
                    .font(.callout).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack { exampleButtons }
                    VStack(alignment: .leading) { exampleButtons }
                }
                if let state = session.viewState() {
                    Text("Control display: \(session.controlWindow?.displayID.description ?? "None") · evidence samples: \(session.evidenceSampleCount)")
                        .font(.headline)
                        .accessibilityIdentifier("temporal-lab.a13-owner")
                    Text("Pointer evidence: \(session.pointerSummary) · Rest identity …\(state.phaseID.uuidString.suffix(6)) · removed-window cards: \(session.closedCardCount)")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Display-only preview: production Rest actions below are unavailable. Use the injected event buttons to inspect ownership and Esc confirmation.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(session.openWindows) { window in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Display \(window.displayID) · \(window.isControlDisplay ? "Full controls" : "Quiet secondary")")
                                .font(.subheadline.weight(.medium))
                            BreakPresentationView(
                                state: state, showsPrimaryControls: window.isControlDisplay,
                                send: { _ in }, dismissPresentation: {}, escapeSession: window.escapeSession,
                                usesConfirmationCancelShortcut: false
                            )
                            .disabled(true)
                            .frame(height: 330)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .accessibilityIdentifier("temporal-lab.a13-display-\(window.displayID)")
                        }
                    }
                    eventButtons
                } else {
                    Text("No A13 example is open.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .accessibilityIdentifier("temporal-lab.a13-panel")
    }

    @ViewBuilder private var exampleButtons: some View {
        Button("Load pointer-secondary example") { session.load(.pointerSecondary) }
        Button("Load frontmost fallback example") { session.load(.frontmostFallback) }
        Button("Load primary fallback example") { session.load(.primaryFallback) }
    }

    private var eventButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Send Esc to control display") {
                    if let id = session.controlWindow?.displayID { session.sendEscape(toDisplayID: id) }
                }.disabled(session.controlWindow == nil)
                Button("Send Esc to secondary display") {
                    if let id = session.secondaryWindow?.displayID { session.sendEscape(toDisplayID: id) }
                }.disabled(session.secondaryWindow == nil)
            }
            ViewThatFits(in: .horizontal) {
                HStack { displayEvents }
                VStack(alignment: .leading) { displayEvents }
            }
            HStack {
                Button("Start next Rest identity") { session.startNextRest() }
                Button("Close A13 run") { session.close() }
            }
        }
    }

    @ViewBuilder private var displayEvents: some View {
        Button("Move pointer to primary") { session.movePointerToPrimary() }
        Button("Add display 3") { session.addDisplay() }
            .disabled(session.openWindows.contains { $0.displayID == 3 })
        Button("Remove control display") { session.removeControlDisplay() }
    }
}
#endif
