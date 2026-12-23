#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A10 isolated transition Lab") @MainActor
struct M3TransitionLabTests {
    @Test("long positive gap enters Idle, shows the PRD heads-up and countdown, then starts a distinct occurrence")
    func longGapHeadsUpCountdownAndTrackingEnd() throws {
        let session = try openSession(first: .focus, second: .focus, gap: .long)
        defer { session.close() }
        session.setTransitionStrategy(.autoStart)

        let first = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3TransitionLabScenario.firstOccurrenceID
        })
        let second = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3TransitionLabScenario.secondOccurrenceID
        })
        let initialToken = try #require(session.activeDeadlineToken)
        #expect(session.nextHeadsUpAt == first.startsAt.addingTimeInterval(-5 * 60))

        try session.advanceToNextBoundary()
        let firstExecution = try #require(session.currentActual)
        #expect(firstExecution.kind == .focus)
        #expect(firstExecution.plannedOccurrenceID == first.occurrenceID)
        session.fireStaleDeadline(token: initialToken)
        try session.replayLastAutoStartTransition()
        #expect(session.snapshot.actualIntervals.count == 1)
        #expect(session.snapshot.actionReceipts.count == 1)

        try session.advanceToNextBoundary()
        let gapIdle = try #require(session.currentActual)
        #expect(session.now == first.endsAt)
        #expect(gapIdle.kind == .idle)
        #expect(gapIdle.startedAt == first.endsAt)
        #expect(session.nextHeadsUpAt == second.startsAt.addingTimeInterval(-5 * 60))
        #expect(session.nextHeadsUpAt == first.endsAt.addingTimeInterval(5 * 60))

        try session.advanceToNextHeadsUp()
        #expect(session.headsUpIsVisible)
        #expect(session.now == second.startsAt.addingTimeInterval(-5 * 60))
        #expect(session.currentActual?.executionID == gapIdle.executionID)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == second.occurrenceID
        })

        try session.advanceToNextCountdown()
        #expect(session.now == second.startsAt.addingTimeInterval(-5))
        #expect(session.countdown?.secondsRemaining == 5)
        for remaining in [4, 3, 2, 1] {
            try session.stepClock(seconds: 1)
            #expect(session.countdown?.secondsRemaining == remaining)
            #expect(session.currentActual?.executionID == gapIdle.executionID)
        }
        try session.stepClock(seconds: 1)

        let focus = session.executionHistory.filter { $0.kind == .focus }
        #expect(focus.count == 2)
        #expect(focus.map(\.plannedOccurrenceID) == [first.occurrenceID, second.occurrenceID])
        #expect(focus[0].endedAt == first.endsAt)
        #expect(focus[1].startedAt == second.startsAt)
        #expect(focus[0].executionID != focus[1].executionID)
        #expect(session.currentActual?.executionID == focus[1].executionID)

        try session.advanceToNextBoundary()
        #expect(session.currentActual?.kind == .idle)
        #expect(session.now == second.endsAt)
        try session.advanceToNextBoundary()
        #expect(session.now == M3TransitionLabScenario.workdayEnd)
        #expect(session.currentActual == nil)
        #expect(session.snapshot.actualIntervals.allSatisfy { interval in
            interval.startedAt >= first.startsAt
                && interval.startedAt < M3TransitionLabScenario.workdayEnd
                && (interval.endedAt ?? M3TransitionLabScenario.workdayEnd)
                    <= M3TransitionLabScenario.workdayEnd
        })
    }

    @Test("short positive gap heads-up begins at A.end and countdown stays in its final five-second tail")
    func shortGapCountdownTail() throws {
        let session = try openSession(first: .rest, second: .focus, gap: .short)
        defer { session.close() }
        session.setTransitionStrategy(.autoStart)

        let first = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3TransitionLabScenario.firstOccurrenceID
        })
        let second = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3TransitionLabScenario.secondOccurrenceID
        })

        try session.advanceToNextBoundary()
        #expect(session.currentActual?.kind == .rest)
        try session.advanceToNextBoundary()
        #expect(session.now == first.endsAt)
        #expect(session.currentActual?.kind == .idle)
        #expect(session.nextHeadsUpAt == first.endsAt)
        #expect(session.headsUpIsVisible)
        #expect(session.countdown == nil)

        try session.advanceToNextCountdown()
        #expect(session.now == second.startsAt.addingTimeInterval(-5))
        #expect(session.countdown?.secondsRemaining == 5)
        for remaining in [4, 3, 2, 1] {
            try session.stepClock(seconds: 1)
            #expect(session.countdown?.secondsRemaining == remaining)
            #expect(session.currentActual?.kind == .idle)
        }
        try session.stepClock(seconds: 1)
        #expect(session.currentActual?.kind == .focus)
        #expect(session.currentActual?.plannedOccurrenceID == second.occurrenceID)
        #expect(session.currentActual?.startedAt == second.startsAt)
    }

    @Test("zero-gap Focus/Focus and Rest/Rest end and start separate executions without advance or countdown")
    func backToBackSameTypeIdentity() throws {
        for kind in [M3PlanKind.focus, .rest] {
            let session = try openSession(first: kind, second: kind, gap: .zero)
            defer { session.close() }

            try session.advanceToNextBoundary()
            try session.stepClock(seconds: 1)
            try session.startPending(try #require(session.pendingToken))
            let first = try #require(session.currentActual)
            #expect(first.kind == (kind == .focus ? .focus : .rest))
            #expect(session.nextHeadsUpAt == nil)
            #expect(session.countdown == nil)

            try session.advanceToNextBoundary()
            let sameTypeExecutions = session.executionHistory.filter {
                $0.kind == first.kind
            }
            #expect(sameTypeExecutions.count == 2)
            #expect(sameTypeExecutions[0].endedAt == M3TransitionLabScenario.start.addingTimeInterval(3 * 60))
            #expect(sameTypeExecutions[1].startedAt == M3TransitionLabScenario.start.addingTimeInterval(3 * 60))
            #expect(sameTypeExecutions[0].executionID != sameTypeExecutions[1].executionID)
            #expect(sameTypeExecutions.map(\.plannedOccurrenceID) == [
                M3TransitionLabScenario.firstOccurrenceID,
                M3TransitionLabScenario.secondOccurrenceID,
            ])
            #expect(session.sameTypeConfirmation != nil)
            #expect(session.executionHistory.filter { $0.kind == .idle }.allSatisfy {
                $0.endedAt == first.startedAt
            })
        }
    }

    @Test("asymmetric Focus-to-Rest Ask First keeps one Focus execution open until the actual response")
    func focusToRestAskFirstContinuity() throws {
        let session = try openSession(first: .focus, second: .rest, gap: .zero)
        defer { session.close() }

        try session.advanceToNextBoundary()
        let firstToken = try #require(session.pendingToken)
        let openedIdle = try #require(session.currentActual)
        let actualBeforeStart = session.snapshot.actualIntervals
        let eventsBeforeStart = session.snapshot.actionEvents
        #expect(session.pendingActionControlsVisible)
        #expect(session.pendingStartRequiresClockAdvance)
        #expect(!session.canStartPendingAction)
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try session.startPending(firstToken)
        }
        #expect(session.currentActual == openedIdle)
        #expect(session.snapshot.actualIntervals == actualBeforeStart)
        #expect(session.snapshot.actionEvents == eventsBeforeStart)

        try session.stepClock(seconds: 15)
        #expect(session.pendingActionControlsVisible)
        #expect(!session.pendingStartRequiresClockAdvance)
        #expect(session.canStartPendingAction)
        try session.startPending(firstToken)
        let focusExecution = try #require(session.currentActual)
        #expect(focusExecution.kind == .focus)
        #expect(focusExecution.startedAt == M3TransitionLabScenario.start.addingTimeInterval(15))

        try session.advanceToNextBoundary()
        let pending = try #require(session.currentPending)
        let pendingDetails = try #require(pending.askFirst)
        #expect(pending.occurrenceID == M3TransitionLabScenario.secondOccurrenceID)
        #expect(pendingDetails.continuingFocusExecutionID == focusExecution.executionID)
        #expect(session.currentActual?.executionID == focusExecution.executionID)
        #expect(session.snapshot.actualIntervals.filter { $0.kind == .focus }.count == 1)
        #expect(!session.executionHistory.contains { $0.kind == .rest })

        try session.stepClock(seconds: 15)
        let responseAt = session.now
        try session.startPending(try #require(session.pendingToken))
        let currentRest = try #require(session.currentActual)
        #expect(currentRest.kind == .rest)
        #expect(currentRest.plannedOccurrenceID == M3TransitionLabScenario.secondOccurrenceID)
        #expect(currentRest.startedAt == responseAt)
        let endedFocus = try #require(session.snapshot.actualIntervals.first {
            $0.executionID == focusExecution.executionID
        })
        #expect(endedFocus.endedAt == responseAt)
        #expect(session.snapshot.actualIntervals.filter { $0.kind == .focus }.count == 1)
        #expect(session.askFirstOutcomes.filter { $0.kind == .started }.count == 2)
    }

    @Test("Hide retains Pending and Actual while retry-off presentation stays hidden")
    func hideKeepsPendingWithoutVisibleActionsWhenRetryIsOff() throws {
        let session = try openSession(first: .focus, second: .rest, gap: .zero)
        defer { session.close() }

        try session.advanceToNextBoundary()
        let token = try #require(session.pendingToken)
        let openedIdle = try #require(session.currentActual)
        #expect(session.pendingActionControlsVisible)

        try session.hidePending(token)

        let hiddenPending = try #require(session.currentPending)
        let hiddenDetails = try #require(hiddenPending.askFirst)
        let actualAfterHide = session.snapshot.actualIntervals
        let hiddenEvents = session.snapshot.actionEvents
        #expect(hiddenPending.status == .awaitingDecision)
        #expect(hiddenDetails.promptState == .hiddenUntilFinalRetry)
        #expect(hiddenDetails.retryDelay == .off)
        #expect(session.pendingToken != nil)
        #expect(!session.pendingActionControlsVisible)
        #expect(!session.canStartPendingAction)
        #expect(session.currentActual == openedIdle)

        try session.stepClock(seconds: 60)
        #expect(session.currentPending == hiddenPending)
        #expect(session.snapshot.actionEvents == hiddenEvents)
        #expect(session.snapshot.actualIntervals == actualAfterHide)
        #expect(session.currentActual == openedIdle)
        #expect(!session.pendingActionControlsVisible)
    }

    @Test("positive-gap Ask First enters Idle at A.end and asks only when B starts")
    func positiveGapAsksAtNextStart() throws {
        let session = try openSession(first: .focus, second: .rest, gap: .short)
        defer { session.close() }

        try session.advanceToNextBoundary()
        try session.stepClock(seconds: 1)
        try session.startPending(try #require(session.pendingToken))
        let startedFocus = try #require(session.currentActual)
        #expect(startedFocus.kind == .focus)

        try session.advanceToNextBoundary()
        let gapIdle = try #require(session.currentActual)
        #expect(gapIdle.kind == .idle)
        let endedFocus = session.snapshot.actualIntervals.first {
            $0.executionID == startedFocus.executionID
        }
        #expect(gapIdle.startedAt == endedFocus?.endedAt)
        #expect(session.pendingToken == nil)

        try session.advanceToNextBoundary()
        let pending = try #require(session.currentPending)
        #expect(session.now == M3TransitionLabScenario.start.addingTimeInterval(4 * 60))
        #expect(pending.occurrenceID == M3TransitionLabScenario.secondOccurrenceID)
        #expect(pending.askFirst?.continuingFocusExecutionID == nil)
        #expect(session.currentActual?.executionID == gapIdle.executionID)
        #expect(session.currentActual?.startedAt == gapIdle.startedAt)
        #expect(!session.executionHistory.contains { $0.kind == .rest })
    }

    @Test("Rest-to-Focus auto-starts under the default asymmetric policy")
    func restToFocusAutomaticTransition() throws {
        let session = try openSession(first: .rest, second: .focus, gap: .zero)
        defer { session.close() }

        try session.advanceToNextBoundary()
        try session.stepClock(seconds: 1)
        try session.startPending(try #require(session.pendingToken))
        let firstRest = try #require(session.currentActual)
        #expect(firstRest.kind == .rest)

        try session.advanceToNextBoundary()
        let focus = try #require(session.currentActual)
        #expect(focus.kind == .focus)
        #expect(focus.plannedOccurrenceID == M3TransitionLabScenario.secondOccurrenceID)
        #expect(focus.startedAt == M3TransitionLabScenario.start.addingTimeInterval(3 * 60))
        #expect(session.snapshot.actualIntervals.first {
            $0.executionID == firstRest.executionID
        }?.endedAt == focus.startedAt)
        #expect(session.pendingToken == nil)
    }

    @Test("late first boundary is not replayed and its duplicate callback records nothing")
    func lateBoundaryDoesNotReplay() throws {
        let session = try openSession(first: .focus, second: .focus, gap: .long)
        defer { session.close() }
        session.setTransitionStrategy(.autoStart)
        let staleToken = try #require(session.activeDeadlineToken)
        let first = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3TransitionLabScenario.firstOccurrenceID
        })

        try session.jumpClock(to: first.startsAt.addingTimeInterval(1))
        session.fireStaleDeadline(token: staleToken)
        #expect(session.snapshot.actualIntervals.isEmpty)
        #expect(session.snapshot.actionReceipts.isEmpty)
        #expect(session.activeDeadlineToken == nil)
        #expect(session.nextScheduledBlock?.occurrenceID == M3TransitionLabScenario.secondOccurrenceID)
    }

    @Test("closing the A10 run removes its temporary repository")
    func closeRemovesTemporaryStore() throws {
        let session = try openSession(first: .focus, second: .rest, gap: .short)
        let temporaryRoot = URL(fileURLWithPath: session.storePath).deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: temporaryRoot.path))

        session.close()

        #expect(!FileManager.default.fileExists(atPath: temporaryRoot.path))
    }

    @MainActor
    private func openSession(
        first: M3PlanKind,
        second: M3PlanKind,
        gap: M3TransitionLabGap
    ) throws -> M3AutoStartLabSession {
        try M3AutoStartLabSession.openTransitionScenario(
            configuration: M3TransitionLabConfiguration(
                firstKind: first,
                secondKind: second,
                gap: gap
            )
        )
    }
}
#endif
