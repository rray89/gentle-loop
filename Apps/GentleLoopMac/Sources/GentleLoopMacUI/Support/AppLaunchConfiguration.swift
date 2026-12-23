import Foundation
import GentleLoopCore

public enum AppBuildCapabilities {
    #if DEBUG
    public static let allowsFixtures = true
    public static let allowsTemporalLab = true
    #else
    public static let allowsFixtures = false
    public static let allowsTemporalLab = false
    #endif
}

public enum UIFixtureHost: String, Equatable, Sendable {
    case onboarding
    case popover
    case today
    case schedule
    case insights
    case breakPresentation = "break"
}

public enum UIFixtureName: String, Equatable, Sendable {
    case focusAfternoon = "focus-afternoon"
    case restAfternoon = "rest-afternoon"
    case reminderTransition = "reminder-transition"
}

public enum FixtureAppearance: String, Equatable, Sendable {
    case light
    case dark
    case system
}

public enum FixtureLifecycleState: String, Equatable, Sendable {
    case active
    case away
    case locked
    case sleeping
    case sessionInactive = "session-inactive"

    var deadlinePresence: IntentDeadlinePresence {
        self == .active ? .active : .away
    }

    var observationPresence: ObservationPresence {
        switch self {
        case .active:
            .active
        case .sessionInactive:
            .unknown
        case .away, .locked, .sleeping:
            .away
        }
    }
}

public struct FixtureAccessibilityOptions: Equatable, Sendable {
    public static let standard = FixtureAccessibilityOptions(
        reduceMotion: false,
        reduceTransparency: false,
        increaseContrast: false
    )

    public let reduceMotion: Bool
    public let reduceTransparency: Bool
    public let increaseContrast: Bool

    public init(
        reduceMotion: Bool,
        reduceTransparency: Bool,
        increaseContrast: Bool
    ) {
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
    }
}

public struct UIFixtureConfiguration: Equatable, Sendable {
    public let host: UIFixtureHost
    public let fixture: UIFixtureName
    public let wallTime: Date
    public let timeZoneIdentifier: String
    public let appearance: FixtureAppearance
    public let lifecycle: FixtureLifecycleState
    public let accessibility: FixtureAccessibilityOptions
    public let continuousTime: ContinuousClockReading
    public let temporaryStoreURL: URL

    public init(
        host: UIFixtureHost,
        fixture: UIFixtureName,
        wallTime: Date,
        timeZoneIdentifier: String,
        appearance: FixtureAppearance,
        lifecycle: FixtureLifecycleState = .active,
        accessibility: FixtureAccessibilityOptions = .standard,
        continuousTime: ContinuousClockReading = ContinuousClockReading(
            scopeID: UUID(
                uuidString: "00000000-0000-0000-0000-0000000000f0"
            )!,
            seconds: 100_000
        ),
        temporaryStoreURL: URL
    ) {
        self.host = host
        self.fixture = fixture
        self.wallTime = wallTime
        self.timeZoneIdentifier = timeZoneIdentifier
        self.appearance = appearance
        self.lifecycle = lifecycle
        self.accessibility = accessibility
        self.continuousTime = continuousTime
        self.temporaryStoreURL = temporaryStoreURL
    }

    public var clockReading: ClockReading {
        ClockReading(
            wallTime: wallTime,
            continuousTime: continuousTime
        )
    }
}

public enum AppLaunchConfiguration: Equatable, Sendable {
    case live
    case uiTest(UIFixtureConfiguration)

    public static func resolve(
        arguments: [String],
        allowsFixtures: Bool
    ) throws -> AppLaunchConfiguration {
        guard
            allowsFixtures,
            arguments.contains("--gl-ui-testing")
        else {
            return .live
        }

        let valuedArguments: Set<String> = [
            "--gl-host",
            "--gl-fixture",
            "--gl-time",
            "--gl-time-zone",
            "--gl-appearance",
            "--gl-lifecycle",
            "--gl-reduce-motion",
            "--gl-reduce-transparency",
            "--gl-increase-contrast",
            "--gl-continuous-scope",
            "--gl-continuous-time",
            "--gl-temporary-store",
        ]
        var parsed: [String: String] = [:]
        var index = 0

        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--gl-ui-testing" {
                index += 1
                continue
            }
            guard argument.hasPrefix("--") else {
                index += 1
                continue
            }
            guard valuedArguments.contains(argument) else {
                throw UITestConfigurationError.invalidValue(argument)
            }
            guard parsed[argument] == nil else {
                throw UITestConfigurationError.duplicateKey(argument)
            }
            let valueIndex = index + 1
            guard
                valueIndex < arguments.count,
                !arguments[valueIndex].hasPrefix("--")
            else {
                throw UITestConfigurationError.missingValue(argument)
            }
            parsed[argument] = arguments[valueIndex]
            index += 2
        }

        func required(_ key: String) throws -> String {
            guard let value = parsed[key] else {
                throw UITestConfigurationError.missingValue(key)
            }
            return value
        }

        let hostValue = try required("--gl-host")
        let fixtureValue = try required("--gl-fixture")
        let timeValue = try required("--gl-time")
        let timeZoneIdentifier = try required("--gl-time-zone")
        let appearanceValue = try required("--gl-appearance")
        let storePath = try required("--gl-temporary-store")

        guard let host = UIFixtureHost(rawValue: hostValue) else {
            throw UITestConfigurationError.invalidValue(hostValue)
        }
        guard let fixture = UIFixtureName(rawValue: fixtureValue) else {
            throw UITestConfigurationError.invalidValue(fixtureValue)
        }
        guard let appearance = FixtureAppearance(rawValue: appearanceValue) else {
            throw UITestConfigurationError.invalidValue(appearanceValue)
        }
        let lifecycle: FixtureLifecycleState
        if let rawLifecycle = parsed["--gl-lifecycle"] {
            guard let parsedLifecycle = FixtureLifecycleState(
                rawValue: rawLifecycle
            ) else {
                throw UITestConfigurationError.invalidValue(rawLifecycle)
            }
            lifecycle = parsedLifecycle
        } else {
            lifecycle = .active
        }
        func fixtureBoolean(_ key: String) throws -> Bool {
            guard let rawValue = parsed[key] else {
                return false
            }
            switch rawValue {
            case "true":
                return true
            case "false":
                return false
            default:
                throw UITestConfigurationError.invalidValue(rawValue)
            }
        }
        let accessibility = try FixtureAccessibilityOptions(
            reduceMotion: fixtureBoolean("--gl-reduce-motion"),
            reduceTransparency: fixtureBoolean(
                "--gl-reduce-transparency"
            ),
            increaseContrast: fixtureBoolean("--gl-increase-contrast")
        )
        let continuousScopeID: UUID
        if let rawScopeID = parsed["--gl-continuous-scope"] {
            guard let scopeID = UUID(uuidString: rawScopeID) else {
                throw UITestConfigurationError.invalidValue(rawScopeID)
            }
            continuousScopeID = scopeID
        } else {
            continuousScopeID = UUID(
                uuidString: "00000000-0000-0000-0000-0000000000f0"
            )!
        }
        let continuousSeconds: TimeInterval
        if let rawSeconds = parsed["--gl-continuous-time"] {
            guard
                let seconds = TimeInterval(rawSeconds),
                seconds.isFinite,
                seconds >= 0
            else {
                throw UITestConfigurationError.invalidValue(rawSeconds)
            }
            continuousSeconds = seconds
        } else {
            continuousSeconds = 100_000
        }
        guard TimeZone(identifier: timeZoneIdentifier) != nil else {
            throw UITestConfigurationError.invalidValue(timeZoneIdentifier)
        }
        let formatter = ISO8601DateFormatter()
        guard let wallTime = formatter.date(from: timeValue) else {
            throw UITestConfigurationError.invalidValue(timeValue)
        }
        guard storePath.hasPrefix("/") else {
            throw UITestConfigurationError.missingTemporaryStore
        }
        let temporaryStoreURL = URL(
            fileURLWithPath: storePath
        ).standardizedFileURL
        guard FixtureStoreRoot.isSafe(temporaryStoreURL) else {
            throw UITestConfigurationError.unsafeTemporaryStore
        }

        return .uiTest(UIFixtureConfiguration(
            host: host,
            fixture: fixture,
            wallTime: wallTime,
            timeZoneIdentifier: timeZoneIdentifier,
            appearance: appearance,
            lifecycle: lifecycle,
            accessibility: accessibility,
            continuousTime: ContinuousClockReading(
                scopeID: continuousScopeID,
                seconds: continuousSeconds
            ),
            temporaryStoreURL: temporaryStoreURL
        ))
    }

}

public enum UITestConfigurationError: Error, Equatable {
    case missingValue(String)
    case invalidValue(String)
    case duplicateKey(String)
    case missingTemporaryStore
    case unsafeTemporaryStore
    case fixturesUnavailable
}
