import Foundation

/// Resolves wall-clock input in the plan's anchor calendar. 1440 is an explicit
/// exclusive end-of-date endpoint; ordinary 12 AM is always minute zero.
public enum SelectedDayPlanTime {
    public enum Resolution: Equatable, Sendable {
        case unique(Date)
        /// Only this first instant is eligible for one-time authoring.
        case foldFirst(Date)
        case gap

        public var instant: Date? {
            switch self {
            case let .unique(instant), let .foldFirst(instant): instant
            case .gap: nil
            }
        }
    }

    public static func instant(on date: SelectedDayPlanDate, minute: Int, in timeZone: TimeZone) throws -> Date {
        guard let instant = try resolve(on: date, minute: minute, in: timeZone).instant else {
            throw ResolutionError.nonexistentTime
        }
        return instant
    }

    /// Invert the system's actual UTC offsets, then round-trip every candidate.
    /// Foundation's repeatedTimePolicy alone does not distinguish all non-hour
    /// folds. No candidate is shifted to recover an absent local time.
    public static func resolve(on date: SelectedDayPlanDate, minute: Int, in timeZone: TimeZone) throws -> Resolution {
        guard date.isValid, (0...1_440).contains(minute) else { throw ResolutionError.invalidTime }
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone(secondsFromGMT: 0)!
        var day = DateComponents(year: date.year, month: date.month, day: date.day)
        if minute == 1_440 {
            guard let start = civil.date(from: day), let next = civil.date(byAdding: .day, value: 1, to: start) else {
                throw ResolutionError.invalidTime
            }
            day = civil.dateComponents([.year, .month, .day], from: next)
        }
        day.hour = minute == 1_440 ? 0 : minute / 60
        day.minute = minute % 60
        day.second = 0
        guard let wallCoordinate = civil.date(from: day) else { throw ResolutionError.invalidTime }
        var calendar = civil
        calendar.timeZone = timeZone

        // This is a UTC search envelope, not a civil-day duration. Two days on
        // either side cover IANA offsets and date-line jumps. The transition API
        // exposes the system's offset changes, including non-hour changes.
        let lower = wallCoordinate.addingTimeInterval(-172_800)
        let upper = wallCoordinate.addingTimeInterval(172_800)
        var offsets: Set<Int> = [timeZone.secondsFromGMT(for: lower), timeZone.secondsFromGMT(for: upper)]
        var cursor = lower
        while let transition = timeZone.nextDaylightSavingTimeTransition(after: cursor), transition <= upper {
            guard transition > cursor else { throw ResolutionError.invalidTime }
            offsets.insert(timeZone.secondsFromGMT(for: transition.addingTimeInterval(-1)))
            offsets.insert(timeZone.secondsFromGMT(for: transition))
            cursor = transition
        }
        let candidates = offsets.compactMap { offset -> Date? in
            let candidate = wallCoordinate.addingTimeInterval(-Double(offset))
            let actual = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: candidate)
            guard actual.year == day.year, actual.month == day.month, actual.day == day.day,
                  actual.hour == day.hour, actual.minute == day.minute, actual.second == 0 else { return nil }
            return candidate
        }.sorted()
        guard let first = candidates.first else { return .gap }
        return candidates.count > 1 ? .foldFirst(first) : .unique(first)
    }

    public enum ResolutionError: Error, Equatable, Sendable {
        case invalidTime
        case nonexistentTime
    }
}
