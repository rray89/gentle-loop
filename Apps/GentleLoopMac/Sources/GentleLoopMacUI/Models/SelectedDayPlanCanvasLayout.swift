import Foundation

import GentleLoopCore

/// Keeps adjacent short Schedule blocks individually visible and selectable.
/// The canvas may grow vertically on dense days; it never overlays one block's
/// required hit target onto the next block's chronological position.
public enum SelectedDayPlanCanvasLayout {
    public static let ordinaryPointsPerMinute = 24.0 / 15.0
    public static let minimumInteractiveHeight = 18.0

    public static func pointsPerMinute(for blockDurations: [Int]) -> Double {
        guard let shortest = blockDurations.filter({ $0 > 0 }).min() else {
            return ordinaryPointsPerMinute
        }
        return max(
            ordinaryPointsPerMinute,
            minimumInteractiveHeight / Double(shortest)
        )
    }
}

/// The hour axis changes scale to keep short blocks selectable. Keep the same
/// time at the top of the viewport when an external write changes that scale.
struct SelectedDayScheduleViewport {
    struct Geometry: Equatable {
        let top: CGFloat
        let height: CGFloat
        let viewportHeight: CGFloat
    }

    private var geometry: Geometry?
    private var targetTop: CGFloat?

    mutating func preserveTopMinute(from oldScale: CGFloat, to newScale: CGFloat, headerHeight: CGFloat) {
        guard oldScale != newScale, let geometry, geometry.top > headerHeight else { return }
        let topMinute = (geometry.top - headerHeight) / oldScale
        targetTop = headerHeight + topMinute * newScale
    }

    mutating func update(_ next: Geometry) -> CGFloat? {
        let previousHeight = geometry?.height
        geometry = next
        // A scroll command issued against the old document would be clamped
        // before the enlarged grid can show the requested time.
        guard let targetTop, previousHeight != next.height else { return nil }
        self.targetTop = nil
        return min(targetTop, max(0, next.height - next.viewportHeight))
    }
}

/// The Weekly Schedule always exposes one whole local calendar day.  This
/// small presentation seam keeps the canvas's white/editable versus
/// grey/read-only treatment aligned with the persisted plan authority.
public enum SelectedDayPlanWeeklyTimeline {
    public static let startMinute = 0
    public static let endMinute = 24 * 60

    public struct TimeRange: Equatable, Identifiable {
        public let startMinute: Int
        public let endMinute: Int

        public var id: Int { startMinute }
    }

    public enum SlotAvailability: Equatable {
        case editable
        case pastTime
        case outsideWorkday
        case notWorkingDay

        public var isEditable: Bool { self == .editable }
    }

    public static func availability(
        at minute: Int,
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability
    ) -> SlotAvailability {
        guard workday.isEnabled else { return .notWorkingDay }
        guard minute >= workday.startMinute, minute < workday.endMinute else {
            return .outsideWorkday
        }
        return editability.permits(startMinute: minute)
            ? .editable
            : .pastTime
    }

    /// Splits the visible day exactly at authoritative Workday/current-time
    /// boundaries as well as ordinary quarter-hour guide lines. Rendering and
    /// hit testing share these ranges, so an off-grid boundary never leaks a
    /// grey/read-only or white/editable 15-minute bucket across its minute.
    public static func timeRanges(
        workday: SelectedDayPlanWorkday,
        editability: SelectedDayPlanEditability,
        additionalBoundaries: [Int] = []
    ) -> [TimeRange] {
        var boundaries = Set(stride(from: startMinute, through: endMinute, by: 15))
        boundaries.formUnion(additionalBoundaries)
        if workday.isEnabled {
            boundaries.insert(workday.startMinute)
            boundaries.insert(workday.endMinute)
        }
        if case let .elapsedToday(throughMinute) = editability {
            boundaries.insert(throughMinute)
        }
        let sorted = boundaries.filter {
            $0 >= startMinute && $0 <= endMinute
        }.sorted()
        return zip(sorted, sorted.dropFirst()).map { start, end in
            TimeRange(startMinute: start, endMinute: end)
        }
    }

    /// Makes each white creation control cover every editable minute through
    /// the next eligible creation boundary. Visual quarter-hour guides remain
    /// independent, so an off-grid Workday boundary cannot leave a white gap
    /// that looks editable but does nothing.
    public static func creationRanges(
        starts: [Int],
        endingAt endMinute: Int
    ) -> [TimeRange] {
        let sorted = Array(
            Set(starts.filter { $0 >= startMinute && $0 < endMinute })
        ).sorted()
        return sorted.enumerated().compactMap { index, start in
            let end = index + 1 < sorted.count
                ? sorted[index + 1]
                : endMinute
            guard end > start else { return nil }
            return TimeRange(startMinute: start, endMinute: end)
        }
    }

    /// Starts a periodic refresh at the next wall-minute edge rather than one
    /// minute after the view happened to open.
    public static func nextMinuteBoundary(
        after date: Date,
        calendar: Calendar = .current
    ) -> Date {
        calendar.dateInterval(of: .minute, for: date)?.end
            ?? date.addingTimeInterval(60)
    }
}
