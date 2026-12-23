import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Insights presentation")
struct InsightsPresentationTests {
    @Test("Seven days distinguish recorded, unrecorded, and disabled windows")
    func sevenDayAvailabilityIsHonest() throws {
        let fixture = try Fixture()
        let state = fixture.state()

        let viewState = HistoryPresentationProjector.project(
            state: state,
            workdayRules: fixture.rules,
            through: fixture.now,
            timeZone: fixture.timeZone
        )

        #expect(viewState.days.count == 7)
        #expect(viewState.days.last?.localDayKey == "2026-07-29")
        #expect(viewState.days.last?.availability == .recorded)
        #expect(
            viewState.days.first(where: {
                $0.localDayKey == "2026-07-28"
            })?.availability == .noRecordedData
        )
        #expect(
            viewState.days.first(where: {
                $0.localDayKey == "2026-07-26"
            })?.availability == .noWorkWindow
        )
    }

    @Test("Presentation totals keep base buckets and overlays separate")
    func totalsRemainSeparate() throws {
        let fixture = try Fixture()
        let viewState = HistoryPresentationProjector.project(
            state: fixture.state(),
            workdayRules: fixture.rules,
            through: fixture.now,
            timeZone: fixture.timeZone
        )
        let today = try #require(viewState.days.last)

        #expect(today.activeUseDuration == 60 * 60)
        #expect(today.awayDuration == 30 * 60)
        #expect(today.unknownDuration == 30 * 60)
        #expect(today.trackedDuration == 2 * 60 * 60)
        #expect(today.plannedFocusActiveDuration == 60 * 60)
        #expect(today.plannedFocusAwayDuration == 30 * 60)
        #expect(today.plannedFocusActiveDuration <= today.trackedDuration)
        #expect(viewState.exportedWorkdayCount == 1)
        #expect(
            HistoryCSVExporter.render(
                HistoryAggregator.summarize(
                    fixture.state(),
                    through: fixture.now
                )
            ).contains("planned_focus_active_seconds")
        )
    }

    @Test("An overnight instance remains on its starting local date")
    func overnightUsesStartingDate() throws {
        let fixture = try Fixture(overnight: true)
        let viewState = HistoryPresentationProjector.project(
            state: fixture.state(),
            workdayRules: fixture.rules,
            through: fixture.now,
            timeZone: fixture.timeZone
        )

        let recorded = try #require(
            viewState.days.first(where: {
                $0.availability == .recorded
            })
        )
        #expect(recorded.localDayKey == "2026-07-28")
        #expect(recorded.insights.first?.localDayKey == "2026-07-28")
    }

    @Test("Daily median uses every completed focus interval")
    func dailyMedianUsesEveryFocusInterval() throws {
        let fixture = try Fixture()
        let first = WorkdayInstance(
            id: UUID(),
            logicalWorkdayID: UUID(),
            ruleID: fixture.workday.ruleID,
            ruleRevision: fixture.workday.ruleRevision,
            lineageSegment: 0,
            localDayKey: fixture.workday.localDayKey,
            startAt: fixture.workday.startAt,
            endAt: fixture.workday.startAt.addingTimeInterval(2 * 60 * 60),
            timeZoneIdentifier: fixture.workday.timeZoneIdentifier,
            utcOffsetAtStart: fixture.workday.utcOffsetAtStart
        )
        let second = WorkdayInstance(
            id: UUID(),
            logicalWorkdayID: first.logicalWorkdayID,
            ruleID: first.ruleID,
            ruleRevision: first.ruleRevision,
            lineageSegment: 1,
            localDayKey: first.localDayKey,
            startAt: first.endAt,
            endAt: fixture.workday.endAt,
            timeZoneIdentifier: first.timeZoneIdentifier,
            utcOffsetAtStart: first.utcOffsetAtStart
        )
        var state = fixture.state()
        state.workdayInstances = [first, second]
        state.currentWorkdayInstanceID = second.id
        state.routineLogicalWorkdayID = first.logicalWorkdayID
        state.presenceTransitions = []
        state.completedIntents = [
            completedFocus(in: first, offset: 0, duration: 10 * 60),
            completedFocus(in: first, offset: 20 * 60, duration: 20 * 60),
            completedFocus(in: second, offset: 0, duration: 100 * 60),
        ]

        let viewState = HistoryPresentationProjector.project(
            state: state,
            workdayRules: fixture.rules,
            through: fixture.now.addingTimeInterval(2 * 60 * 60),
            timeZone: fixture.timeZone
        )

        let median = try #require(
            viewState.days.last?.medianFocusIntervalDuration
        )
        #expect(median == TimeInterval(20 * 60))
        #expect(
            viewState.medianFocusIntervalDuration
                == TimeInterval(20 * 60)
        )
    }

    private func completedFocus(
        in workday: WorkdayInstance,
        offset: TimeInterval,
        duration: TimeInterval
    ) -> CompletedIntent {
        let start = workday.startAt.addingTimeInterval(offset)
        return CompletedIntent(
            intent: Intent(
                id: UUID(),
                kind: .focus,
                source: .manual,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: start,
                    continuousStartedAt: ContinuousClockReading(
                        scopeID: UUID(),
                        seconds: 0
                    ),
                    plannedDuration: duration
                ),
                workdayInstanceID: workday.id
            ),
            endedAt: start.addingTimeInterval(duration),
            reason: .completed
        )
    }
}

private struct Fixture {
    let timeZone: TimeZone
    let now: Date
    let workday: WorkdayInstance
    let rules: [WorkdayRule]
    private let calendar: Calendar

    init(overnight: Bool = false) throws {
        timeZone = try #require(
            TimeZone(identifier: "America/Vancouver")
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        now = try #require(calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: 2026,
            month: 7,
            day: 29,
            hour: overnight ? 2 : 11
        )))
        let start = try #require(calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: 2026,
            month: 7,
            day: overnight ? 28 : 29,
            hour: overnight ? 22 : 9
        )))
        let end = try #require(calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: 2026,
            month: 7,
            day: 29,
            hour: overnight ? 6 : 17
        )))
        workday = WorkdayInstance(
            id: UUID(),
            logicalWorkdayID: UUID(),
            ruleID: UUID(),
            ruleRevision: 0,
            lineageSegment: 0,
            localDayKey: overnight ? "2026-07-28" : "2026-07-29",
            startAt: start,
            endAt: end,
            timeZoneIdentifier: timeZone.identifier,
            utcOffsetAtStart: timeZone.secondsFromGMT(for: start)
        )
        rules = Weekday.allCases.map { weekday in
            WorkdayRule(
                id: UUID(),
                revision: 0,
                weekday: weekday,
                enabled: weekday != .sunday,
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 17, minute: 0)
            )
        }
    }

    func state() -> SessionState {
        let focusStart = workday.startAt
        let focusEnd = focusStart.addingTimeInterval(90 * 60)
        let intent = Intent(
            id: UUID(),
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: focusStart,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: UUID(),
                    seconds: 0
                ),
                plannedDuration: focusEnd.timeIntervalSince(focusStart)
            ),
            workdayInstanceID: workday.id
        )
        return SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [
                CompletedIntent(
                    intent: intent,
                    endedAt: focusEnd,
                    reason: .completed
                ),
            ],
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: workday.logicalWorkdayID,
            workdayInstances: [workday],
            currentWorkdayInstanceID: workday.id,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            presenceTransitions: [
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: workday.id,
                    at: workday.startAt,
                    bucket: .activeUse
                ),
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: workday.id,
                    at: workday.startAt.addingTimeInterval(60 * 60),
                    bucket: .away
                ),
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: workday.id,
                    at: workday.startAt.addingTimeInterval(90 * 60),
                    bucket: .unknown
                ),
            ],
            commandResultsByID: [:]
        )
    }
}
