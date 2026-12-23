#if DEBUG
import Foundation
import GentleLoopCore

/// Samples the installed database, not a table of assumed jurisdiction rules.
/// The UTC/civil arithmetic here is a test oracle independent of the resolver.
struct M3B04DSTLabSample {
    enum Scenario: String, CaseIterable, Identifiable {
        case gapStart = "Gap at Start", gapEnd = "Gap at End"
        case foldStart = "Fold at Start", foldEnd = "Fold at End"
        case spanningGap = "Span Gap", spanningFold = "Span Fold"
        case shortFoldOne = "Fold · 1 clock minute", shortFoldTwo = "Fold · 2 clock minutes"
        var id: Self { self }
        var isGap: Bool { self == .gapStart || self == .gapEnd || self == .spanningGap }
    }
    let zone: TimeZone
    let date: SelectedDayPlanDate
    let transition: Date
    let beforeOffset: Int
    let afterOffset: Int
    let lowerMinute: Int
    let upperMinute: Int
    let databaseVersion: String
    var now: Date { transition.addingTimeInterval(-172_800) }
    var midpoint: Int { (lowerMinute + upperMinute) / 2 }

    static func sample(zoneIdentifier: String = "America/New_York", gap: Bool) throws -> Self {
        guard let zone = TimeZone(identifier: zoneIdentifier) else { throw SampleError.unavailable }
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone(secondsFromGMT: 0)!
        var cursor = civil.date(from: .init(year: 2026, month: 1, day: 1))!
        let end = civil.date(from: .init(year: 2027, month: 1, day: 1))!
        while let transition = zone.nextDaylightSavingTimeTransition(after: cursor), transition < end {
            guard transition > cursor else { throw SampleError.unavailable }
            cursor = transition
            let before = zone.secondsFromGMT(for: transition.addingTimeInterval(-1))
            let after = zone.secondsFromGMT(for: transition)
            guard before != after, (after > before) == gap else { continue }
            let lower = civil.dateComponents([.year, .month, .day, .hour, .minute, .second],
                from: transition.addingTimeInterval(Double(min(before, after))))
            let upper = civil.dateComponents([.year, .month, .day, .hour, .minute, .second],
                from: transition.addingTimeInterval(Double(max(before, after))))
            guard lower.year == upper.year, lower.month == upper.month, lower.day == upper.day,
                  lower.second == 0, upper.second == 0,
                  let year = lower.year, let month = lower.month, let day = lower.day,
                  let lh = lower.hour, let lm = lower.minute, let uh = upper.hour, let um = upper.minute else { continue }
            let low = lh * 60 + lm, high = uh * 60 + um
            guard low >= 31, high <= 1_410, high > low else { continue }
            return Self(zone: zone, date: .init(year: year, month: month, day: day), transition: transition,
                        beforeOffset: before, afterOffset: after, lowerMinute: low, upperMinute: high,
                        databaseVersion: TimeZone.timeZoneDataVersion)
        }
        throw SampleError.unavailable
    }

    func minutes(for scenario: Scenario) -> (start: Int, end: Int) {
        switch scenario {
        case .gapStart, .foldStart: (midpoint, upperMinute + 30)
        case .gapEnd, .foldEnd: (lowerMinute - 30, midpoint)
        case .spanningGap, .spanningFold: (lowerMinute - 30, upperMinute + 30)
        case .shortFoldOne: (upperMinute - 1, upperMinute)
        case .shortFoldTwo: (upperMinute - 1, upperMinute + 1)
        }
    }

    /// Expected first/second UTC of a repeated midpoint, independently obtained
    /// from the sampled transition offsets (never from SelectedDayPlanTime).
    var midpointCandidates: [Date] {
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone(secondsFromGMT: 0)!
        let coordinate = civil.date(from: .init(year: date.year, month: date.month, day: date.day,
                                                hour: midpoint / 60, minute: midpoint % 60))!
        return [beforeOffset, afterOffset].map { coordinate.addingTimeInterval(-Double($0)) }.sorted()
    }

    enum SampleError: Error, LocalizedError {
        case unavailable
        var errorDescription: String? { "This system timezone database has no suitable 2026 transition for this example." }
    }
}
#endif
