import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

/// History and Today projections fed with a scheduled-breaks day. The
/// planner's own records are an ordinary 9:00–17:00 workday with Focus
/// 9:00–10:30 and Active use, Away and Unknown presence through 11:00.
@Suite("Scheduled-breaks history projections")
struct ScheduledHistoryProjectionTests {
    private let zone = TimeZone(identifier: "America/Vancouver")!

    private func at(_ hour: Int, _ minute: Int = 0, day: Int = 29) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(timeZone: zone, year: 2026, month: 7, day: day,
                                                  hour: hour, minute: minute))!
    }

    private var rules: [WorkdayRule] {
        Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: $0 != .sunday,
                        localStartTime: LocalTime(hour: 9, minute: 0), localEndTime: LocalTime(hour: 17, minute: 0))
        }
    }

    private func legacyState() -> SessionState {
        let workday = WorkdayInstance(id: UUID(), logicalWorkdayID: UUID(), ruleID: UUID(), ruleRevision: 0,
            lineageSegment: 0, localDayKey: "2026-07-29", startAt: at(9), endAt: at(17),
            timeZoneIdentifier: zone.identifier, utcOffsetAtStart: zone.secondsFromGMT(for: at(9)))
        let focus = Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: IntentClockAnchor(wallStartedAt: at(9),
                continuousStartedAt: ContinuousClockReading(scopeID: UUID(), seconds: 0), plannedDuration: 90 * 60),
            workdayInstanceID: workday.id)
        return SessionState(activeIntent: nil, automation: .running,
            completedIntents: [CompletedIntent(intent: focus, endedAt: at(10, 30), reason: .completed)],
            routineCompletedFocusCount: 0, routineCadenceSequence: 0, routineLogicalWorkdayID: workday.logicalWorkdayID,
            workdayInstances: [workday], currentWorkdayInstanceID: workday.id, pendingRoutineRest: nil,
            activeRoutineRest: nil, completedRoutineOccurrences: [],
            presenceTransitions: [
                PresenceTransition(id: UUID(), workdayInstanceID: workday.id, at: at(9), bucket: .activeUse),
                PresenceTransition(id: UUID(), workdayInstanceID: workday.id, at: at(10), bucket: .away),
                PresenceTransition(id: UUID(), workdayInstanceID: workday.id, at: at(10, 30), bucket: .unknown),
            ],
            commandResultsByID: [:])
    }

    private struct Part {
        let kind: M3ActualKind
        let from: (Int, Int)
        let to: (Int, Int)
    }

    private func part(_ kind: M3ActualKind, _ fromHour: Int, _ fromMinute: Int,
                      _ toHour: Int, _ toMinute: Int) -> Part {
        Part(kind: kind, from: (fromHour, fromMinute), to: (toHour, toMinute))
    }

    private func scheduledDay(_ parts: [Part], key: String = "2026-07-29", day: Int = 29,
                              openLast: Bool = false, unreadable: Int = 0) -> M3ScheduledHistoryDay {
        var intervals: [M3ScheduledHistoryInterval] = []
        for (index, part) in parts.enumerated() {
            intervals.append(M3ScheduledHistoryInterval(executionID: UUID(), kind: part.kind,
                start: at(part.from.0, part.from.1, day: day), end: at(part.to.0, part.to.1, day: day),
                isOpen: openLast && index == parts.count - 1, generation: 0))
        }
        return M3ScheduledHistoryDay(dayKey: key, intervals: intervals, workdayStart: at(8, day: day),
                                     workdayEnd: at(18, day: day), unreadableRunCount: unreadable,
                                     omittedOpenIntervalCount: 0)
    }

    // MARK: - History

    @Test("A day scheduled breaks ran shows only its runs' records; a legacy-only day is unchanged")
    func historyPrefersScheduledDay() {
        let now = at(11)
        let legacyOnly = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: now, timeZone: zone)
        let legacyToday = legacyOnly.days.last!
        #expect(legacyToday.insights.count == 1 && legacyToday.scheduledRecord == nil)
        #expect(legacyToday.trackedDuration == 2 * 3600)

        let mixed = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: now, timeZone: zone,
            scheduledDays: [
                "2026-07-29": scheduledDay([part(.focus, 9, 0, 10, 0), part(.rest, 10, 0, 10, 10),
                                            part(.idle, 10, 10, 10, 40), part(.away, 10, 40, 11, 0)]),
                // A day only scheduled breaks ran.
                "2026-07-28": scheduledDay([part(.focus, 9, 0, 9, 50), part(.unavailable, 9, 50, 12, 0)],
                                           key: "2026-07-28", day: 28),
            ])
        let today = mixed.days.last!
        #expect(today.availability == .recorded && today.insights.isEmpty)
        let record = today.scheduledRecord!
        #expect(record.focusDuration == 3600 && record.restDuration == 600)
        #expect(record.idleDuration == 1800 && record.awayDuration == 1200)
        #expect(record.remindersPausedDuration == 0)
        #expect(record.unavailableDuration == 0 && record.unknownDuration == 0 && !record.isIncomplete)
        // Counted once: the planner's 2h of the same morning are not added.
        #expect(today.trackedDuration == 2 * 3600)
        #expect(today.activeUseDuration == 0 && today.plannedFocusActiveDuration == 0)
        let yesterday = mixed.days.first { $0.localDayKey == "2026-07-28" }!
        #expect(yesterday.availability == .recorded)
        #expect(yesterday.scheduledRecord?.unavailableDuration == TimeInterval(130 * 60))
        // Export stays the planner's own records.
        #expect(mixed.exportedWorkdayCount == legacyOnly.exportedWorkdayCount)
    }

    @Test("A scheduled day with nothing readable leaves the planner's records in place, and partial reads are flagged")
    func historyFallsBackWithoutRecords() {
        let unreadable = M3ScheduledHistoryDay(dayKey: "2026-07-29", intervals: [], workdayStart: nil, workdayEnd: nil,
                                               unreadableRunCount: 1, omittedOpenIntervalCount: 0)
        let state = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: at(11), timeZone: zone,
            scheduledDays: ["2026-07-29": unreadable])
        #expect(state.days.last?.insights.count == 1 && state.days.last?.scheduledRecord == nil)

        let partial = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: at(11), timeZone: zone,
            scheduledDays: ["2026-07-29": scheduledDay([part(.focus, 9, 0, 10, 0)], unreadable: 1)])
        #expect(partial.days.last?.scheduledRecord?.isIncomplete == true)
    }

    @Test("A scheduled day whose only record has no evidence is shown as incomplete; a day with no data falls back")
    func historyShowsUnevidencedDay() {
        let unevidenced = M3ScheduledHistoryDay(dayKey: "2026-07-29", intervals: [], workdayStart: nil, workdayEnd: nil,
                                                unreadableRunCount: 0, omittedOpenIntervalCount: 1)
        let state = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: at(11), timeZone: zone,
            scheduledDays: ["2026-07-29": unevidenced])
        let day = state.days.last!
        #expect(day.availability == .recorded && day.insights.isEmpty)
        #expect(day.scheduledRecord?.isIncomplete == true && day.scheduledRecord?.trackedDuration == 0)

        // A run of the day that recorded nothing (or whose records were cleared) changes nothing.
        let empty = M3ScheduledHistoryDay(dayKey: "2026-07-29", intervals: [], workdayStart: nil, workdayEnd: nil,
                                          unreadableRunCount: 0, omittedOpenIntervalCount: 0)
        let none = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: at(11), timeZone: zone,
            scheduledDays: ["2026-07-29": empty])
        #expect(none.days.last?.insights.count == 1 && none.days.last?.scheduledRecord == nil)
    }

    @Test("History's seven day keys match its days")
    func dayKeys() {
        let keys = HistoryPresentationProjector.dayKeys(through: at(11), timeZone: zone)
        let state = HistoryPresentationProjector.project(
            state: legacyState(), workdayRules: rules, through: at(11), timeZone: zone)
        #expect(keys == state.days.map(\.localDayKey))
    }

    // MARK: - Today

    @Test("Today shows scheduled Focus and Rest with correct totals and keeps planner records only outside their time")
    func todayPrefersScheduledTime() throws {
        let now = at(11)
        let reading = ClockReading(wallTime: now, continuousTime: ContinuousClockReading(scopeID: UUID(), seconds: 0))
        let seed = try TodayTimelineSeedFactory.empty(at: now, timeZone: zone)
        // Scheduled breaks started at 9:30; its current Idle is still open.
        let day = scheduledDay([part(.focus, 9, 30, 10, 0), part(.away, 10, 0, 10, 15),
                                part(.rest, 10, 15, 10, 25), part(.idle, 10, 25, 11, 0)], openLast: true)
        let timeline = try TodayTimelineProjector.project(seed: seed, sessionState: legacyState(), at: reading,
                                                          timeZone: zone, scheduledDay: day)
        #expect(timeline.axisStart == at(8) && timeline.axisEnd == at(18))
        #expect(timeline.observationBoundary == now)
        // Planner Focus 9:00–9:30 is kept; its 9:30–10:30 is scheduled breaks' time.
        #expect(timeline.elapsedDuration(for: .plannedFocus) == 3600)
        #expect(timeline.elapsedDuration(for: .plannedRest) == 600)
        let planned = timeline.segments(in: .planned).filter { $0.disposition == .elapsed }
        #expect(planned.map(\.start) == [at(9), at(9, 30), at(10, 15)])
        // Observed: the planner's Active use 9:00–9:30 survives; scheduled time
        // is Away 10:00–10:15 and Unknown otherwise; the elapsed day is covered once.
        #expect(timeline.elapsedDuration(for: .activeUse) == 1800)
        #expect(timeline.elapsedDuration(for: .away) == 900)
        #expect(timeline.elapsedDuration(for: .unknown) == now.timeIntervalSince(at(8)) - 1800 - 900)
        #expect(timeline.elapsedObservedDuration == now.timeIntervalSince(at(8)))
    }

    @Test("The Planned row shows the rest of the day's saved plan, cut to the workday")
    func todayShowsUpcomingPlanBlocks() throws {
        let now = at(11)
        let reading = ClockReading(wallTime: now, continuousTime: ContinuousClockReading(scopeID: UUID(), seconds: 0))
        let seed = try TodayTimelineSeedFactory.empty(at: now, timeZone: zone)
        func block(_ kind: SelectedDayPlanBlockKind, _ start: Int, _ end: Int) -> SelectedDayPlanBlock {
            SelectedDayPlanBlock(id: UUID(), kind: kind, startMinute: start, endMinute: end, note: "")
        }
        // 9:30–10:00 is over, 10:45–11:30 is in progress, 17:50 runs past the workday's end.
        let plan = SelectedDayPlan(date: SelectedDayPlanDate(year: 2026, month: 7, day: 29), revision: 1, blocks: [
            block(.focus, 570, 600), block(.focus, 645, 690), block(.rest, 690, 700), block(.focus, 1070, 1110),
        ])
        let outlook = PanelPlanOutlook.make(today: plan, tomorrow: nil, now: now, timeZone: zone)
        let day = scheduledDay([part(.idle, 9, 0, 10, 45), part(.focus, 10, 45, 11, 0)], openLast: true)
        func project(_ plan: PanelPlanOutlook?) throws -> TodayTimeline {
            try TodayTimelineProjector.project(seed: seed, sessionState: legacyState(), at: reading,
                                               timeZone: zone, scheduledDay: day, plan: plan)
        }

        let timeline = try project(outlook)
        let upcoming = timeline.segments(in: .planned).filter { $0.disposition == .scheduled }
        #expect(upcoming.map(\.start) == [at(11), at(11, 30), at(17, 50)])
        #expect(upcoming.map(\.end) == [at(11, 30), at(11, 40), at(18)])
        #expect(upcoming.map(\.category) == [.plannedFocus, .plannedRest, .plannedFocus])
        // What ran, and its totals, do not change.
        let before = try project(nil)
        #expect(timeline.segments(in: .observed) == before.segments(in: .observed))
        #expect(timeline.segments(in: .planned).filter { $0.disposition == .elapsed }
            == before.segments(in: .planned))
        #expect(timeline.elapsedDuration(for: .plannedFocus) == before.elapsedDuration(for: .plannedFocus))
    }

    @Test("Without scheduled records Today is projected exactly as before")
    func todayUnchangedWithoutRecords() throws {
        let now = at(11)
        let reading = ClockReading(wallTime: now, continuousTime: ContinuousClockReading(scopeID: UUID(), seconds: 0))
        let seed = try TodayTimelineSeedFactory.empty(at: now, timeZone: zone)
        let state = legacyState()
        let empty = M3ScheduledHistoryDay(dayKey: "2026-07-29", intervals: [], workdayStart: nil, workdayEnd: nil,
                                          unreadableRunCount: 0, omittedOpenIntervalCount: 1)
        let before = try TodayTimelineProjector.project(seed: seed, sessionState: state, at: reading, timeZone: zone)
        let after = try TodayTimelineProjector.project(seed: seed, sessionState: state, at: reading, timeZone: zone,
                                                       scheduledDay: empty)
        #expect(before == after)
        #expect(before.elapsedDuration(for: .plannedFocus) == 90 * 60)
    }
}
