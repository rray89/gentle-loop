#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A08 Ask First runtime and persistence") @MainActor
struct M3AskFirstRuntimeServiceTests {
    @Test("Hide preserves the original retry boundary and Start records only the response time")
    func hideRetryStartAndReopen() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start

        guard case .persisted = try service.advance(
            at: fixture.reading(start), topology: .asymmetric, retryDelay: .fiveMinutes
        ) else { Issue.record("first Focus boundary should offer Ask First") ; return }
        let first = try #require(try M3PendingPayload.current(in: fixture.repository.loadSnapshot().actionEvents))
        #expect(first.occurrenceID == M3AskFirstLabScenario.focusA)
        try #expect(service.hidePending(
            expected: M3AskFirstPendingToken(first), at: fixture.reading(start.addingTimeInterval(60))
        ) != .unchanged)

        #expect(try service.advance(
            at: fixture.reading(start.addingTimeInterval(299)), topology: .asymmetric,
            retryDelay: .fiveMinutes
        ) == .unchanged)
        guard case .persisted = try service.advance(
            at: fixture.reading(start.addingTimeInterval(300)), topology: .asymmetric,
            retryDelay: .fiveMinutes
        ) else { Issue.record("one final retry should be persisted at the original deadline") ; return }
        let retried = try #require(try M3PendingPayload.current(in: fixture.repository.loadSnapshot().actionEvents))
        #expect(retried.askFirst?.initialBoundary == start)
        #expect(retried.askFirst?.finalRetryAt == start.addingTimeInterval(300))
        #expect(retried.askFirst?.promptState == .visible)

        let responseAt = start.addingTimeInterval(7 * 60)
        guard case .persisted = try service.startPending(
            expected: M3AskFirstPendingToken(retried), at: fixture.reading(responseAt)
        ) else {
            Issue.record("Start should persist an Actual interval")
            return
        }
        let snapshot = try fixture.repository.loadSnapshot()
        let focus = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(focus.kind == .focus)
        #expect(focus.plannedOccurrenceID == M3AskFirstLabScenario.focusA)
        #expect(focus.startedAt == responseAt)
        #expect(snapshot.actualIntervals.first(where: { $0.kind == .idle })?.endedAt == responseAt)
        let outcome = try #require(M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).first?.1)
        #expect(outcome.kind == .started)
        #expect(outcome.resolvedAt == responseAt)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)

        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == snapshot)
    }

    @Test("Adjacent unanswered Rests replace Pending while Focus stays continuous through the gap")
    func adjacentRestReplacementAndNextFocusBoundary() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start

        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .off)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(start.addingTimeInterval(60))
        )
        let focusID = try #require(fixture.repository.loadSnapshot().runtime?.activeExecutionID)
        let restBStart = start.addingTimeInterval(20 * 60)
        _ = try service.advance(at: fixture.reading(restBStart), topology: .asymmetric, retryDelay: .off)
        let pendingB = try #require(try M3PendingPayload.current(in: fixture.repository.loadSnapshot().actionEvents))
        #expect(pendingB.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(pendingB.askFirst?.continuingFocusExecutionID == focusID)

        let restCStart = start.addingTimeInterval(30 * 60)
        _ = try service.advance(at: fixture.reading(restCStart), topology: .asymmetric, retryDelay: .off)
        let afterC = try fixture.repository.loadSnapshot()
        let pendingC = try #require(try M3PendingPayload.current(in: afterC.actionEvents))
        #expect(pendingC.occurrenceID == M3AskFirstLabScenario.restC)
        #expect(pendingC.generationID != pendingB.generationID)
        #expect(pendingC.revision == pendingB.revision + 1)
        #expect(pendingC.updatedAt == restCStart)
        #expect(afterC.runtime?.activeExecutionID == focusID)
        #expect(afterC.actualIntervals.first(where: { $0.executionID == focusID })?.endedAt == nil)
        let bOutcome = try #require(M3AskFirstOutcomeEvent.all(in: afterC.actionEvents)
            .map(\.1).first(where: { $0.occurrenceID == M3AskFirstLabScenario.restB }))
        #expect(bOutcome.generationID == pendingB.generationID)
        #expect(bOutcome.kind == .missedNoResponse)
        #expect(bOutcome.resolvedAt == restCStart)

        let beforeLateBAction = try fixture.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.staleAskFirstTransition) {
            try service.startPending(expected: M3AskFirstPendingToken(pendingB),
                                     at: fixture.reading(restCStart.addingTimeInterval(1)))
        }
        #expect(try fixture.repository.loadSnapshot() == beforeLateBAction)

        let restCEnd = start.addingTimeInterval(40 * 60)
        #expect(try service.advance(
            at: fixture.reading(restCEnd.addingTimeInterval(5 * 60)), topology: .asymmetric,
            retryDelay: .off
        ) == .unchanged)
        #expect(try fixture.repository.loadSnapshot().runtime?.activeExecutionID == focusID)
        #expect(try fixture.repository.loadSnapshot().actualIntervals.first(where: {
            $0.executionID == focusID
        })?.endedAt == nil)

        let nextFocusStart = start.addingTimeInterval(50 * 60)
        _ = try service.advance(at: fixture.reading(nextFocusStart), topology: .asymmetric, retryDelay: .off)
        let closedBoundary = try fixture.repository.loadSnapshot()
        let outcomes = try M3AskFirstOutcomeEvent.all(in: closedBoundary.actionEvents)
            .map(\.1).filter { [M3AskFirstLabScenario.restB, M3AskFirstLabScenario.restC].contains($0.occurrenceID) }
        #expect(Set(outcomes.map(\.occurrenceID)) == Set([M3AskFirstLabScenario.restB, M3AskFirstLabScenario.restC]))
        #expect(outcomes.allSatisfy { $0.kind == .missedNoResponse })
        let oldFocus = try #require(closedBoundary.actualIntervals.first(where: { $0.executionID == focusID }))
        #expect(oldFocus.endedAt == nextFocusStart)
        let nextFocus = try #require(closedBoundary.actualIntervals.first(where: {
            $0.endedAt == nil
        }))
        #expect(nextFocus.kind == .focus)
        #expect(nextFocus.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        #expect(nextFocus.startedAt == nextFocusStart)
        #expect(nextFocus.executionID != focusID)
        #expect(try M3PendingPayload.current(in: closedBoundary.actionEvents)?.status == .closed)
    }

    @Test("Delayed B→D settlement records adjacent C atomically and replays from its receipt")
    func delayedAdjacentRestBatchRollbackReplayAndReopen() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let (_, focusID, pendingB) = try fixture.startFocusAndOfferRestB()
        let operationID = AskFirstFixture.id(94)
        let batch = try fixture.adjacentRestBatch(operationID: operationID)
        #expect(batch.map(\.occurrenceID) == [M3AskFirstLabScenario.restC])
        let at = M3AskFirstLabScenario.start.addingTimeInterval(50 * 60)
        let command = try fixture.closeAtNextFocusCommand(
            operationID: operationID, missedRestOccurrences: batch
        )
        let before = try fixture.repository.loadSnapshot()

        fixture.repository.failNextAskFirstTransitionForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try fixture.repository.applyAskFirstTransition(command: command)
        }
        #expect(try fixture.repository.loadSnapshot() == before)

        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == before)
        let receipt = try reopened.applyAskFirstTransition(command: command)
        #expect(receipt.additionalOutcomeEventIDs == command.additionalOutcomeEventIDs)
        let after = try reopened.loadSnapshot()
        #expect(try reopened.applyAskFirstTransition(command: command) == receipt)
        #expect(try reopened.loadSnapshot() == after)

        let outcomes = try M3AskFirstOutcomeEvent.all(in: after.actionEvents)
        let outcomeB = try #require(outcomes.first(where: { $0.1.occurrenceID == M3AskFirstLabScenario.restB }))
        let outcomeC = try #require(outcomes.first(where: { $0.1.occurrenceID == M3AskFirstLabScenario.restC }))
        #expect(outcomeB.1.generationID == pendingB.generationID)
        #expect(outcomeB.1.kind == .missedNoResponse)
        #expect(outcomeB.1.resolvedAt == M3AskFirstLabScenario.start.addingTimeInterval(30 * 60))
        #expect(outcomeC.1.generationID == batch[0].generationID)
        #expect(outcomeC.1.kind == .missedNoResponse)
        #expect(outcomeC.1.initialBoundary == batch[0].startsAt)
        #expect(outcomeC.1.resolvedAt == at)
        #expect(outcomeB.0.occurredAt == at)
        #expect(outcomeC.0.occurredAt == at)
        #expect(outcomes.count == 3)
        #expect(try M3PendingPayload.all(in: after.actionEvents).allSatisfy {
            $0.1.occurrenceID != M3AskFirstLabScenario.restC
        })
        let oldFocus = try #require(after.actualIntervals.first(where: { $0.executionID == focusID }))
        #expect(oldFocus.endedAt == at)
        let nextFocus = try #require(after.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(nextFocus.kind == .focus)
        #expect(nextFocus.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        #expect(nextFocus.startedAt == at)
        #expect(after.actualIntervals.allSatisfy { $0.plannedOccurrenceID != M3AskFirstLabScenario.restC })

        try reopened.shutdown()
        let recovered = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? recovered.shutdown() }
        #expect(try recovered.loadSnapshot() == after)
        #expect(try recovered.applyAskFirstTransition(command: command) == receipt)
    }

    @Test("Delayed Rest batch rejects omissions, tampering, and disconnected later Rests")
    func delayedRestBatchRejectsInvalidChains() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        _ = try fixture.startFocusAndOfferRestB()
        let before = try fixture.repository.loadSnapshot()
        let omittedID = AskFirstFixture.id(95)
        let omitted = try fixture.closeAtNextFocusCommand(
            operationID: omittedID, missedRestOccurrences: nil
        )
        #expect(throws: M3DataRepositoryError.staleAskFirstTransition) {
            try fixture.repository.applyAskFirstTransition(command: omitted)
        }
        #expect(try fixture.repository.loadSnapshot() == before)

        let tamperedID = AskFirstFixture.id(96)
        var tamperedBatch = try fixture.adjacentRestBatch(operationID: tamperedID)
        tamperedBatch[0] = M3AskFirstMissedRestOccurrence(
            generationID: tamperedBatch[0].generationID,
            occurrenceID: tamperedBatch[0].occurrenceID,
            planRevision: tamperedBatch[0].planRevision + 1,
            startsAt: tamperedBatch[0].startsAt,
            endsAt: tamperedBatch[0].endsAt
        )
        let tampered = try fixture.closeAtNextFocusCommand(
            operationID: tamperedID, missedRestOccurrences: tamperedBatch
        )
        #expect(throws: M3DataRepositoryError.staleAskFirstTransition) {
            try fixture.repository.applyAskFirstTransition(command: tampered)
        }
        #expect(try fixture.repository.loadSnapshot() == before)

        let disconnectedID = AskFirstFixture.id(97)
        var disconnectedBatch = try fixture.adjacentRestBatch(operationID: disconnectedID)
        let restF = try #require(before.plannedOccurrences.first {
            $0.occurrenceID == M3AskFirstLabScenario.restF
        })
        disconnectedBatch.append(M3AskFirstMissedRestOccurrence(
            generationID: M3AskFirstTransitionCommand.missedRestGenerationID(
                operationID: disconnectedID, index: 1
            ),
            occurrenceID: restF.occurrenceID,
            planRevision: restF.planRevision,
            startsAt: restF.startsAt,
            endsAt: restF.endsAt
        ))
        let disconnected = try fixture.closeAtNextFocusCommand(
            operationID: disconnectedID, missedRestOccurrences: disconnectedBatch
        )
        #expect(throws: M3DataRepositoryError.staleAskFirstTransition) {
            try fixture.repository.applyAskFirstTransition(command: disconnected)
        }
        #expect(try fixture.repository.loadSnapshot() == before)
    }

    @Test("Starting the replacement Rest ends Focus at the click time without backfill")
    func startReplacementRestAtCurrentTime() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .off)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(start.addingTimeInterval(60))
        )
        let focusID = try #require(fixture.repository.loadSnapshot().runtime?.activeExecutionID)
        let restBStart = start.addingTimeInterval(20 * 60)
        _ = try service.advance(at: fixture.reading(restBStart), topology: .asymmetric, retryDelay: .off)
        let restCStart = start.addingTimeInterval(30 * 60)
        _ = try service.advance(at: fixture.reading(restCStart), topology: .asymmetric, retryDelay: .off)

        let responseAt = restCStart.addingTimeInterval(5 * 60)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(responseAt)
        )
        let snapshot = try fixture.repository.loadSnapshot()
        let focus = try #require(snapshot.actualIntervals.first(where: { $0.executionID == focusID }))
        #expect(focus.endedAt == responseAt)
        let rest = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(rest.kind == .rest)
        #expect(rest.plannedOccurrenceID == M3AskFirstLabScenario.restC)
        #expect(rest.startedAt == responseAt)
        let outcomes = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
            .map(\.1).filter { $0.occurrenceID == M3AskFirstLabScenario.restB || $0.occurrenceID == M3AskFirstLabScenario.restC }
        #expect(outcomes.first(where: { $0.occurrenceID == M3AskFirstLabScenario.restB })?.kind == .missedNoResponse)
        #expect(outcomes.first(where: { $0.occurrenceID == M3AskFirstLabScenario.restC })?.kind == .started)
        #expect(outcomes.first(where: { $0.occurrenceID == M3AskFirstLabScenario.restC })?.resolvedAt == responseAt)
    }

    @Test("Ordinary Idle Pending expires at its occurrence end and the current next occurrence gets a fresh offer")
    func idlePendingExpiryDoesNotReplay() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .off)

        let now = start.addingTimeInterval(25 * 60)
        _ = try service.advance(at: fixture.reading(now), topology: .asymmetric, retryDelay: .off)
        let snapshot = try fixture.repository.loadSnapshot()
        let outcomes = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).map(\.1)
        let focusOutcome = try #require(outcomes.first(where: {
            $0.occurrenceID == M3AskFirstLabScenario.focusA
        }))
        #expect(focusOutcome.kind == .expiredNoResponse)
        #expect(focusOutcome.resolvedAt == start.addingTimeInterval(20 * 60))
        let current = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        #expect(current.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(current.askFirst?.initialBoundary == now)
        #expect(current.status == .awaitingDecision)
        #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.count == 1)
        #expect(snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.kind == .idle)
    }

    @Test("Manual sequence offers Rest F after starting Focus D and automatically switching to Focus E")
    func manualFocusDToEThenRestF() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .fiveMinutes)
        let dStart = start.addingTimeInterval(50 * 60)
        _ = try service.advance(at: fixture.reading(dStart), topology: .asymmetric, retryDelay: .fiveMinutes)
        _ = try service.startPending(expected: fixture.currentPendingToken(), at: fixture.reading(dStart))
        _ = try service.advance(at: fixture.reading(start.addingTimeInterval(60 * 60)), topology: .asymmetric, retryDelay: .fiveMinutes)
        _ = try service.advance(at: fixture.reading(start.addingTimeInterval(75 * 60)), topology: .asymmetric, retryDelay: .fiveMinutes)
        let snapshot = try fixture.repository.loadSnapshot()
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        #expect(pending.occurrenceID == M3AskFirstLabScenario.restF)
        #expect(pending.status == .awaitingDecision)
        #expect(pending.askFirst?.promptState == .visible)
        let focusE = try #require(snapshot.actualIntervals.first { $0.endedAt == nil })
        #expect(focusE.plannedOccurrenceID == M3AskFirstLabScenario.focusE)
        #expect(focusE.workdaySnapshot != nil)
        _ = try service.startPending(expected: fixture.currentPendingToken(), at: fixture.reading(start.addingTimeInterval(75 * 60)))
        _ = try service.advance(at: fixture.reading(start.addingTimeInterval(100 * 60)), topology: .asymmetric, retryDelay: .fiveMinutes)
        let resumed = try fixture.repository.loadSnapshot()
        #expect(resumed.actualIntervals.first { $0.endedAt == nil }?.plannedOccurrenceID == M3AskFirstLabScenario.focusG)
        #expect(resumed.actualIntervals.first { $0.endedAt == nil }?.workdaySnapshot == focusE.workdaySnapshot)
        _ = try service.advance(at: fixture.reading(start.addingTimeInterval(115 * 60)), topology: .asymmetric, retryDelay: .fiveMinutes)
        let next = try #require(try M3PendingPayload.current(in: fixture.repository.loadSnapshot().actionEvents))
        #expect(next.occurrenceID == M3AskFirstLabScenario.restH)
        #expect(next.status == .awaitingDecision)
        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try M3PendingPayload.current(in: reopened.loadSnapshot().actionEvents) == next)
    }

    @Test("Already-executed Focus→Focus confirms lightly by opening a new bound execution")
    func sameTypeFocusTransition() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .off)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(start.addingTimeInterval(1))
        )
        let firstFocusID = try #require(fixture.repository.loadSnapshot().runtime?.activeExecutionID)

        let nextFocusAt = start.addingTimeInterval(50 * 60)
        guard case .lightConfirmation = try service.advance(
            at: fixture.reading(nextFocusAt), topology: .asymmetric, retryDelay: .off
        ) else { Issue.record("same-type transition should produce only a light confirmation") ; return }
        let snapshot = try fixture.repository.loadSnapshot()
        let first = try #require(snapshot.actualIntervals.first(where: { $0.executionID == firstFocusID }))
        #expect(first.endedAt == nextFocusAt)
        let second = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(second.kind == .focus)
        #expect(second.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        #expect(second.startedAt == nextFocusAt)
        #expect(second.executionID != firstFocusID)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)
        let transition = try #require(transitionReceipt(for: M3AskFirstLabScenario.focusD, in: snapshot))
        let context = try #require(transition.runtimeContext)
        #expect(context.requestKind == .syncTrackedState)
        #expect(context.targetKind == .focus)
        #expect(context.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        #expect(context.expectedPredecessor == .execution(firstFocusID))
    }

    @Test("Already-executed Rest→Rest confirms lightly and keeps each execution separate")
    func sameTypeRestTransition() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .off)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(start.addingTimeInterval(1))
        )
        let restBStart = start.addingTimeInterval(20 * 60)
        _ = try service.advance(at: fixture.reading(restBStart), topology: .asymmetric, retryDelay: .off)
        let restBToken = try fixture.currentPendingToken()
        let restBStartedAt = restBStart.addingTimeInterval(1)
        _ = try service.startPending(expected: restBToken, at: fixture.reading(restBStartedAt))
        let restBID = try #require(fixture.repository.loadSnapshot().runtime?.activeExecutionID)

        let restCAt = start.addingTimeInterval(30 * 60)
        guard case .lightConfirmation = try service.advance(
            at: fixture.reading(restCAt), topology: .asymmetric, retryDelay: .off
        ) else { Issue.record("same-type transition should produce only a light confirmation") ; return }
        let snapshot = try fixture.repository.loadSnapshot()
        let first = try #require(snapshot.actualIntervals.first(where: { $0.executionID == restBID }))
        #expect(first.endedAt == restCAt)
        let second = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(second.kind == .rest)
        #expect(second.plannedOccurrenceID == M3AskFirstLabScenario.restC)
        #expect(second.startedAt == restCAt)
        #expect(second.executionID != restBID)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)
        let transition = try #require(transitionReceipt(for: M3AskFirstLabScenario.restC, in: snapshot))
        let context = try #require(transition.runtimeContext)
        #expect(context.requestKind == .syncTrackedState)
        #expect(context.targetKind == .rest)
        #expect(context.plannedOccurrenceID == M3AskFirstLabScenario.restC)
        #expect(context.expectedPredecessor == .execution(restBID))
    }

    @Test("Focus continuation closes at tracking end when the app resumes afterward")
    func focusPendingClosesAtTrackingEnd() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        let focusKStart = start.addingTimeInterval(170 * 60)
        _ = try service.advance(at: fixture.reading(focusKStart), topology: .asymmetric, retryDelay: .off)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(focusKStart.addingTimeInterval(60))
        )
        let focusID = try #require(fixture.repository.loadSnapshot().runtime?.activeExecutionID)
        let restLStart = start.addingTimeInterval(185 * 60)
        _ = try service.advance(at: fixture.reading(restLStart), topology: .asymmetric, retryDelay: .off)
        let resumedAt = M3AskFirstLabScenario.workdayEnd.addingTimeInterval(60)
        _ = try service.advance(at: fixture.reading(resumedAt), topology: .asymmetric, retryDelay: .off)

        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.first(where: { $0.executionID == focusID })?.endedAt == M3AskFirstLabScenario.workdayEnd)
        #expect(snapshot.runtime?.activeExecutionID == nil)
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        #expect(pending.status == .closed)
        #expect(pending.occurrenceID == M3AskFirstLabScenario.restL)
        let outcome = try #require(M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
            .map(\.1).first(where: { $0.occurrenceID == M3AskFirstLabScenario.restL }))
        #expect(outcome.kind == .missedNoResponse)
        #expect(outcome.resolvedAt == M3AskFirstLabScenario.workdayEnd)
    }

    @Test("Delayed tracking-end settles adjacent Rests at scheduled boundaries and preserves observation time")
    func delayedTrackingEndBatchKeepsObservationTime() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let (service, focusID, pendingB) = try fixture.startFocusAndOfferRestB()
        let resumedAt = M3AskFirstLabScenario.workdayEnd.addingTimeInterval(60)
        _ = try service.advance(at: fixture.reading(resumedAt), topology: .asymmetric, retryDelay: .off)

        let snapshot = try fixture.repository.loadSnapshot()
        let oldFocus = try #require(snapshot.actualIntervals.first(where: { $0.executionID == focusID }))
        #expect(oldFocus.endedAt == M3AskFirstLabScenario.workdayEnd)
        #expect(snapshot.runtime?.activeExecutionID == nil)
        let outcomes = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
        let outcomeB = try #require(outcomes.first(where: { $0.1.occurrenceID == M3AskFirstLabScenario.restB }))
        let outcomeC = try #require(outcomes.first(where: { $0.1.occurrenceID == M3AskFirstLabScenario.restC }))
        #expect(outcomeB.1.generationID == pendingB.generationID)
        #expect(outcomeB.1.resolvedAt == M3AskFirstLabScenario.start.addingTimeInterval(30 * 60))
        #expect(outcomeC.1.resolvedAt == M3AskFirstLabScenario.start.addingTimeInterval(50 * 60))
        #expect(outcomeB.0.occurredAt == resumedAt)
        #expect(outcomeC.0.occurredAt == resumedAt)
        #expect(try M3PendingPayload.all(in: snapshot.actionEvents).allSatisfy {
            $0.1.occurrenceID != M3AskFirstLabScenario.restC
        })
        #expect(snapshot.actualIntervals.allSatisfy { $0.plannedOccurrenceID != M3AskFirstLabScenario.restC })

        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == snapshot)
    }

    @Test("Away interrupts A08 Pending without rewriting its policy details or recording a missed outcome")
    func awayPreservesAskFirstPending() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let service = M3AskFirstRuntimeService(repository: fixture.repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: fixture.reading(start), topology: .asymmetric, retryDelay: .fiveMinutes)
        _ = try service.startPending(
            expected: fixture.currentPendingToken(), at: fixture.reading(start.addingTimeInterval(60))
        )
        let askAt = start.addingTimeInterval(20 * 60)
        _ = try service.advance(at: fixture.reading(askAt), topology: .asymmetric, retryDelay: .fiveMinutes)
        let pending = try #require(try M3PendingPayload.current(in: fixture.repository.loadSnapshot().actionEvents))
        let details = try #require(pending.askFirst)

        let runtimeActions = M3RuntimeActionService(
            repository: fixture.repository, admission: M3RuntimeActionService.a03Admission
        )
        let away = try M3AwayCoordinator(
            repository: fixture.repository,
            planSelector: ConfigurationM3AwayPlanSelector(
                repository: fixture.repository, fallbackTimeZone: M3AskFirstLabScenario.timeZone
            ),
            readClock: { fixture.reading(askAt.addingTimeInterval(60)) },
            applyRuntime: { try runtimeActions.apply($0) }
        )
        let awayAt = askAt.addingTimeInterval(60)
        let interruption = away.makeLabBoundary(
            change: .reasonsChanged(added: [.locked], removed: []),
            reading: fixture.reading(awayAt)
        )
        _ = try away.receive(interruption)

        let interrupted = try #require(try M3PendingPayload.current(in: fixture.repository.loadSnapshot().actionEvents))
        #expect(interrupted.status == .interruptedByAway)
        #expect(interrupted.generationID == pending.generationID)
        #expect(interrupted.revision == pending.revision + 1)
        #expect(interrupted.askFirst == details)
        #expect(try M3AskFirstOutcomeEvent.all(in: fixture.repository.loadSnapshot().actionEvents)
            .map(\.1)
            .allSatisfy { $0.occurrenceID != M3AskFirstLabScenario.restB && $0.kind != .missedNoResponse })

        let returnAt = awayAt.addingTimeInterval(60)
        let returned = away.makeLabBoundary(
            change: .reasonsChanged(added: [], removed: [.locked]),
            reading: fixture.reading(returnAt)
        )
        _ = try away.receive(returned)
        let recovered = try fixture.repository.loadSnapshot()
        #expect(try M3PendingPayload.current(in: recovered.actionEvents)?.status == .interruptedByAway)
        #expect(try M3AskFirstOutcomeEvent.all(in: recovered.actionEvents)
            .map(\.1)
            .allSatisfy { $0.occurrenceID != M3AskFirstLabScenario.restB && $0.kind != .missedNoResponse })
        #expect(recovered.actualIntervals.first(where: { $0.endedAt == nil })?.kind == .rest)
        #expect(recovered.actualIntervals.first(where: { $0.endedAt == nil })?.startedAt == returnAt)
    }

    @Test("Atomic transition rolls back, exact replay is idempotent, and invalid direct effects do not write")
    func atomicRollbackReplayAndDirectValidation() throws {
        let fixture = try AskFirstFixture()
        defer { fixture.remove() }
        try fixture.installScenario()
        let before = try fixture.repository.loadSnapshot()
        let command = try fixture.offerCommand(operationID: AskFirstFixture.id(90), openingReason: "m3.askFirst.pending")
        let commandJSON = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(command)
        ) as? [String: Any])
        #expect(commandJSON["observedMissedRestOccurrences"] == nil)
        #expect(commandJSON["observedAt"] == nil)
        let legacyCommandData = try JSONSerialization.data(withJSONObject: commandJSON)
        #expect(try JSONDecoder().decode(M3AskFirstTransitionCommand.self, from: legacyCommandData) == command)
        let legacyReceipt = M3AskFirstTransitionReceipt(
            endedExecutionID: nil, activeExecutionID: nil,
            pendingGenerationID: AskFirstFixture.id(92), pendingRevision: 0,
            outcomeEventID: nil, sessionRevision: 1
        )
        let receiptJSON = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(legacyReceipt)
        ) as? [String: Any])
        #expect(receiptJSON["additionalOutcomeEventIDs"] == nil)

        fixture.repository.failNextAskFirstTransitionForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try fixture.repository.applyAskFirstTransition(command: command)
        }
        #expect(try fixture.repository.loadSnapshot() == before)

        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == before)
        let first = try reopened.applyAskFirstTransition(command: command)
        let afterFirst = try reopened.loadSnapshot()
        #expect(try reopened.applyAskFirstTransition(command: command) == first)
        #expect(try reopened.loadSnapshot() == afterFirst)

        try reopened.shutdown()
        let invalidFixture = try AskFirstFixture()
        defer { invalidFixture.remove() }
        try invalidFixture.installScenario()
        let invalidBefore = try invalidFixture.repository.loadSnapshot()
        let invalid = try invalidFixture.offerCommand(
            operationID: AskFirstFixture.id(91), openingReason: "caller-chosen.invalid"
        )
        #expect(throws: M3DataRepositoryError.invalidActualInterval) {
            try invalidFixture.repository.applyAskFirstTransition(command: invalid)
        }
        #expect(try invalidFixture.repository.loadSnapshot() == invalidBefore)
    }

    private func transitionReceipt(
        for occurrenceID: UUID,
        in snapshot: M3DataSnapshot
    ) -> M3ActualTransition? {
        snapshot.actionReceipts.compactMap { receipt -> M3ActualTransition? in
            guard let transition = try? JSONDecoder().decode(
                M3ActualTransition.self, from: receipt.requestData
            ), transition.start?.plannedOccurrenceID == occurrenceID else {
                return nil
            }
            return transition
        }.first
    }
}

@MainActor
private struct AskFirstFixture {
    let root: URL
    let storeURL: URL
    let repository: CoreDataM3DataRepository
    private let scopeID = UUID()

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a08-askfirst-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storeURL = root.appending(path: "askfirst.sqlite")
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
    }

    func installScenario() throws {
        try repository.install(try M3AskFirstLabScenario.make(identity: Self.id(1)))
    }

    func reading(_ date: Date) -> ClockReading {
        ClockReading(
            wallTime: date,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: date.timeIntervalSince(M3AskFirstLabScenario.start)
            )
        )
    }

    func currentPendingToken() throws -> M3AskFirstPendingToken {
        let snapshot = try repository.loadSnapshot()
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        return M3AskFirstPendingToken(pending)
    }

    func startFocusAndOfferRestB() throws -> (M3AskFirstRuntimeService, UUID, M3PendingPayload) {
        let service = M3AskFirstRuntimeService(repository: repository)
        let start = M3AskFirstLabScenario.start
        _ = try service.advance(at: reading(start), topology: .asymmetric, retryDelay: .off)
        _ = try service.startPending(
            expected: currentPendingToken(), at: reading(start.addingTimeInterval(60))
        )
        let focusID = try #require(repository.loadSnapshot().runtime?.activeExecutionID)
        _ = try service.advance(
            at: reading(start.addingTimeInterval(20 * 60)), topology: .asymmetric, retryDelay: .off
        )
        let pending = try #require(try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents))
        #expect(pending.occurrenceID == M3AskFirstLabScenario.restB)
        return (service, focusID, pending)
    }

    func adjacentRestBatch(operationID: UUID) throws -> [M3AskFirstMissedRestOccurrence] {
        let snapshot = try repository.loadSnapshot()
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        let details = try #require(pending.askFirst)
        let original = try #require(snapshot.plannedOccurrences.first {
            $0.occurrenceID == pending.occurrenceID
        })
        let workdayEnd = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.workdaySnapshot?.endsAt)
        let ordered = snapshot.plannedOccurrences.sorted { $0.startsAt < $1.startsAt }
        var cursor = details.occurrenceEndsAt
        var result: [M3AskFirstMissedRestOccurrence] = []
        while cursor < workdayEnd,
              let next = ordered.first(where: { $0.startsAt == cursor }),
              next.kind == .rest, next.dateKey == original.dateKey {
            result.append(M3AskFirstMissedRestOccurrence(
                generationID: M3AskFirstTransitionCommand.missedRestGenerationID(
                    operationID: operationID, index: result.count
                ),
                occurrenceID: next.occurrenceID,
                planRevision: next.planRevision,
                startsAt: next.startsAt,
                endsAt: next.endsAt
            ))
            cursor = next.endsAt
        }
        return result
    }

    func closeAtNextFocusCommand(
        operationID: UUID,
        missedRestOccurrences: [M3AskFirstMissedRestOccurrence]?
    ) throws -> M3AskFirstTransitionCommand {
        let snapshot = try repository.loadSnapshot()
        let runtime = try #require(snapshot.runtime)
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        let at = M3AskFirstLabScenario.start.addingTimeInterval(50 * 60)
        let occurrence = try #require(snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AskFirstLabScenario.focusD
        })
        let active = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        let details = try #require(pending.askFirst)
        let closed = M3PendingPayload(
            generationID: pending.generationID, occurrenceID: pending.occurrenceID,
            status: .closed, revision: pending.revision + 1,
            createdAt: pending.createdAt, updatedAt: at, askFirst: details
        )
        let opening = M3ActualInterval(
            executionID: UUID(), kind: .focus, startedAt: at, endedAt: nil,
            plannedOccurrenceID: occurrence.occurrenceID,
            reasonCode: "m3.askFirst.nextFocus", workdaySnapshot: active.workdaySnapshot
        )
        return M3AskFirstTransitionCommand(
            operationID: operationID, reading: reading(at),
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: active.executionID,
            expectedPending: pending, replacementPending: closed,
            effect: .closeAtNextFocus, openingActual: opening,
            observedMissedRestOccurrences: missedRestOccurrences
        )
    }

    func offerCommand(operationID: UUID, openingReason: String) throws -> M3AskFirstTransitionCommand {
        let snapshot = try repository.loadSnapshot()
        let runtime = try #require(snapshot.runtime)
        let occurrence = try #require(snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AskFirstLabScenario.focusA
        })
        let day = try #require(SelectedDayPlanDate(iso8601Date: occurrence.dateKey))
        let zone = try #require(TimeZone(identifier: occurrence.anchorTimeZoneIdentifier))
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        let window = try #require(try configuration.workWindow(on: day, fallbackTimeZone: zone))
        let workday = M3WorkdaySnapshot(
            ruleID: window.ruleID, ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey, startsAt: window.startAt,
            endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier
        )
        let at = occurrence.startsAt
        let details = M3AskFirstPendingDetails(
            topology: .asymmetric, targetKind: .focus, planRevision: occurrence.planRevision,
            occurrenceStartsAt: occurrence.startsAt, occurrenceEndsAt: occurrence.endsAt,
            initialBoundary: at, retryDelay: .fiveMinutes
        )
        let pending = M3PendingPayload(
            generationID: Self.id(92), occurrenceID: occurrence.occurrenceID,
            status: .awaitingDecision, revision: 0, createdAt: at, updatedAt: at,
            askFirst: details
        )
        let opening = M3ActualInterval(
            executionID: Self.id(93), kind: .idle, startedAt: at, endedAt: nil,
            plannedOccurrenceID: nil, reasonCode: openingReason, workdaySnapshot: workday
        )
        return M3AskFirstTransitionCommand(
            operationID: operationID, reading: reading(at),
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: nil, expectedPending: nil,
            replacementPending: pending, effect: .offer, openingActual: opening
        )
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

    static func id(_ value: UInt64) -> UUID {
        UUID(uuidString: String(format: "A0810000-0000-0000-0000-%012llX", value))!
    }
}
#endif
