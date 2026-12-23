import Foundation

public enum SessionProcessLifecycle: String, Codable, Equatable, Sendable {
    case running
    case orderlyShutdown
}

public struct SessionSnapshot: Codable, Equatable, Sendable {
    /// Older builds intentionally reject newer snapshot schemas before
    /// decoding state values they cannot understand. Downgrade compatibility
    /// is not promised; upgrades migrate older schemas forward.
    public static let currentSchemaVersion = 6

    public let schemaVersion: Int
    public let state: SessionState
    public let lastDurableObservation: ClockReading
    public let greatestTrustedWallTime: Date
    public let processLifecycle: SessionProcessLifecycle
    public let timeZoneIdentifier: String

    public init(
        state: SessionState,
        lastDurableObservation: ClockReading,
        greatestTrustedWallTime: Date,
        processLifecycle: SessionProcessLifecycle,
        timeZoneIdentifier: String
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.state = state
        self.lastDurableObservation = lastDurableObservation
        self.greatestTrustedWallTime = greatestTrustedWallTime
        self.processLifecycle = processLifecycle
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    public func migratedToCurrentSchema() -> SessionSnapshot {
        guard schemaVersion != Self.currentSchemaVersion else {
            return self
        }
        return SessionSnapshot(
            state: state,
            lastDurableObservation: lastDurableObservation,
            greatestTrustedWallTime: greatestTrustedWallTime,
            processLifecycle: processLifecycle,
            timeZoneIdentifier: timeZoneIdentifier
        )
    }
}
