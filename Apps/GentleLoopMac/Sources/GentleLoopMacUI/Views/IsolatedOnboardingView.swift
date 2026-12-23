#if DEBUG
import SwiftUI

extension EnvironmentValues {
    @Entry var isolatedOnboardingMonitor: @MainActor @Sendable (GentleLoopAppStore) -> SystemBreakPresentationMonitor = {
        SystemBreakPresentationMonitor(store: $0)
    }
}

/// The planning host has no production runtime wake or app-level break monitor.
/// Own the production presentation windows and just the preview deadline while setup is open.
@MainActor
struct IsolatedOnboardingView: View {
    let store: GentleLoopAppStore
    @Environment(\.isolatedOnboardingMonitor) private var makeMonitor
    @State private var monitor: SystemBreakPresentationMonitor?

    var body: some View {
        OnboardingView(store: store, dismissOnCompletion: false)
            .onAppear {
                guard monitor == nil else { return }
                if store.breakPreviewDeadline != nil { store.dismissBreakPresentation() }
                monitor = makeMonitor(store)
            }
            .task(id: store.breakPresentationIntentID) { [phaseID = store.breakPresentationIntentID] in
                await Self.waitForPreviewDeadline(phaseID, in: store)
            }
            .onDisappear {
                monitor?.stop()
                monitor = nil
                if store.breakPreviewDeadline != nil { store.dismissBreakPresentation() }
            }
    }

    static func waitForPreviewDeadline(
        _ phaseID: UUID?, in store: GentleLoopAppStore,
        sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        guard let phaseID, phaseID == store.breakPresentationIntentID,
              let deadline = store.breakPreviewDeadline else { return }
        let delay = max(0, deadline.timeIntervalSince(store.currentDate()))
        do { try await sleep(.seconds(delay)) } catch { return }
        guard !Task.isCancelled, phaseID == store.breakPresentationIntentID else { return }
        store.dismissBreakPresentation()
    }
}
#endif
