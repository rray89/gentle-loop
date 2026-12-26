import Foundation
import GentleLoopCore

/// An explicit reporting day. A nil Workday means this day is not tracked;
/// it never means "look up today's mutable configuration".
struct M3TodayTimelineDay: Equatable, Sendable {
    let dateKey: String
    let timeZoneIdentifier: String
    let start: Date
    let end: Date
    let workday: M3WorkdaySnapshot?

    init(dateKey: String, timeZoneIdentifier: String, workday: M3WorkdaySnapshot?) throws {
        guard let date = SelectedDayPlanDate(iso8601Date: dateKey),
              let zone = TimeZone(identifier: timeZoneIdentifier) else {
            throw M3TodayTimelineError.invalidDay
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let instant = calendar.date(from: DateComponents(
            timeZone: zone, year: date.year, month: date.month, day: date.day, hour: 12
        )), let range = calendar.dateInterval(of: .day, for: instant),
              calendar.component(.year, from: instant) == date.year,
              calendar.component(.month, from: instant) == date.month,
              calendar.component(.day, from: instant) == date.day else {
            throw M3TodayTimelineError.invalidDay
        }
        if let workday {
            guard workday.localDayKey == dateKey,
                  workday.timeZoneIdentifier == timeZoneIdentifier,
                  workday.ruleRevision >= 0,
                  workday.startsAt >= range.start, workday.endsAt <= range.end,
                  workday.startsAt < workday.endsAt else {
                throw M3TodayTimelineError.inconsistentWorkday
            }
        }
        self.dateKey = dateKey
        self.timeZoneIdentifier = timeZoneIdentifier
        start = range.start
        end = range.end
        self.workday = workday
    }
}

enum M3TodayTimelineError: Error, Equatable, LocalizedError {
    case invalidDay, inconsistentWorkday, missingWorkday, invalidSnapshot
    case futureActual, incompleteCoverage, invalidEvidence

    var errorDescription: String? {
        switch self {
        case .invalidDay: "The reporting date or anchor time zone is unavailable."
        case .inconsistentWorkday: "The recorded Workday does not match this reporting day."
        case .missingWorkday: "A recorded interval has no reliable Workday snapshot."
        case .invalidSnapshot: "The recorded intervals cannot form a consistent timeline."
        case .futureActual: "The snapshot contains execution facts after the selected time."
        case .incompleteCoverage: "Part of this Workday has no recorded execution evidence."
        case .invalidEvidence: "The recorded explanation could not be read reliably."
        }
    }
}

enum M3TodayTimelineLane: String, Equatable, Sendable { case planned, actual }

enum M3TodayTimelineSource: Equatable, Sendable {
    case planned(M3PlannedOccurrence)
    case actual(M3ActualInterval)
}

/// Keeps the original record, including its evidence and unclipped timestamps.
/// Geometry uses start/end; identity never depends on the presentation clock.
struct M3TodayTimelineSegment: Equatable, Sendable, Identifiable {
    let id: String
    let lane: M3TodayTimelineLane
    let kind: M3ActualKind
    let start: Date
    let end: Date
    let source: M3TodayTimelineSource
    let explanation: String

    /// False when it starts and ends within one second of the clock, such as
    /// the moment between a crash and the next launch: it would be listed with
    /// the same start and end time.
    var spansDisplayedTime: Bool {
        start.timeIntervalSinceReferenceDate.rounded(.down) != end.timeIntervalSinceReferenceDate.rounded(.down)
    }

    var recordID: UUID {
        switch source {
        case let .planned(value): value.occurrenceID
        case let .actual(value): value.executionID
        }
    }
    var occurrenceID: UUID? {
        switch source {
        case let .planned(value): value.occurrenceID
        case let .actual(value): value.plannedOccurrenceID
        }
    }
    var sourceStart: Date {
        switch source {
        case let .planned(value): value.startsAt
        case let .actual(value): value.startedAt
        }
    }
    var sourceEnd: Date? {
        switch source {
        case let .planned(value): value.endsAt
        case let .actual(value): value.endedAt
        }
    }
}

struct M3TodayTimelineOpenInterval: Equatable, Sendable {
    let interval: M3ActualInterval
    let lowerBound: Date
    let upperBound: Date
    let explanation: String

    func segment(at now: Date) -> M3TodayTimelineSegment? {
        let end = min(now, upperBound)
        guard end > lowerBound,
              ![M3ActualKind.focus, .rest].contains(interval.kind)
                || end.timeIntervalSince(interval.startedAt) >= 5 else { return nil }
        return M3TodayTimelineSegment(
            id: "actual-\(interval.executionID)", lane: .actual, kind: interval.kind,
            start: lowerBound, end: end, source: .actual(interval), explanation: explanation
        )
    }
}

enum M3TodayTimelinePresentationIssue: Equatable, Sendable {
    case clockBeforeSnapshot, awaitingTransition

    var message: String {
        switch self {
        case .clockBeforeSnapshot:
            "This snapshot was recorded after the selected time. Load an earlier snapshot to inspect it."
        case .awaitingTransition:
            "Waiting for a recorded transition at the end of this Workday. The open record has not been closed."
        }
    }
}

struct M3TodayTimelinePresentation: Equatable, Sendable {
    let now: Date
    let openSegment: M3TodayTimelineSegment?
    let issue: M3TodayTimelinePresentationIssue?
    let hidesShortOpenExecution: Bool
}

/// Prepared only on data events. A visible tick calls presentation(at:), an
/// O(1) operation which neither reads a repository nor reprojects closed facts.
struct M3TodayTimelineProjection: Equatable, Sendable {
    let day: M3TodayTimelineDay
    let observedAt: Date
    let planned: [M3TodayTimelineSegment]
    let completedActual: [M3TodayTimelineSegment]
    let openActual: M3TodayTimelineOpenInterval?
    let hiddenExecutionCount: Int

    var axisStart: Date { max(day.start, day.workday?.startsAt.addingTimeInterval(-1800) ?? day.start) }
    var axisEnd: Date { min(day.end, day.workday?.endsAt.addingTimeInterval(1800) ?? day.end) }

    func presentation(at now: Date) -> M3TodayTimelinePresentation {
        guard now.timeIntervalSinceReferenceDate.isFinite, now >= observedAt else {
            return .init(now: observedAt, openSegment: nil, issue: .clockBeforeSnapshot,
                         hidesShortOpenExecution: false)
        }
        let visible = openActual?.segment(at: now)
        return .init(
            now: now, openSegment: visible,
            issue: openActual.map { now >= $0.upperBound ? .awaitingTransition : nil } ?? nil,
            hidesShortOpenExecution: openActual.map {
                [.focus, .rest].contains($0.interval.kind) && visible == nil
                    && now > $0.interval.startedAt
            } ?? false
        )
    }
}
