#if DEBUG
import Foundation
import Observation

import GentleLoopCore

/// Only the Lab owns this clock. Rendering samples it; no timer writes data.
@MainActor @Observable
public final class TemporalLabClock {
    public enum Speed: Int, Codable, CaseIterable, Sendable {
        case normal = 1, fast = 10, fastest = 60
    }

    public struct State: Codable, Equatable, Sendable {
        public let date: Date
        public let elapsed: TimeInterval
        public let speed: Speed
        public let isPaused: Bool
    }

    public private(set) var speed: Speed = .normal
    public private(set) var isPaused = false
    private var anchor: ClockReading
    private var sourceAnchor: ClockReading
    private var followsRealTime = true
    private let source: () -> ClockReading

    public init(source: @escaping () -> ClockReading) {
        self.source = source
        let now = source()
        sourceAnchor = now
        anchor = ClockReading(
            wallTime: now.wallTime,
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        )
    }

    public func read() -> ClockReading {
        let now = source()
        let seconds = isPaused ? 0 : max(
            0, now.continuousTime.seconds - sourceAnchor.continuousTime.seconds
        ) * Double(speed.rawValue)
        return ClockReading(
            wallTime: followsRealTime ? now.wallTime : anchor.wallTime.addingTimeInterval(seconds),
            continuousTime: .init(
                scopeID: anchor.continuousTime.scopeID,
                seconds: anchor.continuousTime.seconds + seconds
            )
        )
    }

    public func setPaused(_ paused: Bool) {
        reanchor(read())
        followsRealTime = false
        isPaused = paused
    }

    public func setSpeed(_ speed: Speed) {
        reanchor(read())
        followsRealTime = false
        self.speed = speed
    }

    /// Single stepping pauses so the resulting instant can be inspected.
    public func step(seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        let now = read()
        reanchor(ClockReading(
            wallTime: now.wallTime.addingTimeInterval(seconds),
            continuousTime: .init(
                scopeID: now.continuousTime.scopeID,
                seconds: now.continuousTime.seconds + seconds
            )
        ))
        isPaused = true
        followsRealTime = false
    }

    /// A date jump changes wall time, never rewinds elapsed time.
    public func jump(to date: Date) {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return }
        let now = read()
        reanchor(ClockReading(wallTime: date, continuousTime: now.continuousTime))
        isPaused = true
        followsRealTime = false
    }

    /// Applies a date selected with minute-only controls. DatePicker can retain
    /// seconds that it does not display, so the Lab's explicit UTC minute input
    /// must discard them before jumping. Other clock jumps keep full precision.
    public func jump(toMinutePrecision date: Date) {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return }
        var calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        calendar.timeZone = utc
        var components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: date
        )
        components.second = 0
        components.nanosecond = 0
        guard let minute = calendar.date(from: components) else { return }
        jump(to: minute)
    }

    public func returnToRealTime() {
        let now = source()
        reanchor(ClockReading(
            wallTime: now.wallTime,
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        ))
        speed = .normal
        isPaused = false
        followsRealTime = true
    }

    public func capture() -> State {
        let now = read()
        return State(date: now.wallTime, elapsed: now.continuousTime.seconds,
                     speed: speed, isPaused: isPaused)
    }

    public func restore(_ state: State) {
        reanchor(ClockReading(
            wallTime: state.date,
            continuousTime: .init(scopeID: UUID(), seconds: state.elapsed)
        ))
        speed = state.speed
        isPaused = state.isPaused
        followsRealTime = false
    }

    private func reanchor(_ reading: ClockReading) {
        anchor = reading
        sourceAnchor = source()
    }
}
#endif
