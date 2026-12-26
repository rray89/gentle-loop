import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Session reducer")
struct SessionReducerTests {
    @Test("Ending a reanchored intent records all elapsed time across relaunch")
    func endingReanchoredIntentPreservesElapsedHistory() {
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000000a0"
        )!
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-0000000000a1"
            )!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 20
                ),
                plannedDuration: 3_000,
                elapsedDurationBeforeContinuousAnchor: 400
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-0000000000a2"
                )!,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 99_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 30
                    )
                ),
                action: .endCurrentIntent
            )
        )

        #expect(
            result.state.completedIntents.last?.endedAt
                == Date(timeIntervalSince1970: 10_410)
        )
    }

    @Test("Authoritative remaining time ignores wall-clock edits in one continuous-clock scope")
    func authoritativeRemainingTimeIgnoresWallClockEdits() {
        let clockScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000090")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000091")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 1_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: clockScopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let unchangedWall = ClockReading(
            wallTime: Date(timeIntervalSince1970: 1_200),
            continuousTime: ContinuousClockReading(
                scopeID: clockScopeID,
                seconds: 300
            )
        )
        let editedWall = ClockReading(
            wallTime: Date(timeIntervalSince1970: 80_000),
            continuousTime: ContinuousClockReading(
                scopeID: clockScopeID,
                seconds: 300
            )
        )

        #expect(intent.authoritativeRemainingDuration(at: unchangedWall) == 400)
        #expect(intent.authoritativeRemainingDuration(at: editedWall) == 400)
    }

    @Test("An exact active deadline closes once as completed")
    func exactActiveDeadlineClosesOnce() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000092")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000093")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 500
                ),
                plannedDuration: 3_000
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )
        let command = SessionCommand(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000094")!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 99_000),
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 3_500
                )
            ),
            action: .reconcileDeadline(presence: .active)
        )

        let first = SessionReducer.reduce(initial, command: command)
        let replay = SessionReducer.reduce(first.state, command: command)

        #expect(first.result == .applied)
        #expect(first.disposition == .executed)
        #expect(first.state.activeIntent == nil)
        #expect(first.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 13_000),
                reason: .completed
            ),
        ])
        #expect(first.state.routineCompletedFocusCount == 2)
        #expect(
            first.state.commandResultsByID
                == [command.id: .applied]
        )
        #expect(replay.result == .applied)
        #expect(replay.disposition == .replayed)
        #expect(replay.state == first.state)
    }

    @Test("A late away deadline after sleep closes at the planned end")
    func lateAwayDeadlineAfterSleepClosesAtPlannedEnd() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000041")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000042")!,
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 70_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 4_000
                ),
                plannedDuration: 600
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )
        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000043")!,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 70_001),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 4_900
                    )
                ),
                action: .reconcileDeadline(presence: .away)
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent == nil)
        #expect(result.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 70_600),
                reason: .elapsedWhileAway
            ),
        ])
        #expect(result.state.routineCompletedFocusCount == 2)
    }

    @Test("A wall-clock jump cannot finish an intent before its continuous deadline")
    func wallClockJumpCannotFinishIntentEarly() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000044")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000045")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 72_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 5_000
                ),
                plannedDuration: 600
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000046")!
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 172_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 5_599
                    )
                ),
                action: .reconcileDeadline(presence: .active)
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent == intent)
        #expect(result.state.completedIntents.isEmpty)
        #expect(result.state.routineCompletedFocusCount == 0)
        #expect(result.state.commandResultsByID == [commandID: .applied])
    }

    @Test("An unclean relaunch closes at the last durable observation without completion credit")
    func uncleanRelaunchUsesLastDurableObservation() {
        let priorScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000095")!
        let newScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000096")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000097")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 20_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: priorScopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )
        let command = SessionCommand(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000098")!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 24_000),
                continuousTime: ContinuousClockReading(
                    scopeID: newScopeID,
                    seconds: 20
                )
            ),
            action: .reconcileUncleanRelaunch(
                UncleanRelaunchContext(
                    lastDurableObservation: ClockReading(
                        wallTime: Date(timeIntervalSince1970: 20_240),
                        continuousTime: ContinuousClockReading(
                            scopeID: priorScopeID,
                            seconds: 340
                        )
                    ),
                    greatestTrustedWallTime: Date(timeIntervalSince1970: 20_240)
                )
            )
        )

        let first = SessionReducer.reduce(initial, command: command)
        let replay = SessionReducer.reduce(first.state, command: command)

        #expect(first.result == .applied)
        #expect(first.state.activeIntent == nil)
        #expect(first.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 20_240),
                reason: .uncleanExit
            ),
        ])
        #expect(first.state.routineCompletedFocusCount == 2)
        #expect(replay.result == .applied)
        #expect(replay.disposition == .replayed)
        #expect(replay.state == first.state)
    }

    @Test("Recovery records nothing for an intent last seen at its own start")
    func recoveryDropsAnIntentNeverSeenRunning() {
        let start = ClockReading(
            wallTime: Date(timeIntervalSince1970: 20_000),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(uuidString: "00000000-0000-0000-0000-000000000601")!,
                seconds: 100
            )
        )
        let launch = ClockReading(
            wallTime: Date(timeIntervalSince1970: 20_030),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(uuidString: "00000000-0000-0000-0000-000000000602")!,
                seconds: 5
            )
        )
        let started = SessionReducer.reduce(
            SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            command: SessionCommand(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000603")!,
                clock: start,
                action: .startManualIntent(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000604")!,
                    kind: .focus,
                    duration: 600
                )
            )
        )
        #expect(started.state.activeIntent != nil)

        for action in [
            SessionAction.reconcileUncleanRelaunch(UncleanRelaunchContext(
                lastDurableObservation: start,
                greatestTrustedWallTime: start.wallTime
            )),
            .reconcileClockDiscontinuity(lastTrustedObservation: start),
        ] {
            let result = SessionReducer.reduce(
                started.state,
                command: SessionCommand(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000605")!,
                    clock: launch,
                    action: action
                )
            )

            #expect(result.result == .applied)
            #expect(result.state.activeIntent == nil)
            #expect(result.state.completedIntents.isEmpty)
        }
    }

    @Test("A relaunch below the trusted wall high-water closes as a clock discontinuity")
    func relaunchAfterWallRollbackClosesAsDiscontinuity() {
        let priorScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000047")!
        let newScopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000048")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000049")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 80_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: priorScopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000050")!,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 79_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: newScopeID,
                        seconds: 20
                    )
                ),
                action: .reconcileUncleanRelaunch(
                    UncleanRelaunchContext(
                        lastDurableObservation: ClockReading(
                            wallTime: Date(timeIntervalSince1970: 80_240),
                            continuousTime: ContinuousClockReading(
                                scopeID: priorScopeID,
                                seconds: 340
                            )
                        ),
                        greatestTrustedWallTime: Date(
                            timeIntervalSince1970: 80_240
                        )
                    )
                )
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent == nil)
        #expect(result.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 80_240),
                reason: .clockDiscontinuity
            ),
        ])
        #expect(result.state.routineCompletedFocusCount == 1)
    }

    @Test("Relaunch recovery rejects a durable observation from another clock scope")
    func relaunchRejectsMismatchedDurableClockScope() {
        let activeScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000035"
        )!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000036")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 82_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: activeScopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000037")!
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 83_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString: "00000000-0000-0000-0000-000000000038"
                        )!,
                        seconds: 20
                    )
                ),
                action: .reconcileUncleanRelaunch(
                    UncleanRelaunchContext(
                        lastDurableObservation: ClockReading(
                            wallTime: Date(timeIntervalSince1970: 82_240),
                            continuousTime: ContinuousClockReading(
                                scopeID: UUID(
                                    uuidString:
                                        "00000000-0000-0000-0000-000000000039"
                                )!,
                                seconds: 340
                            )
                        ),
                        greatestTrustedWallTime: Date(
                            timeIntervalSince1970: 82_240
                        )
                    )
                )
            )
        )

        #expect(result.result == .rejected(.invalidRecoveryContext))
        #expect(result.state.activeIntent == intent)
        #expect(result.state.completedIntents.isEmpty)
        #expect(
            result.state.commandResultsByID
                == [commandID: .rejected(.invalidRecoveryContext)]
        )
    }

    @Test("A forward wall jump closes at the last trusted observation")
    func forwardWallJumpClosesAtLastTrustedObservation() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000031")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000032")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 100_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let command = SessionCommand(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000033")!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 200_000),
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 301
                )
            ),
            action: .reconcileClockDiscontinuity(
                lastTrustedObservation: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 100_200),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 300
                    )
                )
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )

        let first = SessionReducer.reduce(initial, command: command)
        let replay = SessionReducer.reduce(first.state, command: command)

        #expect(first.result == .applied)
        #expect(first.disposition == .executed)
        #expect(first.state.activeIntent == nil)
        #expect(first.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 100_200),
                reason: .clockDiscontinuity
            ),
        ])
        #expect(replay.result == .applied)
        #expect(replay.disposition == .replayed)
        #expect(replay.state == first.state)
    }

    @Test("A rollback with a reset clock scope closes at the prior trusted observation")
    func rollbackWithNewClockScopeClosesAtTrustedObservation() {
        let priorScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000025"
        )!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000026")!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 110_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: priorScopeID,
                    seconds: 1_000
                ),
                plannedDuration: 600
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000027")!
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 109_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString: "00000000-0000-0000-0000-000000000028"
                        )!,
                        seconds: 5
                    )
                ),
                action: .reconcileClockDiscontinuity(
                    lastTrustedObservation: ClockReading(
                        wallTime: Date(timeIntervalSince1970: 110_240),
                        continuousTime: ContinuousClockReading(
                            scopeID: priorScopeID,
                            seconds: 1_240
                        )
                    )
                )
            )
        )

        #expect(result.result == .applied)
        #expect(result.disposition == .executed)
        #expect(result.state.activeIntent == nil)
        #expect(result.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 110_240),
                reason: .clockDiscontinuity
            ),
        ])
        #expect(
            result.state.commandResultsByID
                == [commandID: .applied]
        )
    }

    @Test("Clock discontinuity rejects untrusted closure observations")
    func clockDiscontinuityRejectsInvalidTrustedObservations() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000019")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000020")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 120_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 500
                ),
                plannedDuration: 600
            )
        )
        let cases: [(UUID, ClockReading)] = [
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000021")!,
                ClockReading(
                    wallTime: Date(timeIntervalSince1970: 120_100),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString: "00000000-0000-0000-0000-000000000022"
                        )!,
                        seconds: 600
                    )
                )
            ),
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000023")!,
                ClockReading(
                    wallTime: Date(timeIntervalSince1970: 120_100),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: .nan
                    )
                )
            ),
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000024")!,
                ClockReading(
                    wallTime: Date(timeIntervalSince1970: 120_100),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 499
                    )
                )
            ),
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000017")!,
                ClockReading(
                    wallTime: Date(timeIntervalSinceReferenceDate: .nan),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 600
                    )
                )
            ),
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000018")!,
                ClockReading(
                    wallTime: Date(timeIntervalSince1970: 119_999),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 600
                    )
                )
            ),
        ]
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        for (commandID, observation) in cases {
            let result = SessionReducer.reduce(
                initial,
                command: SessionCommand(
                    id: commandID,
                    clock: ClockReading(
                        wallTime: Date(timeIntervalSince1970: 130_000),
                        continuousTime: ContinuousClockReading(
                            scopeID: UUID(
                                uuidString:
                                    "00000000-0000-0000-0000-000000000016"
                            )!,
                            seconds: 10
                        )
                    ),
                    action: .reconcileClockDiscontinuity(
                        lastTrustedObservation: observation
                    )
                )
            )

            #expect(
                result.result == .rejected(.invalidTrustedObservation)
            )
            #expect(result.disposition == .executed)
            #expect(result.state.activeIntent == intent)
            #expect(result.state.completedIntents.isEmpty)
            #expect(
                result.state.commandResultsByID
                    == [
                        commandID: .rejected(
                            .invalidTrustedObservation
                        ),
                    ]
            )
        }
    }

    @Test("Clock discontinuity with no active intent is an applied no-op")
    func clockDiscontinuityWithoutActiveIntentIsNoOp() {
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000015")!
        let initial = SessionState(
            activeIntent: nil,
            automation: .paused(until: .indefinitely),
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 90_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString: "00000000-0000-0000-0000-000000000014"
                        )!,
                        seconds: 1
                    )
                ),
                action: .reconcileClockDiscontinuity(
                    lastTrustedObservation: ClockReading(
                        wallTime: Date(timeIntervalSinceReferenceDate: .nan),
                        continuousTime: ContinuousClockReading(
                            scopeID: UUID(
                                uuidString:
                                    "00000000-0000-0000-0000-000000000013"
                            )!,
                            seconds: .nan
                        )
                    )
                )
            )
        )

        #expect(result.result == .applied)
        #expect(result.disposition == .executed)
        #expect(result.state.activeIntent == nil)
        #expect(result.state.automation == .paused(until: .indefinitely))
        #expect(result.state.completedIntents.isEmpty)
        #expect(result.state.routineCompletedFocusCount == 2)
        #expect(
            result.state.commandResultsByID
                == [commandID: .applied]
        )
    }

    @Test("End current intent closes once at the continuous-clock projection")
    func endCurrentIntentClosesOnce() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000081")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000082")!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 30_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_000
                ),
                plannedDuration: 600
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )
        let command = SessionCommand(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000083")!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 60_000),
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_180
                )
            ),
            action: .endCurrentIntent
        )

        let first = SessionReducer.reduce(initial, command: command)
        let replay = SessionReducer.reduce(first.state, command: command)

        #expect(first.result == .applied)
        #expect(first.state.activeIntent == nil)
        #expect(first.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: Date(timeIntervalSince1970: 30_180),
                reason: .endedEarly
            ),
        ])
        #expect(first.state.routineCompletedFocusCount == 2)
        #expect(replay.result == .applied)
        #expect(replay.disposition == .replayed)
        #expect(replay.state == first.state)
    }

    @Test("Impossible manual-intent requests are rejected without changing session history")
    func invalidManualIntentRequestsAreRejected() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000071")!
        let clock = ClockReading(
            wallTime: Date(timeIntervalSince1970: 40_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        )
        let cases: [(UUID, SessionAction, SessionRejectionReason)] = [
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000074")!,
                .startManualIntent(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000075")!,
                    kind: .focus,
                    duration: 0
                ),
                .invalidDuration
            ),
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000076")!,
                .startManualIntent(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000077")!,
                    kind: .timedRest,
                    duration: .infinity
                ),
                .invalidDuration
            ),
            (
                UUID(uuidString: "00000000-0000-0000-0000-000000000078")!,
                .startManualIntent(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000079")!,
                    kind: .focus,
                    duration: .nan
                ),
                .invalidDuration
            ),
        ]
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        for (commandID, action, expectedReason) in cases {
            let result = SessionReducer.reduce(
                initial,
                command: SessionCommand(
                    id: commandID,
                    clock: clock,
                    action: action
                )
            )

            #expect(result.result == .rejected(expectedReason))
            #expect(result.state.activeIntent == nil)
            #expect(result.state.completedIntents.isEmpty)
            #expect(result.state.routineCompletedFocusCount == 0)
            #expect(
                result.state.commandResultsByID
                    == [commandID: .rejected(expectedReason)]
            )
        }
    }

    @Test("An active intent with nonfinite timing is rejected as invalid state")
    func invalidActiveTimingIsRejected() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000064")!
        let invalidIntent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000065")!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 45_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_000
                ),
                plannedDuration: .nan
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000066")!
        let initial = SessionState(
            activeIntent: invalidIntent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 45_100),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 1_100
                    )
                ),
                action: .endCurrentIntent
            )
        )

        #expect(result.result == .rejected(.invalidActiveIntent))
        #expect(result.state.activeIntent?.id == invalidIntent.id)
        #expect(
            result.state.activeIntent?.clockAnchor.plannedDuration.isNaN
                == true
        )
        #expect(result.state.completedIntents.isEmpty)
        #expect(
            result.state.commandResultsByID
                == [commandID: .rejected(.invalidActiveIntent)]
        )
    }

    @Test("A duplicate intent identifier is rejected")
    func duplicateIntentIDIsRejected() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000061")!
        let intentID = UUID(uuidString: "00000000-0000-0000-0000-000000000062")!
        let intent = Intent(
            id: intentID,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 50_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 2_000
                ),
                plannedDuration: 600
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000063")!
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 50_100),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 2_100
                    )
                ),
                action: .startManualIntent(
                    id: intentID,
                    kind: .timedRest,
                    duration: 300
                )
            )
        )

        #expect(result.result == .rejected(.duplicateIntentID))
        #expect(result.state.activeIntent == intent)
        #expect(result.state.completedIntents.isEmpty)
        #expect(
            result.state.commandResultsByID
                == [commandID: .rejected(.duplicateIntentID)]
        )
    }

    @Test("A command reading before the active intent anchor is rejected")
    func commandPredatingActiveIntentIsRejected() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000051")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000052")!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 60_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 3_000
                ),
                plannedDuration: 600
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000053")!
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 59_999),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 2_999
                    )
                ),
                action: .endCurrentIntent
            )
        )

        #expect(result.result == .rejected(.commandPredatesActiveIntent))
        #expect(result.state.activeIntent == intent)
        #expect(result.state.completedIntents.isEmpty)
        #expect(
            result.state.commandResultsByID
                == [commandID: .rejected(.commandPredatesActiveIntent)]
        )
    }

    @Test("A deadline from another continuous-clock scope is rejected")
    func deadlineFromAnotherClockScopeIsRejected() {
        let activeScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000054"
        )!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000055")!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 90_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: activeScopeID,
                    seconds: 500
                ),
                plannedDuration: 600
            )
        )
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000056")!
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 91_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString: "00000000-0000-0000-0000-000000000057"
                        )!,
                        seconds: 1_500
                    )
                ),
                action: .reconcileDeadline(presence: .active)
            )
        )

        #expect(
            result.result == .rejected(.continuousClockScopeMismatch)
        )
        #expect(result.state.activeIntent == intent)
        #expect(result.state.completedIntents.isEmpty)
        #expect(
            result.state.commandResultsByID
                == [
                    commandID: .rejected(
                        .continuousClockScopeMismatch
                    ),
                ]
        )
    }

    @Test("Ending with no active intent is a rejected idempotent no-op")
    func endingNoActiveIntentIsRejectedOnce() {
        let command = SessionCommand(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000058")!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 92_000),
                continuousTime: ContinuousClockReading(
                    scopeID: UUID(
                        uuidString: "00000000-0000-0000-0000-000000000059"
                    )!,
                    seconds: 2_000
                )
            ),
            action: .endCurrentIntent
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let first = SessionReducer.reduce(initial, command: command)
        let replay = SessionReducer.reduce(first.state, command: command)

        #expect(first.result == .rejected(.noActiveIntent))
        #expect(first.disposition == .executed)
        #expect(first.state.activeIntent == nil)
        #expect(first.state.completedIntents.isEmpty)
        #expect(replay.result == .rejected(.noActiveIntent))
        #expect(replay.disposition == .replayed)
        #expect(replay.state == first.state)
    }

    @Test("A durable rejection ledger blocks changed-payload reuse")
    func durableRejectionLedgerBlocksChangedPayload() {
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
        let initial = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [
                commandID: .rejected(.invalidDuration),
            ]
        )

        let replay = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: commandID,
                clock: ClockReading(
                    wallTime: Date(timeIntervalSince1970: 140_000),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString: "00000000-0000-0000-0000-000000000011"
                        )!,
                        seconds: 100
                    )
                ),
                action: .startManualIntent(
                    id: UUID(
                        uuidString: "00000000-0000-0000-0000-000000000010"
                    )!,
                    kind: .focus,
                    duration: 600
                )
            )
        )

        #expect(replay.result == .rejected(.invalidDuration))
        #expect(replay.disposition == .replayed)
        #expect(replay.state == initial)
        #expect(replay.state.activeIntent == nil)
        #expect(replay.state.completedIntents.isEmpty)
    }

    @Test("Displayed remaining time is clamped at the intent boundary")
    func remainingTimeClampsAtBoundary() {
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000100")!
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 1_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 3_000
            )
        )

        #expect(intent.wallProjectedRemainingDuration(
            at: Date(timeIntervalSince1970: 3_999)
        ) == 1)
        #expect(intent.wallProjectedRemainingDuration(
            at: Date(timeIntervalSince1970: 4_000)
        ) == 0)
        #expect(intent.wallProjectedRemainingDuration(
            at: Date(timeIntervalSince1970: 4_001)
        ) == 0)
    }

    @Test("Pause reminders closes active focus once and preserves the routine counter")
    func pauseRemindersClosesActiveFocusOnce() {
        let focusID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let start = Date(timeIntervalSince1970: 1_000)
        let pauseAt = Date(timeIntervalSince1970: 1_600)
        let intent = Intent(
            id: focusID,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: start,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 3_000
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )
        let command = SessionCommand(
            id: commandID,
            clock: ClockReading(
                wallTime: pauseAt,
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 700
                )
            ),
            action: .pauseReminders(until: .indefinitely)
        )

        let first = SessionReducer.reduce(initial, command: command)
        let replay = SessionReducer.reduce(first.state, command: command)

        #expect(first.result == .applied)
        #expect(first.state.activeIntent == nil)
        #expect(first.state.automation == .paused(until: .indefinitely))
        #expect(first.state.routineCompletedFocusCount == 2)
        #expect(first.state.completedIntents == [
            CompletedIntent(
                intent: intent,
                endedAt: pauseAt,
                reason: .pausedByUser
            ),
        ])
        #expect(replay.result == .applied)
        #expect(replay.disposition == .replayed)
        #expect(replay.state == first.state)
    }

    @Test("Starting a manual rest replaces active focus without changing routine credit")
    func startManualRestReplacesFocus() {
        let focusID = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
        let restID = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
        let commandID = UUID(uuidString: "00000000-0000-0000-0000-000000000013")!
        let scopeID = UUID(uuidString: "00000000-0000-0000-0000-000000000014")!
        let focusStart = Date(timeIntervalSince1970: 10_000)
        let restStart = Date(timeIntervalSince1970: 11_200)
        let focus = Intent(
            id: focusID,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: focusStart,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 3_000
            )
        )
        let initial = SessionState(
            activeIntent: focus,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )
        let command = SessionCommand(
            id: commandID,
            clock: ClockReading(
                wallTime: restStart,
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_300
                )
            ),
            action: .startManualIntent(
                id: restID,
                kind: .timedRest,
                duration: 600
            )
        )

        let result = SessionReducer.reduce(initial, command: command)

        #expect(result.result == .applied)
        #expect(result.state.activeIntent == Intent(
            id: restID,
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: restStart,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_300
                ),
                plannedDuration: 600
            )
        ))
        #expect(result.state.completedIntents == [
            CompletedIntent(
                intent: focus,
                endedAt: restStart,
                reason: .replacedByManual
            ),
        ])
        #expect(result.state.routineCompletedFocusCount == 1)
        #expect(result.state.automation == .running)
    }

    @Test("A manual rest can extend to the shared cap but not beyond it")
    func manualRestExtensionUsesSharedCap() {
        let scopeID = UUID()
        let startedAt = Date(timeIntervalSince1970: 30_000)
        let intent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: startedAt,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        var state = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        for offset in 0..<3 {
            let result = SessionReducer.reduce(
                state,
                command: SessionCommand(
                    id: UUID(),
                    clock: ClockReading(
                        wallTime: startedAt.addingTimeInterval(
                            TimeInterval(offset)
                        ),
                        continuousTime: ContinuousClockReading(
                            scopeID: scopeID,
                            seconds: 100 + TimeInterval(offset)
                        )
                    ),
                    action: .extendCurrentRest(
                        by: 300,
                        hardEnd: nil
                    )
                )
            )
            #expect(result.result == .applied)
            state = result.state
        }

        let rejected = SessionReducer.reduce(
            state,
            command: SessionCommand(
                id: UUID(),
                clock: ClockReading(
                    wallTime: startedAt.addingTimeInterval(3),
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 103
                    )
                ),
                action: .extendCurrentRest(by: 1, hardEnd: nil)
            )
        )

        #expect(state.activeIntent?.clockAnchor.plannedDuration == 1_500)
        #expect(state.activeIntent?.totalExtendedDuration == 900)
        #expect(rejected.result == .rejected(.routineLimitExceeded))
        #expect(rejected.state.activeIntent == state.activeIntent)
    }

    @Test("A rest extension cannot cross its injected hard boundary")
    func restExtensionRespectsHardBoundary() {
        let scopeID = UUID()
        let startedAt = Date(timeIntervalSince1970: 40_000)
        let intent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .schedule,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: startedAt,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let initial = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let result = SessionReducer.reduce(
            initial,
            command: SessionCommand(
                id: UUID(),
                clock: ClockReading(
                    wallTime: startedAt,
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 100
                    )
                ),
                action: .extendCurrentRest(
                    by: 300,
                    hardEnd: startedAt.addingTimeInterval(899)
                )
            )
        )

        #expect(result.result == .rejected(.routineLimitExceeded))
        #expect(result.state.activeIntent == intent)
    }

    @Test("An intent saved before extension tracking decodes with zero total")
    func legacyIntentDecodesWithZeroExtension() throws {
        let intent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 50_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: UUID(),
                    seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let encoded = try JSONEncoder().encode(intent)
        var object = try #require(
            JSONSerialization.jsonObject(with: encoded)
                as? [String: Any]
        )
        object.removeValue(forKey: "totalExtendedDuration")

        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Intent.self, from: legacy)

        #expect(decoded.totalExtendedDuration == 0)
        #expect(decoded.id == intent.id)
    }

    @Test("Resume restarts automation without replaying the prior intent")
    func resumeStartsFreshAutomationState() {
        let command = SessionCommand(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000021")!,
            clock: ClockReading(
                wallTime: Date(timeIntervalSince1970: 20_000),
                continuousTime: ContinuousClockReading(
                    scopeID: UUID(
                        uuidString: "00000000-0000-0000-0000-000000000024"
                    )!,
                    seconds: 1_000
                )
            ),
            action: .resumeAutomation
        )
        let initial = SessionState(
            activeIntent: nil,
            automation: .paused(until: .indefinitely),
            completedIntents: [],
            routineCompletedFocusCount: 2,
            commandResultsByID: [:]
        )

        let result = SessionReducer.reduce(initial, command: command)

        #expect(result.result == .applied)
        #expect(result.state.activeIntent == nil)
        #expect(result.state.automation == .running)
        #expect(result.state.completedIntents.isEmpty)
        #expect(result.state.routineCompletedFocusCount == 2)
    }
}
