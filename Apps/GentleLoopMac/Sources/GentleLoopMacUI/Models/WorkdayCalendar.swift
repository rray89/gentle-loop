import Foundation
import GentleLoopCore

/// Additive configuration payload: recurring edits have a civil-date cutoff;
/// one-date edits retain their own resolved, named-zone snapshot. Older payloads
/// without this value continue to resolve from their existing recurring rules.
public struct WorkdayCalendar: Codable, Equatable, Sendable {
    public let anchorTimeZoneIdentifier: String
    public let baselineRules: [WorkdayRule]
    public var recurringRevisions: [WorkdayRecurringRevision]
    public var dateSnapshots: [WorkdayDateSnapshot]

    public init(anchorTimeZoneIdentifier: String, baselineRules: [WorkdayRule],
                recurringRevisions: [WorkdayRecurringRevision] = [], dateSnapshots: [WorkdayDateSnapshot] = []) {
        self.anchorTimeZoneIdentifier = anchorTimeZoneIdentifier
        self.baselineRules = baselineRules
        self.recurringRevisions = recurringRevisions
        self.dateSnapshots = dateSnapshots
    }

    func rules(for date: SelectedDayPlanDate) -> [WorkdayRule] {
        recurringRevisions.last(where: { $0.effectiveFrom.storageKey <= date.storageKey })?.rules ?? baselineRules
    }

    func validate() throws {
        guard let zone = TimeZone(identifier: anchorTimeZoneIdentifier),
              Set(dateSnapshots.map(\.date)).count == dateSnapshots.count,
              Set(recurringRevisions.map(\.effectiveFrom)).count == recurringRevisions.count,
              recurringRevisions.map(\.effectiveFrom.storageKey) == recurringRevisions.map(\.effectiveFrom.storageKey).sorted()
        else { throw GentleLoopConfigurationStoreError.invalidConfiguration }
        for rules in [baselineRules] + recurringRevisions.map(\.rules) {
            guard rules.count == 7, Set(rules.map(\.weekday)).count == 7, Set(rules.map(\.id)).count == 7,
                  rules.allSatisfy({ $0.revision >= 0 && SelectedDayPlanWorkday(rule: $0).isValid }) else {
                throw GentleLoopConfigurationStoreError.invalidConfiguration
            }
        }
        guard recurringRevisions.allSatisfy({ $0.effectiveFrom.isValid }) else {
            throw GentleLoopConfigurationStoreError.invalidConfiguration
        }
        for snapshot in dateSnapshots {
            guard snapshot.date.isValid, (0..<Int.max).contains(snapshot.revision), snapshot.workday.isValid,
                  snapshot.startsAt == (try? SelectedDayPlanTime.instant(on: snapshot.date, minute: snapshot.workday.startMinute, in: zone)),
                  snapshot.endsAt == (try? SelectedDayPlanTime.instant(on: snapshot.date, minute: snapshot.workday.endMinute, in: zone)),
                  snapshot.startsAt < snapshot.endsAt else {
                throw GentleLoopConfigurationStoreError.invalidConfiguration
            }
        }
    }
}

public struct WorkdayRecurringRevision: Codable, Equatable, Sendable {
    public let effectiveFrom: SelectedDayPlanDate
    public let rules: [WorkdayRule]
}

public struct WorkdayDateSnapshot: Codable, Equatable, Sendable {
    public let date: SelectedDayPlanDate
    public let revision: Int
    public let ruleID: UUID
    public let workday: SelectedDayPlanWorkday
    public let startsAt: Date
    public let endsAt: Date
}

extension GentleLoopConfiguration {
    func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
        if let snapshot = workdayCalendar?.dateSnapshots.first(where: { $0.date == date }) { return snapshot.workday }
        return SelectedDayPlanWorkday(rule: try workdayRule(for: date))
    }

    func workdayRule(for date: SelectedDayPlanDate) throws -> WorkdayRule {
        guard date.isValid,
              let instant = try? SelectedDayPlanTime.instant(on: date, minute: 720, in: .gmt) else {
            throw GentleLoopConfigurationStoreError.invalidConfiguration
        }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .gmt
        let weekday = calendar.component(.weekday, from: instant)
        guard let rule = (workdayCalendar?.rules(for: date) ?? workdayRules).first(where: { $0.weekday.rawValue == weekday }) else {
            throw GentleLoopConfigurationStoreError.invalidConfiguration
        }
        return rule
    }

    func workWindow(on date: SelectedDayPlanDate, fallbackTimeZone: TimeZone) throws -> WorkWindowMatch? {
        let zone = workdayCalendar.flatMap { TimeZone(identifier: $0.anchorTimeZoneIdentifier) } ?? fallbackTimeZone
        let workday = try workday(for: date)
        guard workday.isEnabled, workday.isValid else { return nil }
        let rule = try workdayRule(for: date)
        let snapshot = workdayCalendar?.dateSnapshots.first { $0.date == date }
        let start = try snapshot?.startsAt ?? SelectedDayPlanTime.instant(on: date, minute: workday.startMinute, in: zone)
        let end = try snapshot?.endsAt ?? SelectedDayPlanTime.instant(on: date, minute: workday.endMinute, in: zone)
        return WorkWindowMatch(ruleID: snapshot?.ruleID ?? rule.id, ruleRevision: snapshot?.revision ?? rule.revision,
                              localDayKey: date.storageKey, startAt: start, endAt: end,
                              timeZoneIdentifier: zone.identifier, utcOffsetAtStart: zone.secondsFromGMT(for: start))
    }

    /// Called only inside the same authority transaction as plan validation.
    /// A supplied calendar is never trusted to rewrite persisted history.
    func applyingRecurringChange(from current: Self, at now: Date, timeZone: TimeZone,
                                 permitsInitialEstablishment: Bool = false) throws -> Self {
        guard isValidSuccessor(of: current), workdayCalendar == current.workdayCalendar else {
            throw GentleLoopConfigurationStoreError.staleRevision
        }
        guard workdayRules != current.workdayRules else { return self }
        guard workdayRules.allSatisfy({ SelectedDayPlanWorkday(rule: $0).isValid }) else {
            throw GentleLoopConfigurationStoreError.unsupportedOvernightWorkday
        }
        var result = self
        if permitsInitialEstablishment {
            result.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: timeZone.identifier, baselineRules: workdayRules)
        } else {
            var calendar = current.workdayCalendar ?? WorkdayCalendar(anchorTimeZoneIdentifier: timeZone.identifier, baselineRules: current.workdayRules)
            let zone = TimeZone(identifier: calendar.anchorTimeZoneIdentifier)!
            let tomorrow = try WorkdayCalendar.day(after: WorkdayCalendar.date(at: now, in: zone))
            calendar.recurringRevisions.removeAll { $0.effectiveFrom.storageKey >= tomorrow.storageKey }
            calendar.recurringRevisions.append(WorkdayRecurringRevision(effectiveFrom: tomorrow, rules: workdayRules))
            result.workdayCalendar = calendar
        }
        try result.validate()
        return result
    }
}

extension WorkdayCalendar {
    static func mondayFirstCalendar(in zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = Weekday.monday.rawValue
        return calendar
    }

    /// `today` is already resolved in the plan's anchor zone. Use a civil
    /// calendar to compare date keys without resolving local midnight again.
    static func containsRemainingWeekDate(_ date: SelectedDayPlanDate, today: SelectedDayPlanDate) -> Bool {
        guard let start = try? SelectedDayPlanTime.instant(on: today, minute: 0, in: .gmt),
              let target = try? SelectedDayPlanTime.instant(on: date, minute: 0, in: .gmt),
              let week = mondayFirstCalendar(in: .gmt).dateInterval(of: .weekOfYear, for: start)
        else { return false }
        return target >= start && target < week.end
    }

    static func date(at now: Date, in zone: TimeZone) -> SelectedDayPlanDate {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let values = calendar.dateComponents([.year, .month, .day], from: now)
        return .init(year: values.year!, month: values.month!, day: values.day!)
    }
    static func day(after date: SelectedDayPlanDate) throws -> SelectedDayPlanDate {
        self.date(at: try SelectedDayPlanTime.instant(on: date, minute: 1_440, in: .gmt), in: .gmt)
    }
}
