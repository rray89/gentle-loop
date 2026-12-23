import Foundation

public enum Weekday:
    Int,
    Codable,
    CaseIterable,
    Equatable,
    Hashable,
    Sendable
{
    case sunday = 1
    case monday
    case tuesday
    case wednesday
    case thursday
    case friday
    case saturday
}

public struct LocalTime: Codable, Equatable, Comparable, Sendable {
    public let hour: Int
    public let minute: Int

    public var isValid: Bool {
        (0..<24).contains(hour) && (0..<60).contains(minute)
    }

    public init(hour: Int, minute: Int) {
        self.hour = hour
        self.minute = minute
    }

    public static func < (lhs: LocalTime, rhs: LocalTime) -> Bool {
        (lhs.hour, lhs.minute) < (rhs.hour, rhs.minute)
    }
}

public struct WorkdayRule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let revision: Int
    public let weekday: Weekday
    public let enabled: Bool
    public let localStartTime: LocalTime
    public let localEndTime: LocalTime

    public var isValid: Bool {
        revision >= 0
            && localStartTime.isValid
            && localEndTime.isValid
            && localStartTime != localEndTime
    }

    public init(
        id: UUID,
        revision: Int,
        weekday: Weekday,
        enabled: Bool,
        localStartTime: LocalTime,
        localEndTime: LocalTime
    ) {
        self.id = id
        self.revision = revision
        self.weekday = weekday
        self.enabled = enabled
        self.localStartTime = localStartTime
        self.localEndTime = localEndTime
    }
}

/// The absolute projection of one floating-local rule on one logical day.
public struct WorkWindowMatch: Codable, Equatable, Sendable {
    public let ruleID: UUID
    public let ruleRevision: Int
    public let localDayKey: String
    public let startAt: Date
    public let endAt: Date
    public let timeZoneIdentifier: String
    public let utcOffsetAtStart: Int

    public init(
        ruleID: UUID,
        ruleRevision: Int,
        localDayKey: String,
        startAt: Date,
        endAt: Date,
        timeZoneIdentifier: String,
        utcOffsetAtStart: Int
    ) {
        self.ruleID = ruleID
        self.ruleRevision = ruleRevision
        self.localDayKey = localDayKey
        self.startAt = startAt
        self.endAt = endAt
        self.timeZoneIdentifier = timeZoneIdentifier
        self.utcOffsetAtStart = utcOffsetAtStart
    }

    public func contains(_ date: Date) -> Bool {
        date >= startAt && date < endAt
    }

    public init(instance: WorkdayInstance) {
        self.init(
            ruleID: instance.ruleID,
            ruleRevision: instance.ruleRevision,
            localDayKey: instance.localDayKey,
            startAt: instance.startAt,
            endAt: instance.endAt,
            timeZoneIdentifier: instance.timeZoneIdentifier,
            utcOffsetAtStart: instance.utcOffsetAtStart
        )
    }
}

/// An immutable reporting boundary materialized from a mutable workday rule.
public struct WorkdayInstance: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let logicalWorkdayID: UUID
    public let ruleID: UUID
    public let ruleRevision: Int
    public let lineageSegment: Int
    public let localDayKey: String
    public let startAt: Date
    public let endAt: Date
    public let timeZoneIdentifier: String
    public let utcOffsetAtStart: Int

    public init(
        id: UUID,
        logicalWorkdayID: UUID,
        ruleID: UUID,
        ruleRevision: Int,
        lineageSegment: Int,
        localDayKey: String,
        startAt: Date,
        endAt: Date,
        timeZoneIdentifier: String,
        utcOffsetAtStart: Int
    ) {
        self.id = id
        self.logicalWorkdayID = logicalWorkdayID
        self.ruleID = ruleID
        self.ruleRevision = ruleRevision
        self.lineageSegment = lineageSegment
        self.localDayKey = localDayKey
        self.startAt = startAt
        self.endAt = endAt
        self.timeZoneIdentifier = timeZoneIdentifier
        self.utcOffsetAtStart = utcOffsetAtStart
    }

    public init(
        id: UUID,
        logicalWorkdayID: UUID,
        match: WorkWindowMatch,
        lineageSegment: Int = 0
    ) {
        self.init(
            id: id,
            logicalWorkdayID: logicalWorkdayID,
            ruleID: match.ruleID,
            ruleRevision: match.ruleRevision,
            lineageSegment: lineageSegment,
            localDayKey: match.localDayKey,
            startAt: match.startAt,
            endAt: match.endAt,
            timeZoneIdentifier: match.timeZoneIdentifier,
            utcOffsetAtStart: match.utcOffsetAtStart
        )
    }

    public func matches(_ match: WorkWindowMatch) -> Bool {
        ruleID == match.ruleID
            && ruleRevision == match.ruleRevision
            && localDayKey == match.localDayKey
            && startAt == match.startAt
            && endAt == match.endAt
            && timeZoneIdentifier == match.timeZoneIdentifier
    }
}

public enum WorkWindowResolver {
    /// Resolves `[startAt, endAt)` and checks both the current and prior local
    /// day so overnight windows retain the date on which they began.
    public static func match(
        at date: Date,
        rules: [WorkdayRule],
        timeZone: TimeZone
    ) -> WorkWindowMatch? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let localToday = calendar.startOfDay(for: date)
        guard
            let localYesterday = calendar.date(
                byAdding: .day,
                value: -1,
                to: localToday
            )
        else {
            return nil
        }

        return [localToday, localYesterday]
            .compactMap { day in
                match(
                    onLocalDayStartingAt: day,
                    containing: date,
                    rules: rules,
                    calendar: calendar,
                    timeZone: timeZone
                )
            }
            .max { $0.startAt < $1.startAt }
    }

    /// The next absolute start or end that can change automatic behavior.
    public static func nextBoundary(
        after date: Date,
        rules: [WorkdayRule],
        timeZone: TimeZone
    ) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let localToday = calendar.startOfDay(for: date)

        return (-1...8)
            .compactMap {
                calendar.date(
                    byAdding: .day,
                    value: $0,
                    to: localToday
                )
            }
            .flatMap { day in
                projectedMatches(
                    onLocalDayStartingAt: day,
                    rules: rules,
                    calendar: calendar,
                    timeZone: timeZone
                )
            }
            .flatMap { [$0.startAt, $0.endAt] }
            .filter { $0 > date }
            .min()
    }

    private static func match(
        onLocalDayStartingAt day: Date,
        containing date: Date,
        rules: [WorkdayRule],
        calendar: Calendar,
        timeZone: TimeZone
    ) -> WorkWindowMatch? {
        let weekdayValue = calendar.component(.weekday, from: day)
        guard let weekday = Weekday(rawValue: weekdayValue) else {
            return nil
        }

        return rules
            .filter { $0.weekday == weekday }
            .compactMap {
                projectedMatch(
                    for: $0,
                    onLocalDayStartingAt: day,
                    calendar: calendar,
                    timeZone: timeZone
                )
            }
            .filter { $0.contains(date) }
            .max { $0.startAt < $1.startAt }
    }

    private static func projectedMatches(
        onLocalDayStartingAt day: Date,
        rules: [WorkdayRule],
        calendar: Calendar,
        timeZone: TimeZone
    ) -> [WorkWindowMatch] {
        let weekdayValue = calendar.component(.weekday, from: day)
        guard let weekday = Weekday(rawValue: weekdayValue) else {
            return []
        }
        return rules
            .filter { $0.weekday == weekday }
            .compactMap {
                projectedMatch(
                    for: $0,
                    onLocalDayStartingAt: day,
                    calendar: calendar,
                    timeZone: timeZone
                )
            }
    }

    private static func projectedMatch(
        for rule: WorkdayRule,
        onLocalDayStartingAt day: Date,
        calendar: Calendar,
        timeZone: TimeZone
    ) -> WorkWindowMatch? {
        guard rule.enabled, rule.isValid else {
            return nil
        }
        guard
            let startAt = resolve(
                rule.localStartTime,
                onLocalDayStartingAt: day,
                calendar: calendar
            )
        else {
            return nil
        }

        let endsOnFollowingDay =
            rule.localEndTime <= rule.localStartTime
        guard
            let endDay = endsOnFollowingDay
                ? calendar.date(byAdding: .day, value: 1, to: day)
                : day,
            let endAt = resolve(
                rule.localEndTime,
                onLocalDayStartingAt: endDay,
                calendar: calendar
            ),
            startAt < endAt
        else {
            return nil
        }

        let components = calendar.dateComponents(
            [.year, .month, .day],
            from: day
        )
        guard
            let year = components.year,
            let month = components.month,
            let dayOfMonth = components.day
        else {
            return nil
        }
        let localDayKey = String(
            format: "%04d-%02d-%02d",
            year,
            month,
            dayOfMonth
        )
        return WorkWindowMatch(
            ruleID: rule.id,
            ruleRevision: rule.revision,
            localDayKey: localDayKey,
            startAt: startAt,
            endAt: endAt,
            timeZoneIdentifier: timeZone.identifier,
            utcOffsetAtStart: timeZone.secondsFromGMT(for: startAt)
        )
    }

    /// `.nextTime` implements the PRD's DST-gap policy and `.first` prevents
    /// a repeated fold time from producing a second window.
    private static func resolve(
        _ localTime: LocalTime,
        onLocalDayStartingAt day: Date,
        calendar: Calendar
    ) -> Date? {
        calendar.nextDate(
            after: day.addingTimeInterval(-1),
            matching: DateComponents(
                hour: localTime.hour,
                minute: localTime.minute,
                second: 0
            ),
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        )
    }
}

public enum WorkdayScheduleValidationError: Error, Equatable, Sendable {
    case invalidRule(UUID)
    case duplicateRuleID(UUID)
    case duplicateWeekday(Weekday)
    case overlappingRules(UUID, UUID)
}

public enum WorkdayScheduleValidator {
    private static let minutesPerDay = 24 * 60
    private static let minutesPerWeek = 7 * minutesPerDay

    public static func validate(_ rules: [WorkdayRule]) throws {
        var ruleIDs = Set<UUID>()
        var enabledWeekdays = Set<Weekday>()
        for rule in rules {
            guard rule.isValid else {
                throw WorkdayScheduleValidationError.invalidRule(rule.id)
            }
            guard ruleIDs.insert(rule.id).inserted else {
                throw WorkdayScheduleValidationError.duplicateRuleID(
                    rule.id
                )
            }
            if rule.enabled {
                guard enabledWeekdays.insert(rule.weekday).inserted else {
                    throw WorkdayScheduleValidationError.duplicateWeekday(
                        rule.weekday
                    )
                }
            }
        }

        let enabled = rules.filter(\.enabled)
        let intervals = enabled.map(interval)
        for leftIndex in intervals.indices {
            for rightIndex in intervals.indices
                where rightIndex > leftIndex
            {
                let left = intervals[leftIndex]
                let right = intervals[rightIndex]
                if overlapsAcrossWeeklyBoundary(left, right) {
                    throw WorkdayScheduleValidationError.overlappingRules(
                        left.id,
                        right.id
                    )
                }
            }
        }
    }

    private static func interval(
        _ rule: WorkdayRule
    ) -> (id: UUID, start: Int, end: Int) {
        let weekdayIndex = rule.weekday.rawValue - Weekday.sunday.rawValue
        let start = weekdayIndex * minutesPerDay
            + rule.localStartTime.hour * 60
            + rule.localStartTime.minute
        var end = weekdayIndex * minutesPerDay
            + rule.localEndTime.hour * 60
            + rule.localEndTime.minute
        if end <= start {
            end += minutesPerDay
        }
        return (rule.id, start, end)
    }

    private static func overlapsAcrossWeeklyBoundary(
        _ left: (id: UUID, start: Int, end: Int),
        _ right: (id: UUID, start: Int, end: Int)
    ) -> Bool {
        [-minutesPerWeek, 0, minutesPerWeek].contains { shift in
            let shiftedStart = right.start + shift
            let shiftedEnd = right.end + shift
            return left.start < shiftedEnd && shiftedStart < left.end
        }
    }
}

public enum DefaultWorkdaySchedule {
    public static let rules: [WorkdayRule] = [
        rule(
            id: "00000000-0000-0000-0000-000000000601",
            weekday: .monday
        ),
        rule(
            id: "00000000-0000-0000-0000-000000000602",
            weekday: .tuesday
        ),
        rule(
            id: "00000000-0000-0000-0000-000000000603",
            weekday: .wednesday
        ),
        rule(
            id: "00000000-0000-0000-0000-000000000604",
            weekday: .thursday
        ),
        rule(
            id: "00000000-0000-0000-0000-000000000605",
            weekday: .friday
        ),
    ]

    private static func rule(
        id: String,
        weekday: Weekday
    ) -> WorkdayRule {
        WorkdayRule(
            id: UUID(uuidString: id)!,
            revision: 0,
            weekday: weekday,
            enabled: true,
            localStartTime: LocalTime(hour: 9, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )
    }
}
