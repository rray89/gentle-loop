import AppKit
import Observation

/// Applies the committed preference to this process. Native windows, SwiftUI
/// hosts, panels and popovers inherit it; nil restores macOS appearance tracking.
@MainActor
public final class SystemAppearanceMonitor {
    private let readPreference: () -> GentleLoopAppearance
    private let fixtureAppearance: FixtureAppearance?
    private let apply: (NSAppearance?) -> Void

    public convenience init(
        store: GentleLoopAppStore,
        fixtureAppearance: FixtureAppearance? = nil
    ) {
        self.init(
            readPreference: { store.configuration.appearance },
            fixtureAppearance: fixtureAppearance,
            apply: { NSApplication.shared.appearance = $0 }
        )
    }

    init(
        readPreference: @escaping () -> GentleLoopAppearance,
        fixtureAppearance: FixtureAppearance? = nil,
        apply: @escaping (NSAppearance?) -> Void
    ) {
        self.readPreference = readPreference
        self.fixtureAppearance = fixtureAppearance
        self.apply = apply
        observePreference()
    }

    private func observePreference() {
        let preference = withObservationTracking {
            readPreference()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observePreference()
            }
        }
        let resolved = GentleLoopAppearance.resolved(
            preference: preference,
            fixtureAppearance: fixtureAppearance
        )
        switch resolved {
        case .system:
            apply(nil)
        case .light:
            apply(NSAppearance(named: .aqua))
        case .dark:
            apply(NSAppearance(named: .darkAqua))
        }
    }
}
