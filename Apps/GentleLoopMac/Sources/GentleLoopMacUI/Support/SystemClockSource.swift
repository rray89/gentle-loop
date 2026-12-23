import Foundation

import GentleLoopCore

public final class SystemClockSource {
    private let scopeID: UUID
    private let clock: ContinuousClock
    private let origin: ContinuousClock.Instant

    public init(scopeID: UUID = UUID()) {
        self.scopeID = scopeID
        let clock = ContinuousClock()
        self.clock = clock
        origin = clock.now
    }

    public func read() -> ClockReading {
        let elapsed = origin.duration(to: clock.now)
        let components = elapsed.components
        let elapsedSeconds = Double(components.seconds)
            + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
        return ClockReading(
            wallTime: Date(),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: elapsedSeconds
            )
        )
    }
}
