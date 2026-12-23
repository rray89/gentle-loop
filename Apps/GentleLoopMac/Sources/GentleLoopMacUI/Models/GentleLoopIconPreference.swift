import Foundation
import Observation

import GentleLoopDesign

extension GentleLoopIconStyle {
    var titleKey: String {
        switch self {
        case .rhythmRing:
            "settings.icon_style.rhythm_ring"
        case .intervals:
            "settings.icon_style.intervals"
        }
    }
}

/// The device-local app-icon shape. It is a display preference only: it is
/// never part of the configuration, schedule, history or migration data,
/// and a missing or unknown stored value reads as the brand default. A
/// committed Reset Gentle Loop removes it with the other app settings.
@MainActor
@Observable
public final class GentleLoopIconPreference {
    public static let defaultsKey = "GentleLoopIconStyle"

    public private(set) var style: GentleLoopIconStyle

    @ObservationIgnored
    private let save: (String) -> Void
    @ObservationIgnored
    private let remove: () -> Void

    public init(
        load: () -> String?,
        save: @escaping (String) -> Void,
        remove: @escaping () -> Void
    ) {
        style = GentleLoopIconStyle(storedValue: load())
        self.save = save
        self.remove = remove
    }

    /// The installed app's own defaults domain.
    public static func userDefaults(
        _ defaults: UserDefaults = .standard
    ) -> GentleLoopIconPreference {
        GentleLoopIconPreference(
            load: { defaults.string(forKey: defaultsKey) },
            save: { defaults.set($0, forKey: defaultsKey) },
            remove: { defaults.removeObject(forKey: defaultsKey) }
        )
    }

    /// Process-lifetime storage for previews, fixtures and tests, so they
    /// never read or write a person's real preference.
    public static func volatile(
        _ initial: GentleLoopIconStyle = .brandDefault
    ) -> GentleLoopIconPreference {
        GentleLoopIconPreference(
            load: { initial.rawValue },
            save: { _ in },
            remove: {}
        )
    }

    /// The preference for an ordinary live launch. A Debug acceptance launch
    /// against an isolated data root gets a volatile preference, so it can
    /// never read or change the real person's icon choice.
    public static func live(
        arguments: [String] = CommandLine.arguments,
        defaults: UserDefaults = .standard
    ) -> GentleLoopIconPreference {
        LiveDataStoreRoot.isProductionHistoryCheck(arguments: arguments)
            ? .volatile()
            : .userDefaults(defaults)
    }

    public func select(_ newStyle: GentleLoopIconStyle) {
        guard newStyle != style else {
            return
        }
        style = newStyle
        save(newStyle.rawValue)
    }

    /// Removes the stored choice and shows the brand default. Idempotent, so
    /// an interrupted reset can repeat it when its completion resumes.
    func resetToDefault() {
        remove()
        style = .brandDefault
    }
}
