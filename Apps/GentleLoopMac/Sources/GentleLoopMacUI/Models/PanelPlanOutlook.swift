import Foundation

import GentleLoopCore

/// What the menu-bar panel shows of the saved plan: where the clock is in
/// today's plan, the blocks still to come, and tomorrow's first block once
/// today's plan is over. It reads the plan only; what is actually running
/// comes from `StatusPopoverViewState`.
public struct PanelPlanOutlook: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case focus
        case rest
    }

    public struct Segment: Equatable, Sendable {
        public let kind: Kind
        public let startsAt: Date
        public let endsAt: Date

        public init(kind: Kind, startsAt: Date, endsAt: Date) {
            self.kind = kind
            self.startsAt = startsAt
            self.endsAt = endsAt
        }
    }

    public enum Moment: Equatable, Sendable {
        /// The clock is inside this planned block.
        case inBlock(Segment)
        /// Between blocks, or before the first one; the next starts then.
        case free(until: Date)
        /// Every block of today has ended.
        case dayDone(lastEndedAt: Date)
        /// Today has no planned blocks.
        case noPlan
    }

    /// The instant this projection describes.
    public let now: Date
    public let moment: Moment
    /// Today's blocks that start after now, in order.
    public let upcoming: [Segment]
    /// Tomorrow's first block, only once today's plan is done.
    public let tomorrowFirst: Segment?

    /// Blocks the panel lists, at most `limit`. The planned block in
    /// progress is listed only when the panel's current card does not
    /// already show it (a manual timer, or a different kind running on
    /// while that block's Ask waits).
    public func listedSegments(
        currentCardShows kind: Kind?,
        limit: Int = 2
    ) -> [Segment] {
        var segments = upcoming
        if case let .inBlock(block) = moment, block.kind != kind {
            segments.insert(block, at: 0)
        }
        return Array(segments.prefix(limit))
    }

    public init(
        now: Date,
        moment: Moment,
        upcoming: [Segment],
        tomorrowFirst: Segment? = nil
    ) {
        self.now = now
        self.moment = moment
        self.upcoming = upcoming
        self.tomorrowFirst = tomorrowFirst
    }

    /// Projects saved plans onto `now`. Block minutes are local times of
    /// the plan's own date in `timeZone`, placed as the executor places them.
    public static func make(
        today: SelectedDayPlan,
        tomorrow: SelectedDayPlan?,
        now: Date,
        timeZone: TimeZone
    ) -> PanelPlanOutlook {
        let blocks = segments(of: today, timeZone: timeZone)
        guard !blocks.isEmpty else {
            return .init(now: now, moment: .noPlan, upcoming: [])
        }
        let upcoming = blocks.filter { $0.startsAt > now }
        if let current = blocks.first(where: {
            $0.startsAt <= now && now < $0.endsAt
        }) {
            return .init(now: now, moment: .inBlock(current), upcoming: upcoming)
        }
        if let next = upcoming.first {
            return .init(now: now, moment: .free(until: next.startsAt), upcoming: upcoming)
        }
        let lastEnd = blocks.map(\.endsAt).max() ?? now
        return .init(
            now: now,
            moment: .dayDone(lastEndedAt: lastEnd),
            upcoming: [],
            tomorrowFirst: tomorrow.flatMap {
                segments(of: $0, timeZone: timeZone).first
            }
        )
    }

    static func segments(
        of plan: SelectedDayPlan,
        timeZone: TimeZone
    ) -> [Segment] {
        return plan.blocks
            .sorted { $0.startMinute < $1.startMinute }
            .compactMap { block in
                guard
                    let start = try? SelectedDayPlanTime.instant(
                        on: plan.date, minute: block.startMinute, in: timeZone),
                    let end = try? SelectedDayPlanTime.instant(
                        on: plan.date, minute: block.endMinute, in: timeZone)
                else { return nil }
                return Segment(
                    kind: block.kind == .focus ? .focus : .rest,
                    startsAt: start,
                    endsAt: end
                )
            }
    }
}
