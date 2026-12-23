import SwiftUI

private struct ReduceMotionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct ReduceTransparencyOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct IncreaseContrastOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

public extension EnvironmentValues {
    var gentleLoopReduceMotionOverride: Bool? {
        get { self[ReduceMotionOverrideKey.self] }
        set { self[ReduceMotionOverrideKey.self] = newValue }
    }

    var gentleLoopReduceTransparencyOverride: Bool? {
        get { self[ReduceTransparencyOverrideKey.self] }
        set { self[ReduceTransparencyOverrideKey.self] = newValue }
    }

    var gentleLoopIncreaseContrastOverride: Bool? {
        get { self[IncreaseContrastOverrideKey.self] }
        set { self[IncreaseContrastOverrideKey.self] = newValue }
    }
}

#if DEBUG
private struct FounderEditionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    /// Debug/test-only: renders a view as the Founder (true) or standard
    /// (false) edition. Release always reads the bundle's edition.
    var gentleLoopFounderEditionOverride: Bool? {
        get { self[FounderEditionOverrideKey.self] }
        set { self[FounderEditionOverrideKey.self] = newValue }
    }
}
#endif

extension GentleLoopDataEdition {
    /// Whether a view shows the Founder edition: the bundle's edition, or in
    /// Debug builds a test's override.
    static func showsFounder(override: Bool?) -> Bool {
        #if DEBUG
        if let override { return override }
        #endif
        return current == .founder
    }
}
