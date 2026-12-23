import Foundation

public enum GentleLoopAppearance: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark

    var titleKey: String {
        "settings.appearance.\(rawValue)"
    }

    /// An explicit fixture choice, including System, owns only Debug rendering.
    public static func resolved(
        preference: GentleLoopAppearance,
        fixtureAppearance: FixtureAppearance?
    ) -> GentleLoopAppearance {
        #if DEBUG
        if let fixtureAppearance {
            switch fixtureAppearance {
            case .system: return .system
            case .light: return .light
            case .dark: return .dark
            }
        }
        #endif
        return preference
    }
}
