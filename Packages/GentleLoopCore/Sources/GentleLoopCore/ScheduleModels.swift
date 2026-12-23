import Foundation

public enum ScheduleKind:
    String,
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    case focus
    case rest

    public var intentKind: IntentKind {
        switch self {
        case .focus:
            .focus
        case .rest:
            .timedRest
        }
    }
}

public enum ScheduleStartPolicy:
    String,
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    case notify
    case autoStart
}

public enum ScheduleTimeZoneMode: String, Codable, Equatable, Sendable {
    case floatingLocal
}

public struct ScheduleRule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let revision: Int
    public let kind: ScheduleKind
    public let weekdays: [Weekday]
    public let localStartTime: LocalTime
    public let duration: TimeInterval
    public let enabled: Bool
    public let startPolicy: ScheduleStartPolicy
    public let gracePeriod: TimeInterval
    public let timeZoneMode: ScheduleTimeZoneMode

    public var isValid: Bool {
        revision >= 0
            && !weekdays.isEmpty
            && Set(weekdays.map(\.rawValue)).count == weekdays.count
            && localStartTime.isValid
            && duration.isFinite
            && duration > 0
            && duration <= 24 * 60 * 60
            && gracePeriod.isFinite
            && (0...(30 * 60)).contains(gracePeriod)
            && timeZoneMode == .floatingLocal
    }

    public init(
        id: UUID,
        revision: Int,
        kind: ScheduleKind,
        weekdays: [Weekday],
        localStartTime: LocalTime,
        duration: TimeInterval,
        enabled: Bool,
        startPolicy: ScheduleStartPolicy,
        gracePeriod: TimeInterval,
        timeZoneMode: ScheduleTimeZoneMode
    ) {
        self.id = id
        self.revision = revision
        self.kind = kind
        self.weekdays = weekdays
        self.localStartTime = localStartTime
        self.duration = duration
        self.enabled = enabled
        self.startPolicy = startPolicy
        self.gracePeriod = gracePeriod
        self.timeZoneMode = timeZoneMode
    }
}

/// Stable identity for one revision of one rule on one floating-local date.
public struct ScheduleOccurrenceID:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let ruleID: UUID
    public let ruleRevision: Int
    public let logicalLocalDate: String

    public init(
        ruleID: UUID,
        ruleRevision: Int,
        logicalLocalDate: String
    ) {
        self.ruleID = ruleID
        self.ruleRevision = ruleRevision
        self.logicalLocalDate = logicalLocalDate
    }
}

/// Stable identity for the single logical occurrence a rule can produce on
/// one floating-local date, independent of later rule revisions.
public struct ScheduleLogicalSlotID:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let ruleID: UUID
    public let logicalLocalDate: String

    public init(
        ruleID: UUID,
        logicalLocalDate: String
    ) {
        self.ruleID = ruleID
        self.logicalLocalDate = logicalLocalDate
    }
}

public extension ScheduleOccurrenceID {
    var logicalSlot: ScheduleLogicalSlotID {
        ScheduleLogicalSlotID(
            ruleID: ruleID,
            logicalLocalDate: logicalLocalDate
        )
    }
}

/// Immutable absolute timing projection retained even if the rule or time zone
/// later changes. `totalSnoozedDuration` is occurrence outcome bookkeeping and
/// never changes the projection or stable identity.
public struct ScheduleOccurrence:
    Codable,
    Equatable,
    Identifiable,
    Sendable
{
    public let id: ScheduleOccurrenceID
    public let kind: ScheduleKind
    public let startPolicy: ScheduleStartPolicy
    public let scheduledStartAt: Date
    public let scheduledEndAt: Date
    public let graceEndsAt: Date
    public let timeZoneIdentifier: String
    public let utcOffsetAtStart: Int
    public let totalSnoozedDuration: TimeInterval

    public init(
        id: ScheduleOccurrenceID,
        kind: ScheduleKind,
        startPolicy: ScheduleStartPolicy,
        scheduledStartAt: Date,
        scheduledEndAt: Date,
        graceEndsAt: Date,
        timeZoneIdentifier: String,
        utcOffsetAtStart: Int,
        totalSnoozedDuration: TimeInterval = 0
    ) {
        self.id = id
        self.kind = kind
        self.startPolicy = startPolicy
        self.scheduledStartAt = scheduledStartAt
        self.scheduledEndAt = scheduledEndAt
        self.graceEndsAt = graceEndsAt
        self.timeZoneIdentifier = timeZoneIdentifier
        self.utcOffsetAtStart = utcOffsetAtStart
        self.totalSnoozedDuration = totalSnoozedDuration
    }

    public func recordingSnooze(_ duration: TimeInterval) -> Self {
        Self(
            id: id,
            kind: kind,
            startPolicy: startPolicy,
            scheduledStartAt: scheduledStartAt,
            scheduledEndAt: scheduledEndAt,
            graceEndsAt: graceEndsAt,
            timeZoneIdentifier: timeZoneIdentifier,
            utcOffsetAtStart: utcOffsetAtStart,
            totalSnoozedDuration: duration
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case startPolicy
        case scheduledStartAt
        case scheduledEndAt
        case graceEndsAt
        case timeZoneIdentifier
        case utcOffsetAtStart
        case totalSnoozedDuration
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ScheduleOccurrenceID.self, forKey: .id)
        kind = try container.decode(ScheduleKind.self, forKey: .kind)
        startPolicy = try container.decode(
            ScheduleStartPolicy.self,
            forKey: .startPolicy
        )
        scheduledStartAt = try container.decode(
            Date.self,
            forKey: .scheduledStartAt
        )
        scheduledEndAt = try container.decode(
            Date.self,
            forKey: .scheduledEndAt
        )
        graceEndsAt = try container.decode(
            Date.self,
            forKey: .graceEndsAt
        )
        timeZoneIdentifier = try container.decode(
            String.self,
            forKey: .timeZoneIdentifier
        )
        utcOffsetAtStart = try container.decode(
            Int.self,
            forKey: .utcOffsetAtStart
        )
        totalSnoozedDuration = try container.decodeIfPresent(
            TimeInterval.self,
            forKey: .totalSnoozedDuration
        ) ?? 0
    }
}

public enum SchedulePendingReason: String, Codable, Equatable, Sendable {
    case awaitingConfirmation
    case away
    case blockedByManual
    case protectionBlocked
    case protectionUnknown
}

public struct PendingScheduleOccurrence:
    Codable,
    Equatable,
    Sendable
{
    public let occurrence: ScheduleOccurrence
    public let revision: Int
    public let reason: SchedulePendingReason
    public let eligibleAt: Date
    public let totalSnoozedDuration: TimeInterval
    public let totalProtectionDeferredDuration: TimeInterval

    public init(
        occurrence: ScheduleOccurrence,
        revision: Int = 0,
        reason: SchedulePendingReason,
        eligibleAt: Date,
        totalSnoozedDuration: TimeInterval = 0,
        totalProtectionDeferredDuration: TimeInterval = 0
    ) {
        self.occurrence = occurrence
        self.revision = revision
        self.reason = reason
        self.eligibleAt = eligibleAt
        self.totalSnoozedDuration = totalSnoozedDuration
        self.totalProtectionDeferredDuration =
            totalProtectionDeferredDuration
    }

    public func snoozed(by duration: TimeInterval) -> Self {
        Self(
            occurrence: occurrence,
            revision: nextRevision,
            reason: reason,
            eligibleAt: eligibleAt.addingTimeInterval(duration),
            totalSnoozedDuration: totalSnoozedDuration + duration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration
        )
    }

    public func deferredByProtection(
        from date: Date,
        by duration: TimeInterval,
        reason: SchedulePendingReason
    ) -> Self {
        Self(
            occurrence: occurrence,
            revision: nextRevision,
            reason: reason,
            eligibleAt: date.addingTimeInterval(duration),
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration + duration
        )
    }

    public func reevaluatingProtection(
        at date: Date,
        after duration: TimeInterval,
        reason: SchedulePendingReason
    ) -> Self {
        Self(
            occurrence: occurrence,
            revision: nextRevision,
            reason: reason,
            eligibleAt: date.addingTimeInterval(duration),
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration
        )
    }

    public func updating(
        reason: SchedulePendingReason,
        eligibleAt: Date
    ) -> Self {
        Self(
            occurrence: occurrence,
            revision: nextRevision,
            reason: reason,
            eligibleAt: eligibleAt,
            totalSnoozedDuration: totalSnoozedDuration,
            totalProtectionDeferredDuration:
                totalProtectionDeferredDuration
        )
    }

    private enum CodingKeys: String, CodingKey {
        case occurrence
        case revision
        case reason
        case eligibleAt
        case totalSnoozedDuration
        case totalProtectionDeferredDuration
    }

    private var nextRevision: Int {
        revision == Int.max ? Int.max : revision + 1
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(
            keyedBy: CodingKeys.self
        )
        occurrence = try container.decode(
            ScheduleOccurrence.self,
            forKey: .occurrence
        )
        revision = try container.decodeIfPresent(
            Int.self,
            forKey: .revision
        ) ?? 0
        reason = try container.decode(
            SchedulePendingReason.self,
            forKey: .reason
        )
        eligibleAt = try container.decode(
            Date.self,
            forKey: .eligibleAt
        )
        totalSnoozedDuration = try container.decodeIfPresent(
            TimeInterval.self,
            forKey: .totalSnoozedDuration
        ) ?? 0
        totalProtectionDeferredDuration =
            try container.decodeIfPresent(
                TimeInterval.self,
                forKey: .totalProtectionDeferredDuration
            ) ?? 0
    }
}

public struct CompletedScheduleOccurrence:
    Codable,
    Equatable,
    Sendable
{
    public let occurrence: ScheduleOccurrence
    public let endedAt: Date
    public let reason: TerminalReason

    public init(
        occurrence: ScheduleOccurrence,
        endedAt: Date,
        reason: TerminalReason
    ) {
        self.occurrence = occurrence
        self.endedAt = endedAt
        self.reason = reason
    }
}

public struct ScheduleReconciliationContext: Equatable, Sendable {
    public let occurrences: [ScheduleOccurrence]
    public let presence: IntentDeadlinePresence
    public let protection: RoutineProtectionConfidence
    public let nextIntentID: UUID

    public init(
        occurrences: [ScheduleOccurrence],
        presence: IntentDeadlinePresence,
        protection: RoutineProtectionConfidence,
        nextIntentID: UUID
    ) {
        self.occurrences = occurrences
        self.presence = presence
        self.protection = protection
        self.nextIntentID = nextIntentID
    }
}

public enum ScheduleRecurrenceResolver {
    /// Returns only occurrences from the current local day plus an overlapping
    /// prior-day occurrence. Older dates are intentionally never backfilled.
    public static func relevantOccurrences(
        at date: Date,
        rules: [ScheduleRule],
        timeZone: TimeZone
    ) -> [ScheduleOccurrence] {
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
            return []
        }

        let current = projectedOccurrences(
            onLocalDayStartingAt: localToday,
            rules: rules,
            calendar: calendar,
            timeZone: timeZone
        )
        let overlappingPrior = projectedOccurrences(
            onLocalDayStartingAt: localYesterday,
            rules: rules,
            calendar: calendar,
            timeZone: timeZone
        ).filter {
            max($0.scheduledEndAt, $0.graceEndsAt) > localToday
        }
        return (overlappingPrior + current)
            .filter { $0.scheduledStartAt <= date }
            .sorted(by: occurrenceOrder)
    }

    public static func upcomingOccurrences(
        after date: Date,
        through end: Date,
        rules: [ScheduleRule],
        timeZone: TimeZone
    ) -> [ScheduleOccurrence] {
        guard date < end else {
            return []
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let firstDay = calendar.startOfDay(for: date)
        let lastDay = calendar.startOfDay(for: end)
        var day = firstDay
        var result: [ScheduleOccurrence] = []
        while day <= lastDay {
            result.append(contentsOf: projectedOccurrences(
                onLocalDayStartingAt: day,
                rules: rules,
                calendar: calendar,
                timeZone: timeZone
            ))
            guard
                let nextDay = calendar.date(
                    byAdding: .day,
                    value: 1,
                    to: day
                ),
                nextDay > day
            else {
                break
            }
            day = nextDay
        }
        return result
            .filter { $0.scheduledStartAt < end && $0.scheduledEndAt > date }
            .sorted(by: occurrenceOrder)
    }

    public static func nextBoundary(
        after date: Date,
        rules: [ScheduleRule],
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
            .flatMap {
                projectedOccurrences(
                    onLocalDayStartingAt: $0,
                    rules: rules,
                    calendar: calendar,
                    timeZone: timeZone
                )
            }
            .flatMap {
                [
                    $0.scheduledStartAt,
                    $0.graceEndsAt,
                    $0.scheduledEndAt,
                ]
            }
            .filter { $0 > date }
            .min()
    }

    private static func projectedOccurrences(
        onLocalDayStartingAt day: Date,
        rules: [ScheduleRule],
        calendar: Calendar,
        timeZone: TimeZone
    ) -> [ScheduleOccurrence] {
        guard
            let weekday = Weekday(
                rawValue: calendar.component(.weekday, from: day)
            ),
            let localDayKey = localDayKey(day, calendar: calendar)
        else {
            return []
        }

        return rules.compactMap { rule in
            guard
                rule.enabled,
                rule.isValid,
                rule.weekdays.contains(weekday),
                let start = FloatingLocalTimeResolver.resolve(
                    rule.localStartTime,
                    onLocalDayStartingAt: day,
                    calendar: calendar
                )
            else {
                return nil
            }
            return ScheduleOccurrence(
                id: ScheduleOccurrenceID(
                    ruleID: rule.id,
                    ruleRevision: rule.revision,
                    logicalLocalDate: localDayKey
                ),
                kind: rule.kind,
                startPolicy: rule.startPolicy,
                scheduledStartAt: start,
                scheduledEndAt: start.addingTimeInterval(rule.duration),
                graceEndsAt: start.addingTimeInterval(rule.gracePeriod),
                timeZoneIdentifier: timeZone.identifier,
                utcOffsetAtStart: timeZone.secondsFromGMT(for: start)
            )
        }
        .sorted(by: occurrenceOrder)
    }

    private static func localDayKey(
        _ day: Date,
        calendar: Calendar
    ) -> String? {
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
        return String(
            format: "%04d-%02d-%02d",
            year,
            month,
            dayOfMonth
        )
    }

    private static func occurrenceOrder(
        _ lhs: ScheduleOccurrence,
        _ rhs: ScheduleOccurrence
    ) -> Bool {
        if lhs.scheduledStartAt != rhs.scheduledStartAt {
            return lhs.scheduledStartAt < rhs.scheduledStartAt
        }
        if lhs.id.ruleID != rhs.id.ruleID {
            return lhs.id.ruleID.uuidString < rhs.id.ruleID.uuidString
        }
        return lhs.id.ruleRevision < rhs.id.ruleRevision
    }
}

enum FloatingLocalTimeResolver {
    /// `.nextTime` advances a nonexistent gap time and `.first` suppresses a
    /// duplicate fold occurrence.
    static func resolve(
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

public enum ScheduleValidationError: Error, Equatable, Sendable {
    case invalidRule(UUID)
    case duplicateRuleID(UUID)
    case invalidWorkdaySchedule
    case overlappingRules(UUID, UUID)
    case outsideWorkWindow(UUID, Weekday)
}

public enum ScheduleValidator {
    private static let secondsPerDay: TimeInterval = 24 * 60 * 60
    private static let secondsPerWeek = 7 * secondsPerDay

    public static func validate(
        _ rules: [ScheduleRule],
        within workdayRules: [WorkdayRule]
    ) throws {
        do {
            try WorkdayScheduleValidator.validate(workdayRules)
        } catch {
            throw ScheduleValidationError.invalidWorkdaySchedule
        }

        var ruleIDs = Set<UUID>()
        for rule in rules {
            guard rule.isValid else {
                throw ScheduleValidationError.invalidRule(rule.id)
            }
            guard ruleIDs.insert(rule.id).inserted else {
                throw ScheduleValidationError.duplicateRuleID(rule.id)
            }
        }

        let workdayIntervals = workdayRules
            .filter(\.enabled)
            .map(workdayInterval)
        let scheduleIntervals = rules
            .filter(\.enabled)
            .flatMap(scheduleIntervals)

        for occurrence in scheduleIntervals {
            guard
                workdayIntervals.contains(where: {
                    contains(
                        occurrence,
                        in: $0,
                        acrossWeeklyBoundary: true
                    )
                })
            else {
                throw ScheduleValidationError.outsideWorkWindow(
                    occurrence.id,
                    occurrence.weekday
                )
            }
        }

        for leftIndex in scheduleIntervals.indices {
            for rightIndex in scheduleIntervals.indices
                where rightIndex > leftIndex
            {
                let left = scheduleIntervals[leftIndex]
                let right = scheduleIntervals[rightIndex]
                if overlapsAcrossWeeklyBoundary(left, right) {
                    throw ScheduleValidationError.overlappingRules(
                        left.id,
                        right.id
                    )
                }
            }
        }
    }

    private struct WeeklyInterval {
        let id: UUID
        let weekday: Weekday
        let start: TimeInterval
        let end: TimeInterval
    }

    private static func scheduleIntervals(
        _ rule: ScheduleRule
    ) -> [WeeklyInterval] {
        rule.weekdays.map { weekday in
            let start = weeklyStart(
                weekday: weekday,
                localTime: rule.localStartTime
            )
            return WeeklyInterval(
                id: rule.id,
                weekday: weekday,
                start: start,
                end: start + rule.duration
            )
        }
    }

    private static func workdayInterval(
        _ rule: WorkdayRule
    ) -> WeeklyInterval {
        let start = weeklyStart(
            weekday: rule.weekday,
            localTime: rule.localStartTime
        )
        var end = weeklyStart(
            weekday: rule.weekday,
            localTime: rule.localEndTime
        )
        if end <= start {
            end += secondsPerDay
        }
        return WeeklyInterval(
            id: rule.id,
            weekday: rule.weekday,
            start: start,
            end: end
        )
    }

    private static func weeklyStart(
        weekday: Weekday,
        localTime: LocalTime
    ) -> TimeInterval {
        let weekdayIndex =
            weekday.rawValue - Weekday.sunday.rawValue
        return TimeInterval(weekdayIndex) * secondsPerDay
            + TimeInterval(localTime.hour * 60 + localTime.minute) * 60
    }

    private static func contains(
        _ inner: WeeklyInterval,
        in outer: WeeklyInterval,
        acrossWeeklyBoundary: Bool
    ) -> Bool {
        let shifts: [TimeInterval] = acrossWeeklyBoundary
            ? [-secondsPerWeek, 0, secondsPerWeek]
            : [0]
        return shifts.contains { shift in
            let outerStart = outer.start + shift
            let outerEnd = outer.end + shift
            return inner.start >= outerStart && inner.end <= outerEnd
        }
    }

    private static func overlapsAcrossWeeklyBoundary(
        _ left: WeeklyInterval,
        _ right: WeeklyInterval
    ) -> Bool {
        [-secondsPerWeek, 0, secondsPerWeek].contains { shift in
            let rightStart = right.start + shift
            let rightEnd = right.end + shift
            return left.start < rightEnd && rightStart < left.end
        }
    }
}
