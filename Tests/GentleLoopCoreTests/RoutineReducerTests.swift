import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Routine reducer")
struct RoutineReducerTests {
    private let scopeID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000500"
    )!
    private let workdayInstanceID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000501"
    )!
    private let logicalWorkdayID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000502"
    )!
    private let focusID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000503"
    )!
    private let restOccurrenceID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000504"
    )!
    private let restIntentID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000505"
    )!

    @Test("Opening a work window starts a fresh routine focus")
    func openingWindowStartsRoutineFocus() {
        let reading = clock(wall: 10_000, continuous: 100)
        let result = reduce(
            emptyState(),
            at: reading,
            action: .reconcileRoutine(
                context(
                    at: reading,
                    nextIntentID: focusID,
                    nextOccurrenceID: restOccurrenceID
                )
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent?.id == focusID)
        #expect(result.state.activeIntent?.source == .routine)
        #expect(result.state.activeIntent?.kind == .focus)
        #expect(
            result.state.activeIntent?.workdayInstanceID
                == workdayInstanceID
        )
        #expect(result.state.routineCadenceSequence == 1)
        #expect(
            result.state.currentWorkdayInstanceID
                == workdayInstanceID
        )
        #expect(
            result.state.workdayInstances.first?.logicalWorkdayID
                == logicalWorkdayID
        )
    }

    @Test("A completed routine focus creates one pending short rest")
    func completedFocusCreatesPendingRest() {
        let startedAt = clock(wall: 10_000, continuous: 100)
        let started = reduce(
            emptyState(),
            at: startedAt,
            action: .reconcileRoutine(
                context(
                    at: startedAt,
                    nextIntentID: focusID,
                    nextOccurrenceID: restOccurrenceID
                )
            )
        ).state
        let deadline = clock(wall: 10_060, continuous: 160)

        let result = reduce(
            started,
            at: deadline,
            action: .reconcileRoutine(
                context(
                    at: deadline,
                    nextIntentID: restIntentID,
                    nextOccurrenceID: restOccurrenceID
                )
            )
        )

        #expect(result.state.activeIntent == nil)
        #expect(result.state.routineCompletedFocusCount == 1)
        #expect(result.state.pendingRoutineRest?.id == restOccurrenceID)
        #expect(result.state.pendingRoutineRest?.kind == .short)
        #expect(result.state.pendingRoutineRest?.revision == 0)
        #expect(
            result.state.pendingRoutineRest?.scheduledStartAt
                == Date(timeIntervalSince1970: 10_070)
        )
        #expect(result.state.completedIntents.last?.reason == .completed)
    }

    @Test("The configured focus count makes a long rest remain due")
    func longRestBecomesDue() {
        var state = stateWithActiveRoutineFocus(
            completedFocusCount: 2
        )
        state.routineCadenceSequence = 3
        let deadline = clock(wall: 10_060, continuous: 160)

        let result = reduce(
            state,
            at: deadline,
            action: .reconcileRoutine(
                context(
                    at: deadline,
                    nextIntentID: restIntentID,
                    nextOccurrenceID: restOccurrenceID
                )
            )
        )

        #expect(result.state.routineCompletedFocusCount == 3)
        #expect(result.state.pendingRoutineRest?.kind == .long)
        #expect(result.state.pendingRoutineRest?.plannedDuration == 120)
    }

    @Test("Skipping keeps long-rest debt and starts a fresh focus")
    func skipKeepsLongRestDebt() {
        let reading = clock(wall: 10_070, continuous: 170)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineCompletedFocusCount = 3
        state.routineCadenceSequence = 3
        state.pendingRoutineRest = pendingRest(
            kind: .long,
            scheduledStartAt: reading.wallTime
        )

        let result = reduce(
            state,
            at: reading,
            action: .skipPendingRoutineRest(
                context(
                    at: reading,
                    nextIntentID: focusID,
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(result.state.pendingRoutineRest == nil)
        #expect(result.state.routineCompletedFocusCount == 3)
        #expect(result.state.activeIntent?.kind == .focus)
        #expect(result.state.activeIntent?.source == .routine)
        #expect(result.state.routineCadenceSequence == 4)
        #expect(
            result.state.completedRoutineOccurrences.last?.reason
                == .skipped
        )
    }

    @Test("Snooze revises the same occurrence and never crosses its boundary")
    func snoozePreservesIdentityAndRespectsBoundary() {
        let reading = clock(wall: 10_070, continuous: 170)
        var state = emptyState()
        state.pendingRoutineRest = pendingRest(
            kind: .short,
            scheduledStartAt: reading.wallTime,
            latestStartAt: reading.wallTime.addingTimeInterval(600)
        )

        let first = reduce(
            state,
            at: reading,
            action: .snoozePendingRoutineRest(by: 300)
        )
        let rejected = reduce(
            first.state,
            at: clock(wall: 10_071, continuous: 171),
            action: .snoozePendingRoutineRest(by: 600)
        )

        #expect(first.state.pendingRoutineRest?.id == restOccurrenceID)
        #expect(first.state.pendingRoutineRest?.revision == 1)
        #expect(first.state.pendingRoutineRest?.totalSnoozedDuration == 300)
        #expect(
            first.state.pendingRoutineRest?.scheduledStartAt
                == reading.wallTime.addingTimeInterval(300)
        )
        #expect(rejected.result == .rejected(.routineLimitExceeded))
        #expect(
            rejected.state.pendingRoutineRest
                == first.state.pendingRoutineRest
        )
    }

    @Test("Clear protection starts the pending rest at its revised deadline")
    func clearProtectionStartsPendingRest() {
        let reading = clock(wall: 10_070, continuous: 170)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.pendingRoutineRest = pendingRest(
            kind: .short,
            scheduledStartAt: reading.wallTime
        )

        let result = reduce(
            state,
            at: reading,
            action: .reconcileRoutine(
                context(
                    at: reading,
                    protection: .clear,
                    nextIntentID: restIntentID,
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(result.state.pendingRoutineRest == nil)
        #expect(result.state.activeRoutineRest?.id == restOccurrenceID)
        #expect(result.state.activeIntent?.id == restIntentID)
        #expect(result.state.activeIntent?.kind == .timedRest)
        #expect(
            result.state.activeIntent?.routineOccurrenceID
                == restOccurrenceID
        )
    }

    @Test("Unknown protection expires once and starts a fresh focus")
    func unknownProtectionExpiresPendingRest() {
        let reading = clock(wall: 10_371, continuous: 471)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineCompletedFocusCount = 3
        state.pendingRoutineRest = pendingRest(
            kind: .long,
            scheduledStartAt: Date(timeIntervalSince1970: 10_070),
            latestStartAt: Date(timeIntervalSince1970: 10_370)
        )

        let result = reduce(
            state,
            at: reading,
            action: .reconcileRoutine(
                context(
                    at: reading,
                    protection: .unknown,
                    nextIntentID: focusID,
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(result.state.pendingRoutineRest == nil)
        #expect(result.state.routineCompletedFocusCount == 3)
        #expect(result.state.activeIntent?.id == focusID)
        #expect(
            result.state.completedRoutineOccurrences.last?.reason
                == .suppressedByProtection
        )
        #expect(
            result.state.protectionSuppression?.source == .routine
        )
        #expect(
            result.state.protectionSuppression?.confidence == .unknown
        )
    }

    @Test("An unknown protected break keeps its deadline across relaunch")
    func unknownProtectionSurvivesUncleanRelaunch() throws {
        let due = clock(wall: 10_070, continuous: 170)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: due)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.pendingRoutineRest = pendingRest(
            kind: .short,
            scheduledStartAt: due.wallTime,
            latestStartAt: due.wallTime.addingTimeInterval(600)
        )
        let waiting = reduce(
            state,
            at: due,
            action: .reconcileRoutine(
                context(
                    at: due,
                    protection: .unknown,
                    nextIntentID: restIntentID,
                    nextOccurrenceID: UUID()
                )
            )
        ).state

        let relaunched = reduce(
            waiting,
            at: ClockReading(
                wallTime: due.wallTime.addingTimeInterval(60),
                continuousTime: ContinuousClockReading(
                    scopeID: UUID(),
                    seconds: 1
                )
            ),
            action: .reconcileUncleanRelaunch(
                UncleanRelaunchContext(
                    lastDurableObservation: due,
                    greatestTrustedWallTime: due.wallTime
                )
            )
        )

        let pending = try #require(
            relaunched.state.pendingRoutineRest
        )
        #expect(pending.id == restOccurrenceID)
        #expect(pending.scheduledStartAt == due.wallTime)
        #expect(
            relaunched.state.completedRoutineOccurrences.isEmpty
        )
    }

    @Test("Extending keeps one rest intent and caps total extension")
    func extendKeepsOneIntentAndCapsTotal() {
        let reading = clock(wall: 10_080, continuous: 180)
        let occurrence = pendingRest(
            kind: .short,
            scheduledStartAt: Date(timeIntervalSince1970: 10_070)
        )
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.activeRoutineRest = occurrence
        state.activeIntent = Intent(
            id: restIntentID,
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_070),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 170
                ),
                plannedDuration: 60
            ),
            workdayInstanceID: workdayInstanceID,
            routineOccurrenceID: restOccurrenceID
        )

        let first = reduce(
            state,
            at: reading,
            action: .extendCurrentRest(by: 300, hardEnd: nil)
        )
        let rejected = reduce(
            first.state,
            at: clock(wall: 10_081, continuous: 181),
            action: .extendCurrentRest(by: 601, hardEnd: nil)
        )

        #expect(first.state.activeIntent?.id == restIntentID)
        #expect(
            first.state.activeIntent?.clockAnchor.plannedDuration == 360
        )
        #expect(first.state.activeRoutineRest?.revision == 1)
        #expect(first.state.activeRoutineRest?.totalExtendedDuration == 300)
        #expect(first.state.activeIntent?.totalExtendedDuration == 300)
        #expect(rejected.result == .rejected(.routineLimitExceeded))
    }

    @Test("Work-window end closes automation but lets manual intent continue")
    func workWindowEndRespectsManualPriority() {
        let reading = clock(wall: 20_000, continuous: 200)
        var routineState = stateWithActiveRoutineFocus()
        let routineResult = reduce(
            routineState,
            at: reading,
            action: .reconcileRoutine(
                context(
                    at: reading,
                    outsideWindow: true,
                    nextIntentID: UUID(),
                    nextOccurrenceID: UUID()
                )
            )
        )

        routineState.activeIntent = Intent(
            id: focusID,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 19_900),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            ),
            workdayInstanceID: workdayInstanceID
        )
        let manualResult = reduce(
            routineState,
            at: reading,
            action: .reconcileRoutine(
                context(
                    at: reading,
                    outsideWindow: true,
                    nextIntentID: UUID(),
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(routineResult.state.activeIntent == nil)
        #expect(
            routineResult.state.completedIntents.last?.reason
                == .workWindowEnded
        )
        #expect(manualResult.state.activeIntent?.source == .manual)
        #expect(manualResult.state.currentWorkdayInstanceID == nil)
    }

    @Test("Pausing suppresses a pending break without erasing long-rest debt")
    func pauseSuppressesPendingBreak() {
        let reading = clock(wall: 10_070, continuous: 170)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineCompletedFocusCount = 3
        state.pendingRoutineRest = pendingRest(
            kind: .long,
            scheduledStartAt: reading.wallTime
        )

        let result = reduce(
            state,
            at: reading,
            action: .pauseReminders(until: .indefinitely)
        )

        #expect(result.state.pendingRoutineRest == nil)
        #expect(result.state.routineCompletedFocusCount == 3)
        #expect(
            result.state.completedRoutineOccurrences.last?.reason
                == .suppressedWhilePaused
        )
        #expect(
            result.state.automation
                == .paused(until: .indefinitely)
        )
    }

    @Test("Stop for Today closes the phase and survives for the logical day")
    func stopForTodayIsLogicalWorkdayScoped() {
        let reading = clock(wall: 10_030, continuous: 130)
        let state = stateWithActiveRoutineFocus()

        let result = reduce(
            state,
            at: reading,
            action: .stopForToday
        )

        #expect(result.state.activeIntent == nil)
        #expect(
            result.state.completedIntents.last?.reason
                == .stoppedForToday
        )
        #expect(
            result.state.automation
                == .stoppedForLogicalWorkday(logicalWorkdayID)
        )
        let sameDay = reduce(
            result.state,
            at: clock(wall: 10_031, continuous: 131),
            action: .reconcileRoutine(
                context(
                    at: clock(wall: 10_031, continuous: 131),
                    nextIntentID: UUID(),
                    nextOccurrenceID: UUID()
                )
            )
        )
        #expect(sameDay.state.activeIntent == nil)
    }

    @Test("A half-complete due long rest clears debt but a shorter one does not")
    func halfLongRestClearsSchedulingDebt() {
        let occurrence = pendingRest(
            kind: .long,
            scheduledStartAt: Date(timeIntervalSince1970: 10_000)
        )
        let intent = Intent(
            id: restIntentID,
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 120
            ),
            workdayInstanceID: workdayInstanceID,
            routineOccurrenceID: restOccurrenceID
        )
        var state = emptyState()
        state.activeIntent = intent
        state.activeRoutineRest = occurrence
        state.routineCompletedFocusCount = 3

        let shorter = reduce(
            state,
            at: clock(wall: 10_059, continuous: 159),
            action: .endCurrentIntent
        )
        let half = reduce(
            state,
            at: clock(wall: 10_060, continuous: 160),
            action: .endCurrentIntent
        )

        #expect(shorter.state.routineCompletedFocusCount == 3)
        #expect(half.state.routineCompletedFocusCount == 0)
        #expect(
            half.state.completedRoutineOccurrences.last?.reason
                == .endedEarly
        )
    }

    @Test("A current manual choice blocks automatic routine replacement")
    func manualIntentKeepsPriority() {
        let reading = clock(wall: 10_010, continuous: 110)
        var state = stateWithActiveRoutineFocus()
        state.activeIntent = Intent(
            id: focusID,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 600
            ),
            workdayInstanceID: workdayInstanceID
        )

        let result = reduce(
            state,
            at: reading,
            action: .reconcileRoutine(
                context(
                    at: reading,
                    nextIntentID: UUID(),
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(result.state.activeIntent == state.activeIntent)
        #expect(result.state.completedIntents.isEmpty)
    }

    @Test("A routine occurrence identifier cannot produce two outcomes")
    func duplicateOccurrenceIDIsRejected() {
        let deadline = clock(wall: 10_060, continuous: 160)
        var state = stateWithActiveRoutineFocus()
        let prior = pendingRest(
            kind: .short,
            scheduledStartAt: Date(timeIntervalSince1970: 9_000)
        )
        state.completedRoutineOccurrences = [
            CompletedRoutineOccurrence(
                occurrence: prior,
                endedAt: Date(timeIntervalSince1970: 9_001),
                reason: .skipped
            ),
        ]

        let result = reduce(
            state,
            at: deadline,
            action: .reconcileRoutine(
                context(
                    at: deadline,
                    nextIntentID: UUID(),
                    nextOccurrenceID: restOccurrenceID
                )
            )
        )

        #expect(
            result.result == .rejected(.duplicateOccurrenceID)
        )
        #expect(result.state.activeIntent == state.activeIntent)
        #expect(result.state.completedIntents.isEmpty)
    }

    @Test("A new logical workday clears Stop for Today and routine debt")
    func newLogicalWorkdayResetsScopedBehavior() {
        let oldReading = clock(wall: 10_030, continuous: 130)
        let stopped = reduce(
            stateWithActiveRoutineFocus(completedFocusCount: 3),
            at: oldReading,
            action: .stopForToday
        ).state
        let nextReading = clock(wall: 30_000, continuous: 20_100)
        let nextWorkdayID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000507"
        )!
        let nextLogicalID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000508"
        )!
        let nextFocusID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000509"
        )!
        let nextMatch = WorkWindowMatch(
            ruleID: UUID(
                uuidString: "00000000-0000-0000-0000-000000000506"
            )!,
            ruleRevision: 1,
            localDayKey: "2026-07-29",
            startAt: Date(timeIntervalSince1970: 29_000),
            endAt: Date(timeIntervalSince1970: 40_000),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
        let context = RoutineReconciliationContext(
            workWindow: nextMatch,
            cadence: RoutineCadence(
                focusDuration: 60,
                shortRestDuration: 60,
                longRestDuration: 120,
                longRestAfterFocusCount: 3,
                headsUpDuration: 10
            ),
            presence: .active,
            protection: .unknown,
            ids: RoutineCommandIDs(
                workdayInstanceID: nextWorkdayID,
                logicalWorkdayID: nextLogicalID,
                nextIntentID: nextFocusID,
                nextOccurrenceID: UUID()
            )
        )

        let result = reduce(
            stopped,
            at: nextReading,
            action: .reconcileRoutine(context)
        )

        #expect(result.state.automation == .running)
        #expect(result.state.routineCompletedFocusCount == 0)
        #expect(result.state.routineCadenceSequence == 1)
        #expect(result.state.activeIntent?.id == nextFocusID)
        #expect(
            result.state.currentWorkdayInstanceID == nextWorkdayID
        )
    }

    @Test("Blocked protection defers one occurrence for thirty minutes")
    func blockedProtectionDefersBeforeSuppressing() throws {
        let initial = clock(wall: 10_070, continuous: 170)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: initial)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineLogicalWorkdayID = logicalWorkdayID
        state.pendingRoutineRest = pendingRest(
            kind: .short,
            scheduledStartAt: initial.wallTime,
            latestStartAt: initial.wallTime.addingTimeInterval(30 * 60)
        )

        for step in 0..<6 {
            let reading = clock(
                wall: 10_070 + TimeInterval(step * 300),
                continuous: 170 + TimeInterval(step * 300)
            )
            state = reduce(
                state,
                at: reading,
                action: .reconcileRoutine(
                    context(
                        at: reading,
                        protection: .blocked,
                        nextIntentID: focusID,
                        nextOccurrenceID: UUID()
                    )
                )
            ).state
        }

        let deferred = try #require(state.pendingRoutineRest)
        #expect(deferred.id == restOccurrenceID)
        #expect(deferred.revision == 6)
        #expect(deferred.totalProtectionDeferredDuration == 30 * 60)
        #expect(
            deferred.scheduledStartAt
                == initial.wallTime.addingTimeInterval(30 * 60)
        )

        let expiry = clock(wall: 11_870, continuous: 1_970)
        let suppressed = reduce(
            state,
            at: expiry,
            action: .reconcileRoutine(
                context(
                    at: expiry,
                    protection: .blocked,
                    nextIntentID: focusID,
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(suppressed.state.pendingRoutineRest == nil)
        #expect(suppressed.state.activeIntent?.id == focusID)
        #expect(
            suppressed.state.completedRoutineOccurrences.last?.reason
                == .suppressedByProtection
        )
        #expect(
            suppressed.state.protectionSuppression?.source == .routine
        )
        #expect(
            suppressed.state.protectionSuppression?.confidence == .blocked
        )

        let dismissed = reduce(
            suppressed.state,
            at: clock(wall: 11_871, continuous: 1_971),
            action: .dismissProtectionSuppression
        )
        #expect(dismissed.state.protectionSuppression == nil)
    }

    @Test("A late wake reconciles the focus and expired break atomically")
    func lateWakeSuppressesNewlyCreatedPendingRest() {
        let lateReading = clock(wall: 10_400, continuous: 500)
        let result = reduce(
            stateWithActiveRoutineFocus(),
            at: lateReading,
            action: .reconcileRoutine(
                context(
                    at: lateReading,
                    protection: .unknown,
                    nextIntentID: restIntentID,
                    nextOccurrenceID: restOccurrenceID
                )
            )
        )

        #expect(result.state.pendingRoutineRest == nil)
        #expect(result.state.activeIntent?.id == restIntentID)
        #expect(result.state.activeIntent?.kind == .focus)
        #expect(result.state.completedIntents.last?.reason == .completed)
        #expect(
            result.state.completedRoutineOccurrences.last?.reason
                == .suppressedByProtection
        )
        #expect(
            result.state.completedRoutineOccurrences.last?.endedAt
                == Date(timeIntervalSince1970: 10_370)
        )
    }

    @Test("Ending routine rest closes its outcome and starts focus atomically")
    func endRoutineRestStartsFreshFocus() {
        let reading = clock(wall: 10_030, continuous: 130)

        let result = reduce(
            stateWithActiveRoutineRest(at: reading),
            at: reading,
            action: .endCurrentRoutineRest(
                context(
                    at: reading,
                    protection: .clear,
                    nextIntentID: focusID,
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent?.id == focusID)
        #expect(result.state.activeIntent?.kind == .focus)
        #expect(result.state.activeRoutineRest == nil)
        #expect(result.state.routineCadenceSequence == 4)
        #expect(result.state.completedIntents.last?.reason == .endedEarly)
        #expect(
            result.state.completedRoutineOccurrences.last?.reason
                == .endedEarly
        )
        #expect(
            result.state.completedRoutineOccurrences.last?.occurrence.id
                == restOccurrenceID
        )
    }

    @Test("Ending routine rest always closes even when focus cannot restart")
    func endRoutineRestClosesWithoutFreshFocus() {
        let reading = clock(wall: 10_030, continuous: 130)
        let contexts = [
            context(
                at: reading,
                presence: .away,
                nextIntentID: focusID,
                nextOccurrenceID: UUID()
            ),
            context(
                at: reading,
                outsideWindow: true,
                nextIntentID: focusID,
                nextOccurrenceID: UUID()
            ),
        ]

        for context in contexts {
            let result = reduce(
                stateWithActiveRoutineRest(at: reading),
                at: reading,
                action: .endCurrentRoutineRest(context)
            )

            #expect(result.result == .applied)
            #expect(result.state.activeIntent == nil)
            #expect(result.state.activeRoutineRest == nil)
            #expect(
                result.state.completedIntents.last?.reason
                    == .endedEarly
            )
            #expect(
                result.state.completedRoutineOccurrences.last?.reason
                    == .endedEarly
            )
        }

        var pausedState = stateWithActiveRoutineRest(at: reading)
        pausedState.automation = .paused(until: .indefinitely)
        let paused = reduce(
            pausedState,
            at: reading,
            action: .endCurrentRoutineRest(
                context(
                    at: reading,
                    nextIntentID: focusID,
                    nextOccurrenceID: UUID()
                )
            )
        )

        #expect(paused.result == .applied)
        #expect(paused.state.activeIntent == nil)
        #expect(paused.state.activeRoutineRest == nil)
        #expect(paused.state.completedIntents.last?.reason == .endedEarly)
    }

    @Test("Routine debt resets after a gap only on the next logical day")
    func logicalWorkdayResetSurvivesOutsideWindowGap() {
        let outsideReading = clock(wall: 20_000, continuous: 10_100)
        let outside = reduce(
            stateWithActiveRoutineFocus(completedFocusCount: 2),
            at: outsideReading,
            action: .reconcileRoutine(
                context(
                    at: outsideReading,
                    outsideWindow: true,
                    nextIntentID: UUID(),
                    nextOccurrenceID: UUID()
                )
            )
        ).state

        #expect(outside.currentWorkdayInstanceID == nil)
        #expect(outside.routineLogicalWorkdayID == logicalWorkdayID)
        #expect(outside.routineCompletedFocusCount == 2)

        let nextReading = clock(wall: 30_000, continuous: 20_100)
        let nextWorkdayID = UUID()
        let nextLogicalID = UUID()
        let nextFocusID = UUID()
        let nextMatch = WorkWindowMatch(
            ruleID: UUID(),
            ruleRevision: 2,
            localDayKey: "2026-07-29",
            startAt: Date(timeIntervalSince1970: 29_000),
            endAt: Date(timeIntervalSince1970: 40_000),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
        let result = reduce(
            outside,
            at: nextReading,
            action: .reconcileRoutine(
                RoutineReconciliationContext(
                    workWindow: nextMatch,
                    cadence: RoutineCadence(
                        focusDuration: 60,
                        shortRestDuration: 60,
                        longRestDuration: 120,
                        longRestAfterFocusCount: 3,
                        headsUpDuration: 10
                    ),
                    presence: .active,
                    protection: .unknown,
                    ids: RoutineCommandIDs(
                        workdayInstanceID: nextWorkdayID,
                        logicalWorkdayID: nextLogicalID,
                        nextIntentID: nextFocusID,
                        nextOccurrenceID: UUID()
                    )
                )
            )
        )

        #expect(result.state.routineLogicalWorkdayID == nextLogicalID)
        #expect(result.state.routineCompletedFocusCount == 0)
        #expect(result.state.routineCadenceSequence == 1)
        #expect(result.state.activeIntent?.id == nextFocusID)
    }

    @Test("A colliding workday identifier reports the precise rejection")
    func duplicateWorkdayInstanceIDIsRejected() {
        let priorReading = clock(wall: 10_000, continuous: 100)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: priorReading)
            ),
        ]
        let reading = clock(wall: 30_000, continuous: 20_100)
        let nextMatch = WorkWindowMatch(
            ruleID: UUID(),
            ruleRevision: 1,
            localDayKey: "2026-07-29",
            startAt: Date(timeIntervalSince1970: 29_000),
            endAt: Date(timeIntervalSince1970: 40_000),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )

        let result = reduce(
            state,
            at: reading,
            action: .reconcileRoutine(
                RoutineReconciliationContext(
                    workWindow: nextMatch,
                    cadence: RoutineCadence(
                        focusDuration: 60,
                        shortRestDuration: 60,
                        longRestDuration: 120,
                        longRestAfterFocusCount: 3,
                        headsUpDuration: 10
                    ),
                    presence: .active,
                    protection: .unknown,
                    ids: RoutineCommandIDs(
                        workdayInstanceID: workdayInstanceID,
                        logicalWorkdayID: UUID(),
                        nextIntentID: UUID(),
                        nextOccurrenceID: UUID()
                    )
                )
            )
        )

        #expect(
            result.result
                == .rejected(.duplicateWorkdayInstanceID)
        )
        #expect(result.state.workdayInstances == state.workdayInstances)
    }

    private func reduce(
        _ state: SessionState,
        at reading: ClockReading,
        action: SessionAction
    ) -> SessionReduction {
        SessionReducer.reduce(
            state,
            command: SessionCommand(
                id: UUID(),
                clock: reading,
                action: action
            )
        )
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

    private func stateWithActiveRoutineFocus(
        completedFocusCount: Int = 0
    ) -> SessionState {
        let reading = clock(wall: 10_000, continuous: 100)
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineLogicalWorkdayID = logicalWorkdayID
        state.routineCompletedFocusCount = completedFocusCount
        state.routineCadenceSequence = 1
        state.activeIntent = Intent(
            id: focusID,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime,
                continuousStartedAt: reading.continuousTime,
                plannedDuration: 60
            ),
            workdayInstanceID: workdayInstanceID
        )
        return state
    }

    private func stateWithActiveRoutineRest(
        at reading: ClockReading
    ) -> SessionState {
        let occurrence = pendingRest(
            kind: .short,
            scheduledStartAt: Date(timeIntervalSince1970: 10_000)
        )
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                match: match(at: reading)
            ),
        ]
        state.currentWorkdayInstanceID = workdayInstanceID
        state.routineLogicalWorkdayID = logicalWorkdayID
        state.routineCadenceSequence = 3
        state.activeRoutineRest = occurrence
        state.activeIntent = Intent(
            id: restIntentID,
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 10_000),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 60
            ),
            workdayInstanceID: workdayInstanceID,
            routineOccurrenceID: restOccurrenceID
        )
        return state
    }

    private func context(
        at reading: ClockReading,
        outsideWindow: Bool = false,
        presence: IntentDeadlinePresence = .active,
        protection: RoutineProtectionConfidence = .unknown,
        nextIntentID: UUID,
        nextOccurrenceID: UUID
    ) -> RoutineReconciliationContext {
        RoutineReconciliationContext(
            workWindow: outsideWindow ? nil : match(at: reading),
            cadence: RoutineCadence(
                focusDuration: 60,
                shortRestDuration: 60,
                longRestDuration: 120,
                longRestAfterFocusCount: 3,
                headsUpDuration: 10
            ),
            presence: presence,
            protection: protection,
            ids: RoutineCommandIDs(
                workdayInstanceID: workdayInstanceID,
                logicalWorkdayID: logicalWorkdayID,
                nextIntentID: nextIntentID,
                nextOccurrenceID: nextOccurrenceID
            )
        )
    }

    private func match(at reading: ClockReading) -> WorkWindowMatch {
        WorkWindowMatch(
            ruleID: UUID(
                uuidString: "00000000-0000-0000-0000-000000000506"
            )!,
            ruleRevision: 1,
            localDayKey: "2026-07-28",
            startAt: Date(timeIntervalSince1970: 9_000),
            endAt: Date(timeIntervalSince1970: 20_000),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
    }

    private func pendingRest(
        kind: RoutineRestKind,
        scheduledStartAt: Date,
        latestStartAt: Date? = nil
    ) -> RoutineRestOccurrence {
        RoutineRestOccurrence(
            id: restOccurrenceID,
            revision: 0,
            workdayInstanceID: workdayInstanceID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: 3,
            kind: kind,
            plannedDuration: kind == .long ? 120 : 60,
            scheduledStartAt: scheduledStartAt,
            latestStartAt: latestStartAt
                ?? scheduledStartAt.addingTimeInterval(300),
            totalSnoozedDuration: 0,
            totalExtendedDuration: 0
        )
    }

    private func clock(
        wall: TimeInterval,
        continuous: TimeInterval
    ) -> ClockReading {
        ClockReading(
            wallTime: Date(timeIntervalSince1970: wall),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: continuous
            )
        )
    }
}
