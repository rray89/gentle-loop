import Foundation

public enum BreakEnforcementStyle:
    String,
    CaseIterable,
    Codable,
    Equatable,
    Sendable
{
    case gentle
    case immersive
}

public enum BreakDisplaySelection:
    String,
    CaseIterable,
    Codable,
    Equatable,
    Sendable
{
    case allDisplays
    case mainDisplay
}

public struct BreakExperienceConfiguration:
    Codable,
    Equatable,
    Sendable
{
    public static let recommended = BreakExperienceConfiguration(
        enforcementStyle: .gentle,
        soundEnabled: false,
        displaySelection: .allDisplays
    )

    public var enforcementStyle: BreakEnforcementStyle
    public var soundEnabled: Bool
    public var displaySelection: BreakDisplaySelection

    public init(
        enforcementStyle: BreakEnforcementStyle,
        soundEnabled: Bool,
        displaySelection: BreakDisplaySelection
    ) {
        self.enforcementStyle = enforcementStyle
        self.soundEnabled = soundEnabled
        self.displaySelection = displaySelection
    }
}
