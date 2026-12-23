import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Paid access transitions")
struct AccessTransitionTests {
    @Test("Capability loss closes active and pending work atomically")
    func restrictionClosesAllWork() {
        let fixture = Fixture()
        let reduction = SessionReducer.reduce(
            fixture.state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 300),
                action: .restrictAccess(reason: .accessRestricted)
            )
        )

        #expect(reduction.result == .applied)
        #expect(reduction.state.activeIntent == nil)
        #expect(reduction.state.pendingRoutineRest == nil)
        #expect(reduction.state.pendingScheduleOccurrence == nil)
        #expect(reduction.state.automation == .suspendedForAccess)
        #expect(
            reduction.state.completedIntents.last?.reason
                == .accessRestricted
        )
        #expect(
            reduction.state.completedRoutineOccurrences.last?.reason
                == .accessRestricted
        )
        #expect(
            reduction.state.completedScheduleOccurrences.last?.reason
                == .accessRestricted
        )
        #expect(
            reduction.state.presenceTransitions.last?.at
                == fixture.date(300)
        )
        #expect(
            reduction.state.presenceTransitions.last?.bucket
                == .unknown
        )
        #expect(
            reduction.state.presenceTransitions.allSatisfy {
                $0.at <= fixture.date(300)
            }
        )
    }

    @Test("Exact trial expiry uses the distinct terminal reason")
    func trialExpiryReasonIsDistinct() {
        let fixture = Fixture()
        let reduction = SessionReducer.reduce(
            fixture.state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 300),
                action: .restrictAccess(reason: .entitlementExpired)
            )
        )

        #expect(
            reduction.state.completedIntents.last?.endedAt
                == fixture.date(300)
        )
        #expect(
            reduction.state.completedIntents.last?.reason
                == .entitlementExpired
        )
    }

    @Test("Restored access never resumes or replays prior work")
    func restorationLeavesAnIndefinitePause() {
        let fixture = Fixture()
        let restricted = SessionReducer.reduce(
            fixture.state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 300),
                action: .restrictAccess(reason: .accessRestricted)
            )
        ).state

        let restored = SessionReducer.reduce(
            restricted,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 301),
                action: .restorePaidAccess
            )
        )

        #expect(restored.result == .applied)
        #expect(restored.state.activeIntent == nil)
        #expect(restored.state.pendingRoutineRest == nil)
        #expect(restored.state.pendingScheduleOccurrence == nil)
        #expect(
            restored.state.automation
                == .paused(until: .indefinitely)
        )
    }

    @Test("Restoration outside suspended access is an idempotent no-op")
    func irrelevantRestorationDoesNotPauseRunningAutomation() {
        let fixture = Fixture()
        var state = fixture.state
        state.activeIntent = nil
        state.pendingRoutineRest = nil
        state.pendingScheduleOccurrence = nil
        let restored = SessionReducer.reduce(
            state,
            command: SessionCommand(
                id: UUID(),
                clock: fixture.reading(at: 10),
                action: .restorePaidAccess
            )
        )

        #expect(restored.result == .applied)
        #expect(restored.state.automation == .running)
    }
}

private extension AccessTransitionTests {
    struct Fixture {
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000009a0"
        )!
        let base = Date(timeIntervalSince1970: 1_900_000_000)
        let workdayID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000009a1"
        )!
        let logicalWorkdayID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000009a5"
        )!
        let routineID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000009a2"
        )!
        let scheduleRuleID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000009a3"
        )!
        var state: SessionState {
            let anchor = IntentClockAnchor(
                wallStartedAt: base,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 0
                ),
                plannedDuration: 600
            )
            let routine = RoutineRestOccurrence(
                id: routineID,
                revision: 0,
                workdayInstanceID: workdayID,
                logicalWorkdayID: logicalWorkdayID,
                cadenceSequence: 1,
                kind: .short,
                plannedDuration: 600,
                scheduledStartAt: base,
                latestStartAt: base.addingTimeInterval(600),
                totalSnoozedDuration: 0,
                totalExtendedDuration: 0
            )
            let schedule = ScheduleOccurrence(
                id: ScheduleOccurrenceID(
                    ruleID: scheduleRuleID,
                    ruleRevision: 0,
                    logicalLocalDate: "2030-03-17"
                ),
                kind: .focus,
                startPolicy: .notify,
                scheduledStartAt: base,
                scheduledEndAt: base.addingTimeInterval(600),
                graceEndsAt: base.addingTimeInterval(300),
                timeZoneIdentifier: "UTC",
                utcOffsetAtStart: 0
            )
            return SessionState(
                activeIntent: Intent(
                    id: UUID(),
                    kind: .timedRest,
                    source: .routine,
                    clockAnchor: anchor,
                    workdayInstanceID: workdayID,
                    routineOccurrenceID: routineID
                ),
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 1,
                routineCadenceSequence: 1,
                routineLogicalWorkdayID: logicalWorkdayID,
                workdayInstances: [
                    WorkdayInstance(
                        id: workdayID,
                        logicalWorkdayID: logicalWorkdayID,
                        ruleID: UUID(),
                        ruleRevision: 0,
                        lineageSegment: 0,
                        localDayKey: "2030-03-17",
                        startAt: base,
                        endAt: base.addingTimeInterval(1_000),
                        timeZoneIdentifier: "UTC",
                        utcOffsetAtStart: 0
                    ),
                ],
                currentWorkdayInstanceID: workdayID,
                pendingRoutineRest: routine,
                activeRoutineRest: routine,
                completedRoutineOccurrences: [],
                pendingScheduleOccurrence: PendingScheduleOccurrence(
                    occurrence: schedule,
                    reason: .awaitingConfirmation,
                    eligibleAt: base,
                    totalSnoozedDuration: 0
                ),
                activeScheduleOccurrence: nil,
                completedScheduleOccurrences: [],
                lastScheduleEvaluationAt: base,
                presenceTransitions: [
                    PresenceTransition(
                        id: UUID(),
                        workdayInstanceID: workdayID,
                        at: base.addingTimeInterval(100),
                        bucket: .activeUse
                    ),
                    PresenceTransition(
                        id: UUID(),
                        workdayInstanceID: workdayID,
                        at: base.addingTimeInterval(320),
                        bucket: .breakScreenVisible
                    ),
                ],
                historyRetentionPolicy: .ninetyDays,
                historyDeletionAt: nil,
                commandResultsByID: [:]
            )
        }

        func date(_ seconds: TimeInterval) -> Date {
            base.addingTimeInterval(seconds)
        }

        func reading(at seconds: TimeInterval) -> ClockReading {
            ClockReading(
                wallTime: date(seconds),
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: seconds
                )
            )
        }
    }
}
