import Foundation

import GentleLoopCore

public enum AppPresentationPolicy {
    public enum Window: String, Equatable, Sendable {
        case main = "today"
        case onboarding
        case settings
    }

    public enum LaunchBehavior: Equatable, Sendable {
        case presented
        case suppressed
    }

    public static let normalOnboardingAvailable = true

    public static func mainWindowLaunchBehavior(
        isOnboardingComplete: Bool,
        fixtureHost: UIFixtureHost?
    ) -> LaunchBehavior {
        if fixtureHost == .schedule {
            return .presented
        }
        guard fixtureHost == nil else {
            return .suppressed
        }
        return !normalOnboardingAvailable || isOnboardingComplete
            ? .presented
            : .suppressed
    }

    public static func mainWindowInitialDestination(
        fixtureHost: UIFixtureHost?
    ) -> MainNavigationDestination {
        fixtureHost == .schedule
            ? .schedule
            : .appLaunchDestination(isFixtureHost: fixtureHost != nil)
    }

    public static func window(for effect: PlatformEffect) -> Window? {
        switch effect {
        case .openToday:
            .main
        case .openOnboarding:
            normalOnboardingAvailable ? .onboarding : .main
        case .openSettings:
            .settings
        case .terminate:
            nil
        }
    }
}
