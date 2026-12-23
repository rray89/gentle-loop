import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Work-window resolver")
struct WorkWindowResolverTests {
    private let timeZone = TimeZone(
        identifier: "America/Vancouver"
    )!

    @Test("A daytime window is start-inclusive and end-exclusive")
    func daytimeBoundaries() throws {
        let rule = workdayRule(
            weekday: .monday,
            start: LocalTime(hour: 9, minute: 0),
            end: LocalTime(hour: 17, minute: 0)
        )

        let atStart = try date("2026-07-27T09:00:00")
        let beforeEnd = try date("2026-07-27T16:59:59")
        let atEnd = try date("2026-07-27T17:00:00")

        #expect(
            WorkWindowResolver.match(
                at: atStart,
                rules: [rule],
                timeZone: timeZone
            )?.localDayKey == "2026-07-27"
        )
        #expect(
            WorkWindowResolver.match(
                at: beforeEnd,
                rules: [rule],
                timeZone: timeZone
            ) != nil
        )
        #expect(
            WorkWindowResolver.match(
                at: atEnd,
                rules: [rule],
                timeZone: timeZone
            ) == nil
        )
    }

    @Test("An overnight window belongs to the local day on which it begins")
    func overnightLogicalDay() throws {
        let rule = workdayRule(
            weekday: .monday,
            start: LocalTime(hour: 22, minute: 0),
            end: LocalTime(hour: 6, minute: 0)
        )

        let match = WorkWindowResolver.match(
            at: try date("2026-07-28T05:30:00"),
            rules: [rule],
            timeZone: timeZone
        )
        let expectedStart = try date("2026-07-27T22:00:00")
        let expectedEnd = try date("2026-07-28T06:00:00")

        #expect(match?.localDayKey == "2026-07-27")
        #expect(match?.startAt == expectedStart)
        #expect(match?.endAt == expectedEnd)
    }

    @Test("A nonexistent DST-gap start advances to the first valid time")
    func dstGapUsesNextValidTime() throws {
        let rule = workdayRule(
            weekday: .sunday,
            start: LocalTime(hour: 2, minute: 30),
            end: LocalTime(hour: 5, minute: 0)
        )

        let match = WorkWindowResolver.match(
            at: try date("2026-03-08T03:00:00"),
            rules: [rule],
            timeZone: timeZone
        )
        let expectedStart = try date("2026-03-08T03:00:00")
        let expectedEnd = try date("2026-03-08T05:00:00")

        #expect(match?.localDayKey == "2026-03-08")
        #expect(match?.startAt == expectedStart)
        #expect(match?.endAt == expectedEnd)
    }

    @Test("Disabled and malformed rules never open a window")
    func disabledAndMalformedRules() throws {
        let disabled = WorkdayRule(
            id: UUID(),
            revision: 0,
            weekday: .monday,
            enabled: false,
            localStartTime: LocalTime(hour: 9, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )
        let malformed = WorkdayRule(
            id: UUID(),
            revision: 0,
            weekday: .monday,
            enabled: true,
            localStartTime: LocalTime(hour: 25, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )

        #expect(
            WorkWindowResolver.match(
                at: try date("2026-07-27T10:00:00"),
                rules: [disabled, malformed],
                timeZone: timeZone
            ) == nil
        )
    }

    @Test("The next boundary advances across disabled weekend days")
    func nextBoundarySkipsWeekend() throws {
        let rules = [
            workdayRule(
                weekday: .monday,
                start: LocalTime(hour: 9, minute: 0),
                end: LocalTime(hour: 17, minute: 0)
            ),
        ]

        let boundary = WorkWindowResolver.nextBoundary(
            after: try date("2026-07-25T12:00:00"),
            rules: rules,
            timeZone: timeZone
        )

        let expected = try date("2026-07-27T09:00:00")
        #expect(boundary == expected)
    }

    @Test("The next boundary includes an active overnight window's end")
    func nextBoundaryIncludesActiveOvernightEnd() throws {
        let rules = [
            workdayRule(
                weekday: .monday,
                start: LocalTime(hour: 22, minute: 0),
                end: LocalTime(hour: 6, minute: 0)
            ),
        ]

        let boundary = WorkWindowResolver.nextBoundary(
            after: try date("2026-07-28T02:00:00"),
            rules: rules,
            timeZone: timeZone
        )
        let expected = try date("2026-07-28T06:00:00")

        #expect(boundary == expected)
    }

    @Test("Weekly validation catches an overnight overlap on the next day")
    func overnightOverlapIsRejected() {
        let mondayOvernight = workdayRule(
            weekday: .monday,
            start: LocalTime(hour: 22, minute: 0),
            end: LocalTime(hour: 6, minute: 0)
        )
        let tuesday = WorkdayRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000402"
            )!,
            revision: 0,
            weekday: .tuesday,
            enabled: true,
            localStartTime: LocalTime(hour: 5, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )

        #expect(
            throws: WorkdayScheduleValidationError.overlappingRules(
                mondayOvernight.id,
                tuesday.id
            )
        ) {
            try WorkdayScheduleValidator.validate(
                [mondayOvernight, tuesday]
            )
        }
    }

    @Test("The recommended weekday schedule is valid")
    func recommendedScheduleIsValid() {
        #expect(throws: Never.self) {
            try WorkdayScheduleValidator.validate(
                DefaultWorkdaySchedule.rules
            )
        }
    }

    private func workdayRule(
        weekday: Weekday,
        start: LocalTime,
        end: LocalTime
    ) -> WorkdayRule {
        WorkdayRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000401"
            )!,
            revision: 3,
            weekday: weekday,
            enabled: true,
            localStartTime: start,
            localEndTime: end
        )
    }

    private func date(_ localDate: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return try #require(formatter.date(from: localDate))
    }
}
