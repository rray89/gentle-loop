import Foundation
import Testing

@testable import GentleLoopCore

@Suite("History deletion")
struct HistoryDeletionTests {
    @Test("Delete History clears product history and starts a fresh lineage")
    func deletionStartsFreshLineage() throws {
        let fixture = Fixture()
        let commandID = UUID()
        let newWorkdayID = UUID()
        let newLogicalID = UUID()

        let reduction = SessionReducer.reduce(
            fixture.state,
            command: SessionCommand(
                id: commandID,
                clock: fixture.reading(at: 12 * 60),
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: WorkWindowMatch(
                        instance: fixture.workday
                    ),
                    newWorkdayInstanceID: newWorkdayID,
                    newLogicalWorkdayID: newLogicalID
                ))
            )
        )

        #expect(reduction.result == .applied)
        #expect(reduction.state.activeIntent == nil)
        #expect(reduction.state.completedIntents.isEmpty)
        #expect(reduction.state.completedRoutineOccurrences.isEmpty)
        #expect(reduction.state.completedScheduleOccurrences.isEmpty)
        #expect(reduction.state.presenceTransitions.isEmpty)
        #expect(reduction.state.pendingRoutineRest == nil)
        #expect(reduction.state.activeRoutineRest == nil)
        #expect(reduction.state.pendingScheduleOccurrence == nil)
        #expect(reduction.state.activeScheduleOccurrence == nil)
        #expect(reduction.state.routineCompletedFocusCount == 0)
        #expect(reduction.state.routineCadenceSequence == 0)
        #expect(
            reduction.state.automation
                == .paused(until: .indefinitely)
        )
        #expect(
            reduction.state.historyDeletionAt
                == fixture.date(minute: 12 * 60)
        )
        #expect(
            reduction.state.commandResultsByID[commandID] == .applied
        )
        for (priorID, priorResult) in fixture.state.commandResultsByID {
            #expect(
                reduction.state.commandResultsByID[priorID]
                    == priorResult
            )
        }

        let fresh = try #require(reduction.state.workdayInstances.first)
        #expect(reduction.state.workdayInstances.count == 1)
        #expect(fresh.id == newWorkdayID)
        #expect(fresh.logicalWorkdayID == newLogicalID)
        #expect(fresh.startAt == fixture.date(minute: 12 * 60))
        #expect(fresh.endAt == fixture.workday.endAt)
        #expect(fresh.localDayKey == fixture.workday.localDayKey)
        #expect(
            reduction.state.currentWorkdayInstanceID == newWorkdayID
        )
        #expect(reduction.state.routineLogicalWorkdayID == newLogicalID)

        let resumed = SessionReducer.reduce(
            reduction.state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 12 * 60 + 1),
                action: .resumeAutomation
            )
        )
        #expect(resumed.state.historyDeletionAt == nil)
    }

    @Test("Delete History outside work hours leaves no synthetic workday")
    func deletionOutsideWindowLeavesNoWorkday() {
        let fixture = Fixture()
        let reduction = SessionReducer.reduce(
            fixture.state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 18 * 60),
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: nil,
                    newWorkdayInstanceID: UUID(),
                    newLogicalWorkdayID: UUID()
                ))
            )
        )

        #expect(reduction.result == .applied)
        #expect(reduction.state.workdayInstances.isEmpty)
        #expect(reduction.state.currentWorkdayInstanceID == nil)
        #expect(reduction.state.routineLogicalWorkdayID == nil)
    }

    @Test("Delete History rejects a stale work-window context")
    func staleContextIsRejected() {
        let fixture = Fixture()
        let reduction = SessionReducer.reduce(
            fixture.state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 18 * 60),
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: WorkWindowMatch(
                        instance: fixture.workday
                    ),
                    newWorkdayInstanceID: UUID(),
                    newLogicalWorkdayID: UUID()
                ))
            )
        )

        #expect(
            reduction.result == .rejected(.invalidHistoryDeletionContext)
        )
        #expect(reduction.state.workdayInstances == fixture.state.workdayInstances)
        #expect(!reduction.state.completedIntents.isEmpty)
    }

    @Test("Retention removes expired linked history and preserves preference")
    func retentionPrunesExpiredHistory() {
        let fixture = Fixture()
        var state = fixture.state
        state.activeIntent = nil
        let oldWorkday = state.workdayInstances[0]
        let retainedWorkday = WorkdayInstance(
            id: UUID(),
            logicalWorkdayID: UUID(),
            ruleID: UUID(),
            ruleRevision: 0,
            lineageSegment: 0,
            localDayKey: "2026-10-26",
            startAt: fixture.date(minute: 89 * 24 * 60),
            endAt: fixture.date(minute: 89 * 24 * 60 + 8 * 60),
            timeZoneIdentifier: oldWorkday.timeZoneIdentifier,
            utcOffsetAtStart: oldWorkday.utcOffsetAtStart
        )
        state.workdayInstances.append(retainedWorkday)
        state.currentWorkdayInstanceID = retainedWorkday.id
        state.routineLogicalWorkdayID = retainedWorkday.logicalWorkdayID
        state.presenceTransitions.append(PresenceTransition(
            id: UUID(),
            workdayInstanceID: retainedWorkday.id,
            at: retainedWorkday.startAt,
            bucket: .activeUse
        ))

        let now = fixture.date(minute: 100 * 24 * 60)
        HistoryRetentionPruner.prune(
            &state,
            policy: .ninetyDays,
            through: now
        )

        #expect(state.historyRetentionPolicy == .ninetyDays)
        #expect(state.workdayInstances.map(\.id) == [retainedWorkday.id])
        #expect(
            state.presenceTransitions.map(\.workdayInstanceID)
                == [retainedWorkday.id]
        )
        #expect(state.completedIntents.isEmpty)
    }

    @Test("Retention keeps the ninetieth local day across spring DST")
    func retentionUsesLocalCalendarDays() throws {
        let timeZone = try #require(
            TimeZone(identifier: "America/Vancouver")
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        func date(
            _ month: Int,
            _ day: Int,
            _ hour: Int
        ) throws -> Date {
            try #require(calendar.date(from: DateComponents(
                timeZone: timeZone,
                year: 2026,
                month: month,
                day: day,
                hour: hour
            )))
        }
        func workday(
            month: Int,
            day: Int
        ) throws -> WorkdayInstance {
            WorkdayInstance(
                id: UUID(),
                logicalWorkdayID: UUID(),
                ruleID: UUID(),
                ruleRevision: 0,
                lineageSegment: 0,
                localDayKey: String(
                    format: "2026-%02d-%02d",
                    month,
                    day
                ),
                startAt: try date(month, day, 9),
                endAt: try date(month, day, 10),
                timeZoneIdentifier: timeZone.identifier,
                utcOffsetAtStart: timeZone.secondsFromGMT(
                    for: try date(month, day, 9)
                )
            )
        }
        let expired = try workday(month: 3, day: 2)
        let boundaryDay = try workday(month: 3, day: 3)
        var state = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: nil,
            workdayInstances: [expired, boundaryDay],
            currentWorkdayInstanceID: nil,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            commandResultsByID: [:]
        )

        HistoryRetentionPruner.prune(
            &state,
            policy: .ninetyDays,
            through: try date(6, 1, 12)
        )

        #expect(state.workdayInstances.map(\.id) == [boundaryDay.id])
    }
}

private struct Fixture {
    let scopeID = UUID()
    let base = Date(timeIntervalSince1970: 1_753_776_000)
    let workday: WorkdayInstance
    let state: SessionState

    init() {
        let workdayID = UUID()
        let logicalID = UUID()
        workday = WorkdayInstance(
            id: workdayID,
            logicalWorkdayID: logicalID,
            ruleID: UUID(),
            ruleRevision: 1,
            lineageSegment: 2,
            localDayKey: "2026-07-29",
            startAt: base.addingTimeInterval(9 * 60 * 60),
            endAt: base.addingTimeInterval(17 * 60 * 60),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
        let completed = Intent(
            id: UUID(),
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt:
                    base.addingTimeInterval(9 * 60 * 60),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 9 * 60 * 60
                ),
                plannedDuration: 30 * 60
            ),
            workdayInstanceID: workdayID
        )
        let active = Intent(
            id: UUID(),
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt:
                    base.addingTimeInterval(11 * 60 * 60),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 11 * 60 * 60
                ),
                plannedDuration: 2 * 60 * 60
            ),
            workdayInstanceID: workdayID
        )
        state = SessionState(
            activeIntent: active,
            automation: .running,
            completedIntents: [
                CompletedIntent(
                    intent: completed,
                    endedAt:
                        base.addingTimeInterval(9 * 60 * 60 + 30 * 60),
                    reason: .completed
                ),
            ],
            routineCompletedFocusCount: 1,
            routineCadenceSequence: 2,
            routineLogicalWorkdayID: logicalID,
            workdayInstances: [workday],
            currentWorkdayInstanceID: workdayID,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            presenceTransitions: [
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: workdayID,
                    at: workday.startAt,
                    bucket: .activeUse
                ),
            ],
            commandResultsByID: [UUID(): .applied]
        )
    }

    func date(minute: Int) -> Date {
        base.addingTimeInterval(TimeInterval(minute * 60))
    }

    func reading(at minute: Int) -> ClockReading {
        ClockReading(
            wallTime: date(minute: minute),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: TimeInterval(minute * 60)
            )
        )
    }
}
