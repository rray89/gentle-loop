import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Recurring schedule models")
struct ScheduleModelsTests {
    private let timeZone = TimeZone(
        identifier: "America/Vancouver"
    )!
    private let ruleID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000701"
    )!

    @Test("A floating-local rule produces a stable occurrence identity")
    func stableOccurrenceIdentity() throws {
        let rule = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 15),
            duration: 30 * 60,
            grace: 10 * 60
        )
        let now = try date("2026-07-27T10:20:00")

        let first = ScheduleRecurrenceResolver.relevantOccurrences(
            at: now,
            rules: [rule],
            timeZone: timeZone
        )
        let second = ScheduleRecurrenceResolver.relevantOccurrences(
            at: now.addingTimeInterval(60),
            rules: [rule],
            timeZone: timeZone
        )
        let expectedStart = try date("2026-07-27T10:15:00")
        let expectedEnd = try date("2026-07-27T10:45:00")
        let expectedGraceEnd = try date("2026-07-27T10:25:00")

        let occurrence = try #require(first.first)
        #expect(first.count == 1)
        #expect(second.first?.id == occurrence.id)
        #expect(occurrence.id == ScheduleOccurrenceID(
            ruleID: ruleID,
            ruleRevision: 4,
            logicalLocalDate: "2026-07-27"
        ))
        #expect(occurrence.scheduledStartAt == expectedStart)
        #expect(occurrence.scheduledEndAt == expectedEnd)
        #expect(occurrence.graceEndsAt == expectedGraceEnd)
    }

    @Test("A nonexistent DST-gap start advances to the next valid time")
    func dstGapAdvances() throws {
        let rule = scheduleRule(
            weekdays: [.sunday],
            start: LocalTime(hour: 2, minute: 30),
            duration: 30 * 60
        )

        let occurrence = try #require(
            ScheduleRecurrenceResolver.relevantOccurrences(
                at: try date("2026-03-08T03:05:00"),
                rules: [rule],
                timeZone: timeZone
            ).first
        )
        let expectedStart = try date("2026-03-08T03:00:00")
        let expectedEnd = try date("2026-03-08T03:30:00")

        #expect(occurrence.scheduledStartAt == expectedStart)
        #expect(occurrence.scheduledEndAt == expectedEnd)
    }

    @Test("A repeated DST-fold time produces only its first occurrence")
    func dstFoldUsesFirstOccurrence() throws {
        let rule = scheduleRule(
            weekdays: [.sunday],
            start: LocalTime(hour: 1, minute: 30),
            duration: 30 * 60,
            grace: 30 * 60
        )

        let occurrences = ScheduleRecurrenceResolver.relevantOccurrences(
            at: try absoluteDate("2026-11-01T08:45:00Z"),
            rules: [rule],
            timeZone: timeZone
        )
        let expectedStart = try absoluteDate("2026-11-01T08:30:00Z")

        #expect(occurrences.count == 1)
        #expect(occurrences.first?.scheduledStartAt == expectedStart)
    }

    @Test(
        "Crossing the date line cannot repeat one logical occurrence"
    )
    func dateLineKeepsOneLogicalOccurrenceIdentity() throws {
        let kiritimati = try #require(
            TimeZone(identifier: "Pacific/Kiritimati")
        )
        let honolulu = try #require(
            TimeZone(identifier: "Pacific/Honolulu")
        )
        let monday = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60
        )

        let first = try #require(
            ScheduleRecurrenceResolver.relevantOccurrences(
                at: try absoluteDate("2026-07-26T20:05:00Z"),
                rules: [monday],
                timeZone: kiritimati
            ).first
        )
        let repeatedLocalDate = try #require(
            ScheduleRecurrenceResolver.relevantOccurrences(
                at: try absoluteDate("2026-07-27T20:05:00Z"),
                rules: [monday],
                timeZone: honolulu
            ).first
        )
        let firstExpectedStart = try absoluteDate(
            "2026-07-26T20:00:00Z"
        )
        let repeatedExpectedStart = try absoluteDate(
            "2026-07-27T20:00:00Z"
        )

        #expect(first.id == repeatedLocalDate.id)
        #expect(first.id.logicalLocalDate == "2026-07-27")
        #expect(first.scheduledStartAt == firstExpectedStart)
        #expect(
            repeatedLocalDate.scheduledStartAt == repeatedExpectedStart
        )
    }

    @Test("A logical date skipped at the date line is never backfilled")
    func dateLineSkippedDateIsNotBackfilled() throws {
        let honolulu = try #require(
            TimeZone(identifier: "Pacific/Honolulu")
        )
        let kiritimati = try #require(
            TimeZone(identifier: "Pacific/Kiritimati")
        )
        let tuesday = scheduleRule(
            weekdays: [.tuesday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60
        )
        let beforeCrossing = try absoluteDate(
            "2026-07-28T09:30:00Z"
        )
        let afterCrossing = try absoluteDate(
            "2026-07-28T21:00:00Z"
        )
        let plannedBeforeCrossing = try #require(
            ScheduleRecurrenceResolver.upcomingOccurrences(
                after: beforeCrossing,
                through: beforeCrossing.addingTimeInterval(24 * 60 * 60),
                rules: [tuesday],
                timeZone: honolulu
            ).first
        )

        let afterSkippingTuesday =
            ScheduleRecurrenceResolver.relevantOccurrences(
                at: afterCrossing,
                rules: [tuesday],
                timeZone: kiritimati
            )

        #expect(plannedBeforeCrossing.id.logicalLocalDate == "2026-07-28")
        #expect(afterSkippingTuesday.isEmpty)
        #expect(
            !afterSkippingTuesday.contains {
                $0.id == plannedBeforeCrossing.id
            }
        )
    }

    @Test("Zero and thirty minutes are the exact grace boundaries")
    func gracePeriodBoundariesAreInclusiveConfiguration() throws {
        let zero = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60,
            grace: 0
        )
        let maximum = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 11, minute: 0),
            duration: 30 * 60,
            grace: 30 * 60
        )
        let belowMinimum = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 12, minute: 0),
            duration: 30 * 60,
            grace: -1
        )
        let aboveMaximum = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 13, minute: 0),
            duration: 30 * 60,
            grace: 30 * 60 + 1
        )

        #expect(zero.isValid)
        #expect(maximum.isValid)
        #expect(!belowMinimum.isValid)
        #expect(!aboveMaximum.isValid)

        let projected =
            ScheduleRecurrenceResolver.upcomingOccurrences(
                after: try date("2026-07-27T09:59:00"),
                through: try date("2026-07-27T12:00:00"),
                rules: [zero, maximum],
                timeZone: timeZone
            )

        #expect(projected.count == 2)
        #expect(
            projected[0].graceEndsAt
                == projected[0].scheduledStartAt
        )
        #expect(
            projected[1].graceEndsAt
                == projected[1].scheduledStartAt
                    .addingTimeInterval(30 * 60)
        )
    }

    @Test("A relaunch does not backfill an expired prior local day")
    func priorDayIsNotBackfilled() throws {
        let monday = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60
        )

        let occurrences = ScheduleRecurrenceResolver.relevantOccurrences(
            at: try date("2026-07-28T12:00:00"),
            rules: [monday],
            timeZone: timeZone
        )

        #expect(occurrences.isEmpty)
    }

    @Test("The next boundary includes start, end, and grace expiry")
    func nextBoundary() throws {
        let rule = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60,
            grace: 10 * 60
        )
        let expectedStart = try date("2026-07-27T10:00:00")
        let expectedGraceEnd = try date("2026-07-27T10:10:00")
        let expectedEnd = try date("2026-07-27T10:30:00")

        #expect(
            ScheduleRecurrenceResolver.nextBoundary(
                after: try date("2026-07-27T09:00:00"),
                rules: [rule],
                timeZone: timeZone
            ) == expectedStart
        )
        #expect(
            ScheduleRecurrenceResolver.nextBoundary(
                after: try date("2026-07-27T10:05:00"),
                rules: [rule],
                timeZone: timeZone
            ) == expectedGraceEnd
        )
        #expect(
            ScheduleRecurrenceResolver.nextBoundary(
                after: try date("2026-07-27T10:10:00"),
                rules: [rule],
                timeZone: timeZone
            ) == expectedEnd
        )
    }

    @Test("Weekly validation rejects overlapping schedule occurrences")
    func overlappingRulesAreRejected() {
        let first = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 60 * 60
        )
        let second = ScheduleRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000702"
            )!,
            revision: 0,
            kind: .rest,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 30),
            duration: 30 * 60,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 10 * 60,
            timeZoneMode: .floatingLocal
        )

        #expect(
            throws: ScheduleValidationError.overlappingRules(
                first.id,
                second.id
            )
        ) {
            try ScheduleValidator.validate(
                [first, second],
                within: weekdayWorkdays
            )
        }
    }

    @Test("A schedule must remain wholly inside a work window")
    func outsideWorkWindowIsRejected() {
        let rule = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 16, minute: 45),
            duration: 30 * 60
        )

        #expect(
            throws: ScheduleValidationError.outsideWorkWindow(
                rule.id,
                .monday
            )
        ) {
            try ScheduleValidator.validate(
                [rule],
                within: weekdayWorkdays
            )
        }
    }

    @Test("An after-midnight occurrence can belong to an overnight work window")
    func overnightWorkWindowContainsOccurrence() {
        let sundayOvernight = WorkdayRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000703"
            )!,
            revision: 0,
            weekday: .sunday,
            enabled: true,
            localStartTime: LocalTime(hour: 22, minute: 0),
            localEndTime: LocalTime(hour: 6, minute: 0)
        )
        let mondayRest = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 1, minute: 0),
            duration: 30 * 60
        )

        #expect(throws: Never.self) {
            try ScheduleValidator.validate(
                [mondayRest],
                within: [sundayOvernight]
            )
        }
    }

    @Test("Grace periods outside zero through thirty minutes are invalid")
    func invalidGracePeriodIsRejected() {
        let rule = scheduleRule(
            weekdays: [.monday],
            start: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60,
            grace: 31 * 60
        )

        #expect(
            throws: ScheduleValidationError.invalidRule(rule.id)
        ) {
            try ScheduleValidator.validate(
                [rule],
                within: weekdayWorkdays
            )
        }
    }

    private var weekdayWorkdays: [WorkdayRule] {
        [
            WorkdayRule(
                id: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000704"
                )!,
                revision: 0,
                weekday: .monday,
                enabled: true,
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 17, minute: 0)
            ),
        ]
    }

    private func scheduleRule(
        weekdays: [Weekday],
        start: LocalTime,
        duration: TimeInterval,
        grace: TimeInterval = 10 * 60
    ) -> ScheduleRule {
        ScheduleRule(
            id: ruleID,
            revision: 4,
            kind: .focus,
            weekdays: weekdays,
            localStartTime: start,
            duration: duration,
            enabled: true,
            startPolicy: .autoStart,
            gracePeriod: grace,
            timeZoneMode: .floatingLocal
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

    private func absoluteDate(_ value: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        return try #require(formatter.date(from: value))
    }
}
