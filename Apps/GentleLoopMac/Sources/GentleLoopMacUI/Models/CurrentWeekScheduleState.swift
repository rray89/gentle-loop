import Foundation
import GentleLoopCore

/// A projection of the same persisted plans used by the command
/// service. Missing plans stay empty; a failed read never becomes an empty day.
public struct CurrentWeekScheduleState: Equatable, Sendable {
    public struct Day: Equatable, Identifiable, Sendable {
        public var id: SelectedDayPlanDate { plan.date }
        public let date: Date
        public let plan: SelectedDayPlan
        public let workday: SelectedDayPlanWorkday
        public let isToday: Bool
        /// The zone each block's persisted occurrence was authored in. Empty
        /// when the caller supplies no anchor source.
        public var blockTimeZones: [UUID: String] = [:]
    }

    public let days: [Day]
    public let now: Date
    public let timeZone: TimeZone
    public let currentMinute: Double
    /// False while the store cannot authorize any write, for example when
    /// its historical plans carry different time-zone anchors.
    public let permitsAuthoring: Bool

    /// `authoredTimeZones` reads the week's persisted block anchors once, so a
    /// day authored in another zone keeps its civil minutes and says so.
    public static func load(
        service: PlanCommandService,
        now: Date,
        timeZone: TimeZone,
        authoredTimeZones: ((SelectedDayPlanDate, SelectedDayPlanDate) throws -> [SelectedDayPlanDate: [UUID: String]])? = nil
    ) throws -> Self {
        let calendar = WorkdayCalendar.mondayFirstCalendar(in: timeZone)
        let today = calendar.startOfDay(for: now)
        guard let week = calendar.dateInterval(of: .weekOfYear, for: today) else {
            throw CurrentWeekScheduleReadError.invalidDate
        }
        let dates = try (0..<7).map { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: week.start) else {
                throw CurrentWeekScheduleReadError.invalidDate
            }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return (date: date, key: SelectedDayPlanDate(year: parts.year!, month: parts.month!, day: parts.day!))
        }
        let authored = try authoredTimeZones?(dates[0].key, dates[6].key) ?? [:]
        let days = try dates.map { entry in
            let key = entry.key
            let workday = try service.workday(for: key)
            guard workday.isValid else { throw CurrentWeekScheduleReadError.invalidWorkday }
            return Day(
                date: entry.date,
                plan: try service.load(for: key),
                workday: workday,
                isToday: calendar.isDate(entry.date, inSameDayAs: today),
                blockTimeZones: authored[key] ?? [:]
            )
        }
        let parts = calendar.dateComponents([.hour, .minute, .second], from: now)
        return Self(
            days: days, now: now, timeZone: timeZone,
            currentMinute: Double(parts.hour! * 60 + parts.minute!) + Double(parts.second!) / 60,
            permitsAuthoring: service.permitsAuthoring
        )
    }

    public var todayIndex: Int { days.firstIndex(where: \.isToday)! }

    func dateLabel(_ date: Date, template: String, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    var weekLabel: String {
        "\(dateLabel(days[0].date, template: "MMM d")) – \(dateLabel(days[6].date, template: "MMM d yyyy"))"
    }

    /// Plans store floating wall minutes. Formatting in UTC avoids asking a
    /// DST day to resolve a nonexistent/repeated local hour just to label it.
    static func timeLabel(_ minute: Int, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(secondsFromGMT: 0)!
        formatter.setLocalizedDateFormatFromTemplate(minute % 60 == 0 ? "j" : "jm")
        return formatter.string(from: Date(timeIntervalSince1970: Double(minute) * 60))
    }

    static func timeRange(start: Int, end: Int) -> String {
        "\(timeLabel(start)) – \(end == 1_440 ? "End of day" : timeLabel(end))"
    }

    func workdayLabel(_ day: Day) -> String {
        day.workday.isEnabled
            ? Self.timeRange(start: day.workday.startMinute, end: day.workday.endMinute)
            : "Not tracked"
    }

    /// A block's authored zone, only where it differs from the grid's zone.
    func authoredTimeZone(of block: SelectedDayPlanBlock, on day: Day) -> String? {
        guard let zone = day.blockTimeZones[block.id],
              zone != WorkdayMutationPolicy.normalizedIdentifier(timeZone.identifier) else { return nil }
        return zone
    }

    /// Present only when a day's blocks were not all authored in the grid's
    /// zone. Their civil minutes are shown as authored, never converted.
    func dayTimeZoneNote(_ day: Day) -> String? {
        let zones = Set(day.plan.blocks.compactMap { day.blockTimeZones[$0.id] })
        guard !zones.isEmpty,
              zones != [WorkdayMutationPolicy.normalizedIdentifier(timeZone.identifier)] else { return nil }
        return zones.count == 1 ? "\(zones.first!) time" : "Mixed time zones"
    }

    /// The grid's zone, then each day that keeps another authored zone.
    func timeZoneLabel(_ gridZone: String) -> String {
        let exceptions = days.compactMap { day in
            dayTimeZoneNote(day).map { "\(dateLabel(day.date, template: "EEE MMM d")): \($0)" }
        }
        return ([gridZone] + exceptions).joined(separator: " · ")
    }

    /// What one block shows. A block authored in another zone always carries
    /// a zone badge on its first row and hover text with its authored time,
    /// so a short block whose time row is hidden still names its zone. Both
    /// come from the persisted anchor, never from the block's note.
    struct BlockFace: Equatable {
        let title: String
        let timeLabel: String
        let zoneBadge: String?
        let help: String?
    }

    func blockFace(_ block: SelectedDayPlanBlock, on day: Day) -> BlockFace {
        let range = Self.timeRange(start: block.startMinute, end: block.endMinute)
        let zone = authoredTimeZone(of: block, on: day)
        return BlockFace(
            title: block.note.isEmpty ? (block.kind == .focus ? "Focus" : "Rest") : block.note,
            timeLabel: zone.map { "\(range) \($0)" } ?? range,
            zoneBadge: zone.map(Self.zoneBadge),
            help: zone.map { "\(range), \($0) time" }
        )
    }

    /// Hover text for a block. One too short to show its time names everything
    /// it leaves out, starting with its type.
    func blockHelp(_ block: SelectedDayPlanBlock, on day: Day, text: CurrentWeekScheduleLayout.BlockText) -> String? {
        let face = blockFace(block, on: day)
        guard text != .titleAndTime else { return face.help }
        let type = block.kind == .focus ? "Focus" : "Rest"
        return "\(face.title == type ? type : "\(type): \(face.title)"), \(face.help ?? face.timeLabel)"
    }

    /// A compact zone name for a narrow block: the identifier's last place.
    static func zoneBadge(_ identifier: String) -> String {
        (identifier.split(separator: "/").last.map(String.init) ?? identifier)
            .replacingOccurrences(of: "_", with: " ")
    }

    func blockTimeLabel(_ block: SelectedDayPlanBlock, on day: Day) -> String {
        blockFace(block, on: day).timeLabel
    }

    func dayAccessibilityLabel(_ day: Day, editable: Bool = false) -> String {
        "\(dateLabel(day.date, template: "EEEE MMMM d yyyy")), \(workdayLabel(day))\(day.isToday ? ", Today" : "")\(dayTimeZoneNote(day).map { ", \($0)" } ?? ""), \(editable ? "Edit Workday" : "read only")"
    }

    func blockAccessibilityLabel(_ block: SelectedDayPlanBlock, on day: Day) -> String {
        let editable = permitsAuthoring && ((!day.plan.immutableBlockIDs.contains(block.id)
            && ((try? SelectedDayPlanTime.instant(on: day.id, minute: block.startMinute, in: timeZone)).map { $0 > now } ?? false))
            || ScheduleBlockInspector.isEndEditable(block, in: day.plan, timeZone: timeZone, now: now))
        return "\(block.kind == .focus ? "Focus" : "Rest"), \(block.note.isEmpty ? (block.kind == .focus ? "Focus" : "Rest") : block.note), \(dateLabel(day.date, template: "EEEE MMMM d")), \(Self.timeRange(start: block.startMinute, end: block.endMinute))\(authoredTimeZone(of: block, on: day).map { ", \($0) time" } ?? ""), \(editable ? "Edit block" : "read only")"
    }
}

enum CurrentWeekScheduleReadError: Error {
    case invalidDate, invalidWorkday
}

/// Provisional First Usable Slice dimensions. A column never compresses below
/// 128 points; seven columns expand to fill a wider viewport.
struct CurrentWeekScheduleLayout: Equatable {
    static let axisWidth: CGFloat = 78
    static let headerHeight: CGFloat = 124
    static let minimumDayWidth: CGFloat = 128
    static let pointsPerMinute: CGFloat = 1.2
    /// Shorter blocks show only their first row (title and any zone badge).
    static let blockTimeRowMinimumHeight: CGFloat = 38
    /// Blocks keep their true height, so text that does not fit is left out
    /// instead of being cut off against the next block.
    static let blockTitleMinimumHeight: CGFloat = 17
    static let blockSmallTitleMinimumHeight: CGFloat = 12
    static let gridHeight: CGFloat = 1_440 * pointsPerMinute

    let viewport: CGSize
    var dayWidth: CGFloat { max(Self.minimumDayWidth, viewport.width / 7) }
    var gridWidth: CGFloat { dayWidth * 7 }
    var needsHorizontalScroll: Bool { gridWidth > viewport.width }

    func todayOrigin(dayIndex: Int, minute: Double) -> CGPoint {
        CGPoint(
            x: min(max(0, (CGFloat(dayIndex) + 0.5) * dayWidth - viewport.width / 2), max(0, gridWidth - viewport.width)),
            y: min(max(0, CGFloat(minute) * Self.pointsPerMinute - viewport.height * 0.4), max(0, Self.gridHeight - viewport.height))
        )
    }

    enum BlockText: Equatable { case none, smallTitle, title, titleAndTime }

    static func blockText(height: CGFloat) -> BlockText {
        if height >= blockTimeRowMinimumHeight { return .titleAndTime }
        if height >= blockTitleMinimumHeight { return .title }
        return height >= blockSmallTitleMinimumHeight ? .smallTitle : .none
    }

    func blockFrame(_ block: SelectedDayPlanBlock) -> CGRect {
        let start = min(1_440, max(0, block.startMinute))
        let end = min(1_440, max(start, block.endMinute))
        return CGRect(x: 3, y: CGFloat(start) * Self.pointsPerMinute,
                      width: max(0, dayWidth - 6), height: CGFloat(end - start) * Self.pointsPerMinute)
    }
}
