import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Session command conformance")
struct SessionCommandConformanceTests {
    private let scopeID = UUID(
        uuidString: "00000000-0000-0000-0000-000000001800"
    )!
    private let workdayInstanceID = UUID(
        uuidString: "00000000-0000-0000-0000-000000001801"
    )!
    private let logicalWorkdayID = UUID(
        uuidString: "00000000-0000-0000-0000-000000001802"
    )!
    private let ruleID = UUID(
        uuidString: "00000000-0000-0000-0000-000000001803"
    )!

    @Test("Every command kind has an applied golden fixture")
    func everyCommandKindHasValidCoverage() {
        let fixtures = validFixtures()

        #expect(
            Set(fixtures.map(\.action.commandKind))
                == Set(SessionCommandKind.allCases)
        )

        for (index, fixture) in fixtures.enumerated() {
            let result = SessionReducer.reduce(
                fixture.state,
                command: command(
                    index: index,
                    reading: reading,
                    action: fixture.action
                )
            )

            #expect(result.result == .applied)
            #expect(result.disposition == .executed)
        }
    }

    @Test("Every command kind has a deterministic invalid fixture")
    func everyCommandKindHasInvalidCoverage() {
        let fixtures = invalidFixtures()

        #expect(
            Set(fixtures.map(\.action.commandKind))
                == Set(SessionCommandKind.allCases)
        )

        for (index, fixture) in fixtures.enumerated() {
            let command = command(
                index: 50 + index,
                reading: fixture.reading,
                action: fixture.action
            )
            let result = SessionReducer.reduce(
                fixture.state,
                command: command
            )
            var expectedState = fixture.state
            expectedState.commandResultsByID[command.id] = .rejected(
                fixture.expectedRejection
            )

            #expect(
                result.result == .rejected(fixture.expectedRejection)
            )
            #expect(result.state == expectedState)
            #expect(result.disposition == .executed)
        }
    }

    @Test("Every applied command replays its durable idempotent result")
    func everyCommandKindReplays() {
        for (index, fixture) in validFixtures().enumerated() {
            let originalCommand = command(
                index: index,
                reading: reading,
                action: fixture.action
            )
            let first = SessionReducer.reduce(
                fixture.state,
                command: originalCommand
            )
            let replay = SessionReducer.reduce(
                first.state,
                command: originalCommand
            )

            #expect(first.result == .applied)
            #expect(replay.result == first.result)
            #expect(replay.state == first.state)
            #expect(replay.disposition == .replayed)
        }
    }

    @Test("Every rejected command replays its durable result")
    func everyRejectedCommandKindReplays() {
        for (index, fixture) in invalidFixtures().enumerated() {
            let originalCommand = command(
                index: 150 + index,
                reading: fixture.reading,
                action: fixture.action
            )
            let first = SessionReducer.reduce(
                fixture.state,
                command: originalCommand
            )
            let replay = SessionReducer.reduce(
                first.state,
                command: originalCommand
            )

            #expect(
                first.result == .rejected(fixture.expectedRejection)
            )
            #expect(replay.result == first.result)
            #expect(replay.state == first.state)
            #expect(replay.disposition == .replayed)
        }
    }

    @Test(
        "Recovery rejects malformed observations with only pending work"
    )
    func pendingRecoveryObservationMustBeValid() {
        let invalidObservation = ClockReading(
            wallTime: Date(timeIntervalSinceReferenceDate: .nan),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: .nan
            )
        )
        let fixtures: [InvalidCommandFixture] = [
            InvalidCommandFixture(
                state: pendingScheduleState(),
                reading: reading,
                action: .reconcileClockDiscontinuity(
                    lastTrustedObservation: invalidObservation
                ),
                expectedRejection: .invalidTrustedObservation
            ),
            InvalidCommandFixture(
                state: pendingRoutineState(),
                reading: reading,
                action: .reconcileClockDiscontinuity(
                    lastTrustedObservation: invalidObservation
                ),
                expectedRejection: .invalidTrustedObservation
            ),
            InvalidCommandFixture(
                state: pendingScheduleState(),
                reading: reading,
                action: .reconcileUncleanRelaunch(
                    UncleanRelaunchContext(
                        lastDurableObservation: invalidObservation,
                        greatestTrustedWallTime: reading.wallTime
                    )
                ),
                expectedRejection: .invalidRecoveryContext
            ),
            InvalidCommandFixture(
                state: pendingRoutineState(),
                reading: reading,
                action: .reconcileUncleanRelaunch(
                    UncleanRelaunchContext(
                        lastDurableObservation: invalidObservation,
                        greatestTrustedWallTime: reading.wallTime
                    )
                ),
                expectedRejection: .invalidRecoveryContext
            ),
        ]

        for (index, fixture) in fixtures.enumerated() {
            let command = command(
                index: 200 + index,
                reading: fixture.reading,
                action: fixture.action
            )
            let result = SessionReducer.reduce(
                fixture.state,
                command: command
            )
            var expectedState = fixture.state
            expectedState.commandResultsByID[command.id] = .rejected(
                fixture.expectedRejection
            )

            #expect(
                result.result == .rejected(fixture.expectedRejection)
            )
            #expect(result.state == expectedState)
        }
    }

    @Test("Same-timestamp command pairs keep required priority")
    func sameTimestampPriorityPairs() {
        let routineAction = SessionAction.reconcileRoutine(
            routineContext(nextIntentID: id(40))
        )
        let scheduleAction = SessionAction.reconcileSchedule(
            scheduleContext(nextIntentID: id(41))
        )
        let manualAction = SessionAction.startManualIntent(
            id: id(42),
            kind: .focus,
            duration: 600
        )

        let routineThenSchedule = reducePair(
            first: routineAction,
            second: scheduleAction
        )
        let scheduleThenRoutine = reducePair(
            first: scheduleAction,
            second: routineAction
        )
        #expect(
            routineThenSchedule.activeIntent?.source == .schedule
        )
        #expect(
            scheduleThenRoutine.activeIntent?.source == .schedule
        )

        let manualThenSchedule = reducePair(
            first: manualAction,
            second: scheduleAction
        )
        let scheduleThenManual = reducePair(
            first: scheduleAction,
            second: manualAction
        )
        #expect(manualThenSchedule.activeIntent?.source == .manual)
        #expect(scheduleThenManual.activeIntent?.source == .manual)

        let manualThenRoutine = reducePair(
            first: manualAction,
            second: routineAction
        )
        let routineThenManual = reducePair(
            first: routineAction,
            second: manualAction
        )
        #expect(manualThenRoutine.activeIntent?.source == .manual)
        #expect(routineThenManual.activeIntent?.source == .manual)

        let restrictionAction = SessionAction.restrictAccess(
            reason: .accessRestricted
        )
        let manualThenRestriction = reducePair(
            first: manualAction,
            second: restrictionAction
        )
        let restrictionThenManual = reducePair(
            first: restrictionAction,
            second: manualAction
        )
        #expect(manualThenRestriction.activeIntent == nil)
        #expect(restrictionThenManual.activeIntent == nil)
        #expect(
            manualThenRestriction.automation == .suspendedForAccess
        )
        #expect(
            restrictionThenManual.automation == .suspendedForAccess
        )

        let restricted = SessionReducer.reduce(
            emptyState(),
            command: command(
                index: 92,
                reading: reading,
                action: restrictionAction
            )
        )
        let blockedManual = SessionReducer.reduce(
            restricted.state,
            command: command(
                index: 93,
                reading: reading,
                action: manualAction
            )
        )
        #expect(blockedManual.result == .rejected(.accessSuspended))
        #expect(blockedManual.state.activeIntent == nil)
    }

    private var reading: ClockReading {
        ClockReading(
            wallTime: Date(timeIntervalSince1970: 10_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 100
            )
        )
    }

    private func validFixtures() -> [CommandFixture] {
        var suspended = emptyState()
        suspended.automation = .suspendedForAccess

        var suppression = emptyState()
        suppression.protectionSuppression =
            ProtectionSuppressionRecord(
                source: .routine,
                confidence: .blocked,
                suppressedAt: reading.wallTime
            )

        return [
            CommandFixture(
                state: emptyState(),
                action: .pauseReminders(until: .indefinitely)
            ),
            CommandFixture(
                state: emptyState(),
                action: .resumeAutomation
            ),
            CommandFixture(
                state: emptyState(),
                action: .restrictAccess(reason: .accessRestricted)
            ),
            CommandFixture(
                state: emptyState(),
                action: .quarantineForOnboarding
            ),
            CommandFixture(
                state: suspended,
                action: .restorePaidAccess
            ),
            CommandFixture(
                state: emptyState(),
                action: .startManualIntent(
                    id: id(1),
                    kind: .focus,
                    duration: 600
                )
            ),
            CommandFixture(
                state: activeManualIntent(kind: .focus),
                action: .endCurrentIntent
            ),
            CommandFixture(
                state: activeManualIntent(
                    kind: .focus,
                    duration: 60
                ),
                action: .reconcileDeadline(presence: .active)
            ),
            CommandFixture(
                state: emptyState(),
                action: .reconcileSchedule(
                    scheduleContext(nextIntentID: id(2))
                )
            ),
            CommandFixture(
                state: pendingScheduleState(),
                action: .beginPendingScheduleOccurrence(
                    presence: .active,
                    nextIntentID: id(3)
                )
            ),
            CommandFixture(
                state: pendingScheduleState(),
                action: .snoozePendingScheduleOccurrence(by: 60)
            ),
            CommandFixture(
                state: pendingScheduleState(),
                action: .skipPendingScheduleOccurrence
            ),
            CommandFixture(
                state: pendingScheduleState(),
                action: .retirePendingScheduleOccurrence
            ),
            CommandFixture(
                state: emptyState(),
                action: .reconcileRoutine(
                    routineContext(nextIntentID: id(4))
                )
            ),
            CommandFixture(
                state: pendingRoutineState(),
                action: .skipPendingRoutineRest(
                    routineContext(nextIntentID: id(5))
                )
            ),
            CommandFixture(
                state: pendingRoutineState(),
                action: .snoozePendingRoutineRest(by: 60)
            ),
            CommandFixture(
                state: pendingRoutineState(),
                action: .beginPendingRoutineRest(
                    routineContext(nextIntentID: id(6))
                )
            ),
            CommandFixture(
                state: activeManualIntent(kind: .timedRest),
                action: .extendCurrentRest(by: 60, hardEnd: nil)
            ),
            CommandFixture(
                state: activeRoutineRestState(),
                action: .endCurrentRoutineRest(
                    routineContext(nextIntentID: id(7))
                )
            ),
            CommandFixture(
                state: activeWorkdayState(),
                action: .stopForToday
            ),
            CommandFixture(
                state: emptyState(),
                action: .setHistoryRetention(.thirtyDays)
            ),
            CommandFixture(
                state: suppression,
                action: .dismissProtectionSuppression
            ),
            CommandFixture(
                state: emptyState(),
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: nil,
                    newWorkdayInstanceID: id(8),
                    newLogicalWorkdayID: id(9)
                ))
            ),
            CommandFixture(
                state: emptyState(),
                action: .reconcileClockDiscontinuity(
                    lastTrustedObservation: reading
                )
            ),
            CommandFixture(
                state: emptyState(),
                action: .reconcileUncleanRelaunch(
                    UncleanRelaunchContext(
                        lastDurableObservation: reading,
                        greatestTrustedWallTime: reading.wallTime
                    )
                )
            ),
        ]
    }

    private func invalidFixtures() -> [InvalidCommandFixture] {
        let invalidClock = ClockReading(
            wallTime: Date(timeIntervalSinceReferenceDate: .nan),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 100
            )
        )
        let foreignScopeClock = ClockReading(
            wallTime: reading.wallTime,
            continuousTime: ContinuousClockReading(
                scopeID: id(300),
                seconds: 100
            )
        )
        let invalidObservation = ClockReading(
            wallTime: reading.wallTime.addingTimeInterval(-200),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: -100
            )
        )

        return [
            invalidClockFixture(
                .pauseReminders(until: .indefinitely),
                reading: invalidClock
            ),
            invalidClockFixture(
                .resumeAutomation,
                reading: invalidClock
            ),
            invalidClockFixture(
                .restrictAccess(reason: .accessRestricted),
                reading: invalidClock
            ),
            invalidClockFixture(
                .quarantineForOnboarding,
                reading: invalidClock
            ),
            invalidClockFixture(
                .restorePaidAccess,
                reading: invalidClock
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .startManualIntent(
                    id: id(310),
                    kind: .focus,
                    duration: 0
                ),
                expectedRejection: .invalidDuration
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .endCurrentIntent,
                expectedRejection: .noActiveIntent
            ),
            InvalidCommandFixture(
                state: activeManualIntent(kind: .focus),
                reading: foreignScopeClock,
                action: .reconcileDeadline(presence: .active),
                expectedRejection: .continuousClockScopeMismatch
            ),
            InvalidCommandFixture(
                state: stateContainingCompletedIntent(id: id(311)),
                reading: reading,
                action: .reconcileSchedule(
                    scheduleContext(nextIntentID: id(311))
                ),
                expectedRejection: .duplicateIntentID
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .beginPendingScheduleOccurrence(
                    presence: .active,
                    nextIntentID: id(312)
                ),
                expectedRejection: .noPendingScheduleOccurrence
            ),
            InvalidCommandFixture(
                state: pendingScheduleState(),
                reading: reading,
                action: .snoozePendingScheduleOccurrence(by: 0),
                expectedRejection: .invalidDuration
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .skipPendingScheduleOccurrence,
                expectedRejection: .noPendingScheduleOccurrence
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .retirePendingScheduleOccurrence,
                expectedRejection: .noPendingScheduleOccurrence
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .reconcileRoutine(
                    invalidRoutineContext(nextIntentID: id(313))
                ),
                expectedRejection: .invalidRoutineContext
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .skipPendingRoutineRest(
                    routineContext(nextIntentID: id(314))
                ),
                expectedRejection: .noPendingRoutineRest
            ),
            InvalidCommandFixture(
                state: pendingRoutineState(),
                reading: reading,
                action: .snoozePendingRoutineRest(by: 0),
                expectedRejection: .invalidDuration
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .beginPendingRoutineRest(
                    routineContext(nextIntentID: id(315))
                ),
                expectedRejection: .invalidRoutineContext
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .extendCurrentRest(by: 60, hardEnd: nil),
                expectedRejection: .invalidRoutineRest
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .endCurrentRoutineRest(
                    routineContext(nextIntentID: id(316))
                ),
                expectedRejection: .invalidRoutineRest
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .stopForToday,
                expectedRejection: .invalidRoutineContext
            ),
            invalidClockFixture(
                .setHistoryRetention(.thirtyDays),
                reading: invalidClock
            ),
            invalidClockFixture(
                .dismissProtectionSuppression,
                reading: invalidClock
            ),
            InvalidCommandFixture(
                state: emptyState(),
                reading: reading,
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: futureWorkWindow,
                    newWorkdayInstanceID: id(317),
                    newLogicalWorkdayID: id(318)
                )),
                expectedRejection: .invalidHistoryDeletionContext
            ),
            InvalidCommandFixture(
                state: activeManualIntent(kind: .focus),
                reading: reading,
                action: .reconcileClockDiscontinuity(
                    lastTrustedObservation: invalidObservation
                ),
                expectedRejection: .invalidTrustedObservation
            ),
            InvalidCommandFixture(
                state: activeManualIntent(kind: .focus),
                reading: reading,
                action: .reconcileUncleanRelaunch(
                    UncleanRelaunchContext(
                        lastDurableObservation: invalidObservation,
                        greatestTrustedWallTime: reading.wallTime
                    )
                ),
                expectedRejection: .invalidRecoveryContext
            ),
        ]
    }

    private func invalidClockFixture(
        _ action: SessionAction,
        reading: ClockReading
    ) -> InvalidCommandFixture {
        InvalidCommandFixture(
            state: emptyState(),
            reading: reading,
            action: action,
            expectedRejection: .invalidClockReading
        )
    }

    private func reducePair(
        first: SessionAction,
        second: SessionAction
    ) -> SessionState {
        let firstResult = SessionReducer.reduce(
            emptyState(),
            command: command(
                index: 90,
                reading: reading,
                action: first
            )
        )
        return SessionReducer.reduce(
            firstResult.state,
            command: command(
                index: 91,
                reading: reading,
                action: second
            )
        ).state
    }

    private func scheduleContext(
        nextIntentID: UUID
    ) -> ScheduleReconciliationContext {
        ScheduleReconciliationContext(
            occurrences: [scheduleOccurrence],
            presence: .active,
            protection: .clear,
            nextIntentID: nextIntentID
        )
    }

    private var scheduleOccurrence: ScheduleOccurrence {
        ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: ruleID,
                ruleRevision: 1,
                logicalLocalDate: "2026-07-27"
            ),
            kind: .focus,
            startPolicy: .autoStart,
            scheduledStartAt: reading.wallTime,
            scheduledEndAt: reading.wallTime.addingTimeInterval(600),
            graceEndsAt: reading.wallTime.addingTimeInterval(300),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
    }

    private func pendingScheduleState() -> SessionState {
        var state = emptyState()
        state.pendingScheduleOccurrence = PendingScheduleOccurrence(
            occurrence: scheduleOccurrence,
            reason: .awaitingConfirmation,
            eligibleAt: reading.wallTime
        )
        return state
    }

    private func routineContext(
        nextIntentID: UUID
    ) -> RoutineReconciliationContext {
        RoutineReconciliationContext(
            workWindow: workWindow,
            cadence: RoutineCadence(
                focusDuration: 600,
                shortRestDuration: 300,
                longRestDuration: 600,
                longRestAfterFocusCount: 3,
                headsUpDuration: 30
            ),
            presence: .active,
            protection: .clear,
            ids: RoutineCommandIDs(
                workdayInstanceID: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                nextIntentID: nextIntentID,
                nextOccurrenceID: id(10)
            )
        )
    }

    private func invalidRoutineContext(
        nextIntentID: UUID
    ) -> RoutineReconciliationContext {
        RoutineReconciliationContext(
            workWindow: workWindow,
            cadence: RoutineCadence(
                focusDuration: 0,
                shortRestDuration: 300,
                longRestDuration: 600,
                longRestAfterFocusCount: 3,
                headsUpDuration: 30
            ),
            presence: .active,
            protection: .clear,
            ids: RoutineCommandIDs(
                workdayInstanceID: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                nextIntentID: nextIntentID,
                nextOccurrenceID: id(319)
            )
        )
    }

    private var workWindow: WorkWindowMatch {
        WorkWindowMatch(
            ruleID: id(11),
            ruleRevision: 1,
            localDayKey: "2026-07-27",
            startAt: Date(timeIntervalSince1970: 9_000),
            endAt: Date(timeIntervalSince1970: 20_000),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
    }

    private var futureWorkWindow: WorkWindowMatch {
        WorkWindowMatch(
            ruleID: id(320),
            ruleRevision: 1,
            localDayKey: "2026-07-28",
            startAt: reading.wallTime.addingTimeInterval(600),
            endAt: reading.wallTime.addingTimeInterval(3_600),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
    }

    private func activeWorkdayState() -> SessionState {
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: workWindow
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineLogicalWorkdayID = logicalWorkdayID
        return state
    }

    private var routineOccurrence: RoutineRestOccurrence {
        RoutineRestOccurrence(
            id: id(12),
            revision: 0,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: 1,
            kind: .short,
            plannedDuration: 300,
            scheduledStartAt: reading.wallTime,
            latestStartAt: reading.wallTime.addingTimeInterval(300),
            totalSnoozedDuration: 0,
            totalExtendedDuration: 0
        )
    }

    private func pendingRoutineState() -> SessionState {
        var state = activeWorkdayState()
        state.pendingRoutineRest = routineOccurrence
        return state
    }

    private func activeRoutineRestState() -> SessionState {
        var state = activeWorkdayState()
        state.activeRoutineRest = routineOccurrence
        state.activeIntent = Intent(
            id: id(13),
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime.addingTimeInterval(-60),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 40
                ),
                plannedDuration: 300
            ),
            workdayInstanceID: workdayInstanceID,
            routineOccurrenceID: routineOccurrence.id
        )
        return state
    }

    private func activeManualIntent(
        kind: IntentKind,
        duration: TimeInterval = 600
    ) -> SessionState {
        var state = emptyState()
        state.activeIntent = Intent(
            id: id(14),
            kind: kind,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime.addingTimeInterval(-100),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 0
                ),
                plannedDuration: duration
            )
        )
        return state
    }

    private func stateContainingCompletedIntent(
        id intentID: UUID
    ) -> SessionState {
        var state = emptyState()
        let intent = Intent(
            id: intentID,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime.addingTimeInterval(-600),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 0
                ),
                plannedDuration: 600
            )
        )
        state.completedIntents = [
            CompletedIntent(
                intent: intent,
                endedAt: reading.wallTime,
                reason: .completed
            ),
        ]
        return state
    }

    private func emptyState() -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
    }

    private func command(
        index: Int,
        reading: ClockReading,
        action: SessionAction
    ) -> SessionCommand {
        SessionCommand(
            id: id(100 + index),
            clock: reading,
            action: action
        )
    }

    private func id(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "00000000-0000-0000-0000-%012d",
                1_800 + value
            )
        )!
    }
}

private struct CommandFixture {
    let state: SessionState
    let action: SessionAction
}

private struct InvalidCommandFixture {
    let state: SessionState
    let reading: ClockReading
    let action: SessionAction
    let expectedRejection: SessionRejectionReason
}

private enum SessionCommandKind: CaseIterable {
    case pauseReminders
    case resumeAutomation
    case restrictAccess
    case quarantineForOnboarding
    case restorePaidAccess
    case startManualIntent
    case endCurrentIntent
    case reconcileDeadline
    case reconcileSchedule
    case beginPendingScheduleOccurrence
    case snoozePendingScheduleOccurrence
    case skipPendingScheduleOccurrence
    case retirePendingScheduleOccurrence
    case reconcileRoutine
    case skipPendingRoutineRest
    case snoozePendingRoutineRest
    case beginPendingRoutineRest
    case extendCurrentRest
    case endCurrentRoutineRest
    case stopForToday
    case setHistoryRetention
    case dismissProtectionSuppression
    case deleteHistory
    case reconcileClockDiscontinuity
    case reconcileUncleanRelaunch
}

private extension SessionAction {
    var commandKind: SessionCommandKind {
        switch self {
        case .pauseReminders:
            .pauseReminders
        case .resumeAutomation:
            .resumeAutomation
        case .restrictAccess:
            .restrictAccess
        case .quarantineForOnboarding:
            .quarantineForOnboarding
        case .restorePaidAccess:
            .restorePaidAccess
        case .startManualIntent:
            .startManualIntent
        case .endCurrentIntent:
            .endCurrentIntent
        case .reconcileDeadline:
            .reconcileDeadline
        case .reconcileSchedule:
            .reconcileSchedule
        case .beginPendingScheduleOccurrence:
            .beginPendingScheduleOccurrence
        case .snoozePendingScheduleOccurrence:
            .snoozePendingScheduleOccurrence
        case .skipPendingScheduleOccurrence:
            .skipPendingScheduleOccurrence
        case .retirePendingScheduleOccurrence:
            .retirePendingScheduleOccurrence
        case .reconcileRoutine:
            .reconcileRoutine
        case .skipPendingRoutineRest:
            .skipPendingRoutineRest
        case .snoozePendingRoutineRest:
            .snoozePendingRoutineRest
        case .beginPendingRoutineRest:
            .beginPendingRoutineRest
        case .extendCurrentRest:
            .extendCurrentRest
        case .endCurrentRoutineRest:
            .endCurrentRoutineRest
        case .stopForToday:
            .stopForToday
        case .setHistoryRetention:
            .setHistoryRetention
        case .dismissProtectionSuppression:
            .dismissProtectionSuppression
        case .deleteHistory:
            .deleteHistory
        case .reconcileClockDiscontinuity:
            .reconcileClockDiscontinuity
        case .reconcileUncleanRelaunch:
            .reconcileUncleanRelaunch
        }
    }
}
