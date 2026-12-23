import Foundation
import GentleLoopCore

/// A saved global preference. This value cannot issue execution or consent authority.
public struct GentleLoopExecutionPolicy: Codable, Equatable, Sendable {
    public let version: Int
    public let mode: SelectedDayPlanStartPolicy
    public init(mode: SelectedDayPlanStartPolicy) { version = 1; self.mode = mode }
    private enum CodingKeys: String, CodingKey { case version, mode }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        mode = try values.decode(SelectedDayPlanStartPolicy.self, forKey: .mode)
        guard version == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unsupported execution policy")
        }
    }
}

extension GentleLoopConfiguration {
    /// The start policy a block uses when it has no per-block override.
    /// A configuration that never saved a global choice reads as Ask First.
    public static let fallbackStartPolicy: SelectedDayPlanStartPolicy = .askFirst

    /// The saved Settings default (Ask First / Auto Start). This is the single
    /// value the executor reads; it never issues execution authority itself.
    public var defaultStartPolicy: SelectedDayPlanStartPolicy {
        executionPolicy?.mode ?? Self.fallbackStartPolicy
    }

    /// A block's own start policy wins; otherwise the Settings default.
    public func startPolicy(for block: SelectedDayPlanBlock) -> SelectedDayPlanStartPolicy {
        block.startPolicyOverride ?? defaultStartPolicy
    }
}
