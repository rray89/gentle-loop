#if DEBUG
import Foundation
import SQLite3
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A15 Protected Rest isolated Lab", .serialized) @MainActor
struct M3ProtectedRestTests {
    @Test("Blocked-at-T delay has no fake Pending and Rest Now is atomic and replayable")
    func blockedDelayRestNowReplayAndReopen() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        let origin = try #require(session.currentActual)

        try session.signalProtectedApp()
        let delayed = try #require(session.protectedState)
        #expect(delayed.phase == .delayed)
        #expect(session.pending == nil)
        #expect(session.currentActual == origin)
        #expect(session.snapshot.actionReceipts.count == 1)

        let snapshotBeforeStart = try session.repository.loadSnapshot()
        let latestReceipt = try #require(snapshotBeforeStart.actionReceipts.last)
        let command = try JSONDecoder().decode(
            M3ProtectedRestTransitionCommand.self,
            from: latestReceipt.requestData
        )
        let decodedReceipt = try JSONDecoder().decode(
            M3ProtectedRestTransitionReceipt.self,
            from: latestReceipt.resultData
        )
        #expect(try session.repository.applyProtectedRestTransition(command: command) == decodedReceipt)
        #expect(try session.repository.loadSnapshot() == snapshotBeforeStart)

        try session.reopenRepository()
        #expect(session.clearCandidate == nil)
        #expect(try session.repository.loadSnapshot() == snapshotBeforeStart)
        #expect(try session.repository.applyProtectedRestTransition(command: command) == decodedReceipt)

        let changedReading = ClockReading(
            wallTime: command.reading.wallTime,
            continuousTime: ContinuousClockReading(
                scopeID: command.reading.continuousTime.scopeID,
                seconds: command.reading.continuousTime.seconds + 1
            )
        )
        let changedCommand = M3ProtectedRestTransitionCommand(
            operationID: command.operationID,
            reading: changedReading,
            observedAt: command.observedAt,
            configurationToken: command.configurationToken,
            expectedSessionRevision: command.expectedSessionRevision,
            expectedExecutionID: command.expectedExecutionID,
            expectedProtectedState: command.expectedProtectedState,
            expectedPending: command.expectedPending,
            effect: command.effect,
            replacementProtectedState: command.replacementProtectedState,
            pendingTransition: command.pendingTransition,
            openingActual: command.openingActual
        )
        #expect(throws: M3DataRepositoryError.duplicateOperationID) {
            try session.repository.applyProtectedRestTransition(command: changedCommand)
        }
        #expect(try session.repository.loadSnapshot() == snapshotBeforeStart)

        try session.restNow()
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
        let after = try session.repository.loadSnapshot()
        let beginDelay = try protectedCommand(.beginDelay, in: after)
        let startCommand = try protectedCommand(.startRest(source: .restNowOverride), in: after)
        #expect(beginDelay.reading.wallTime == startCommand.reading.wallTime)
        #expect(startCommand.expectedSessionRevision == beginDelay.expectedSessionRevision + 1)
        let started = try #require(after.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(started.kind == .rest)
        #expect(started.plannedOccurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID)
        #expect(started.startedAt == M3ProtectedRestLabScenario.start)
        #expect(try #require(after.actualIntervals.first(where: { $0.executionID == origin.executionID })).endedAt
            == M3ProtectedRestLabScenario.start)
        let outcome = try #require(M3ProtectedRestOutcomeEvent.all(in: after.actionEvents).first?.1)
        #expect(outcome.kind == .started)
        #expect(outcome.startSource == .restNowOverride)
        #expect(outcome.startedExecutionID == started.executionID)
        #expect(try M3AskFirstOutcomeEvent.all(in: after.actionEvents).isEmpty)
        #expect(try M3ProtectedRestState.current(in: after.actionEvents)?.phase == .resolved)
    }

    @Test("Gentle Loop cancels clear; 4.999 seconds fails and five seconds releases a real Ask")
    func clearGateAndAskRelease() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }

        #expect(session.pending == nil)
        try session.signalProtectedApp()
        #expect(session.pending == nil)
        try session.signalOtherNonProtectedApp()
        #expect(session.clearCandidate != nil)
        try session.signalGentleLoop()
        #expect(session.clearCandidate == nil)
        #expect(session.protectedState?.phase == .delayed)

        try session.signalOtherNonProtectedApp()
        let candidate = try #require(session.clearCandidate)
        try session.advanceClock(seconds: 4.999)
        #expect(session.clearCandidate?.token == candidate.token)
        #expect(session.protectedState?.phase == .delayed)
        #expect(session.pending == nil)
        try session.advanceClock(seconds: 0.001)

        let released = try #require(session.protectedState)
        let pending = try #require(session.pending)
        #expect(released.phase == .releasedToAsk)
        #expect(pending.status == .awaitingDecision)
        #expect(pending.generationID == released.generationID)
        #expect(pending.occurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID)
        #expect(pending.askFirst?.initialBoundary == M3ProtectedRestLabScenario.start.addingTimeInterval(5))
        #expect(pending.askFirst?.promptState == .visible)
        #expect(session.currentActual?.kind == .focus)
        #expect(session.protectedOutcomes.isEmpty)
    }

    @Test("Auto Start waits five seconds and starts Rest at the actual stable-clear time")
    func autoStartAfterStableClear() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .idle,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }

        let idle = try #require(session.currentActual)
        try session.signalProtectedApp()
        try session.signalOtherNonProtectedApp()
        try session.advanceClock(seconds: 5)

        let snapshot = try session.repository.loadSnapshot()
        let rest = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(rest.kind == .rest)
        #expect(rest.startedAt == M3ProtectedRestLabScenario.start.addingTimeInterval(5))
        #expect(rest.plannedOccurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID)
        #expect(snapshot.actualIntervals.first(where: { $0.executionID == idle.executionID })?.endedAt
            == rest.startedAt)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents) == nil)
        let outcome = try #require(M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents).first?.1)
        #expect(outcome.kind == .started)
        #expect(outcome.startSource == .autoAfterStableClear)
        #expect(outcome.resolvedAt == rest.startedAt)
        #expect(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).isEmpty)
    }

    @Test("Exactly 180 seconds remains eligible; 179.999 seconds locks automatic start")
    func threeMinuteBoundary() throws {
        let exactly = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { exactly.close() }
        try exactly.signalProtectedApp()
        let end = try #require(exactly.protectedState).occurrenceEndsAt
        try exactly.jumpClock(to: end.addingTimeInterval(-185))
        try exactly.signalOtherNonProtectedApp()
        try exactly.advanceClock(seconds: 5)
        #expect(exactly.protectedState?.phase == .resolved)
        #expect(exactly.protectedOutcomes.first?.kind == .started)

        let short = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { short.close() }
        try short.signalProtectedApp()
        let shortEnd = try #require(short.protectedState).occurrenceEndsAt
        try short.jumpClock(to: shortEnd.addingTimeInterval(-184.999))
        try short.signalOtherNonProtectedApp()
        try short.advanceClock(seconds: 5)
        #expect(short.protectedState?.phase == .suppressionLocked)
        #expect(short.protectedOutcomes.isEmpty)
        #expect(short.currentActual?.kind == .focus)
        try short.restNow()
        #expect(short.currentActual?.kind == .rest)
        #expect(short.protectedOutcomes.first?.kind == .started)
        #expect(short.protectedOutcomes.first?.startSource == .restNowOverride)
    }

    @Test("Idle resolves at Rest E while Focus persists through E and resolves at the next Focus")
    func originSpecificFinalization() throws {
        let idle = try M3ProtectedRestLabSession.openIsolated(
            origin: .idle,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { idle.close() }
        let idleExecutionID = try #require(idle.currentActual?.executionID)
        try idle.signalProtectedApp()
        let idleEnd = try #require(idle.protectedState).occurrenceEndsAt
        try idle.advanceClock(seconds: idleEnd.timeIntervalSince(idle.now))
        #expect(idle.protectedState?.phase == .resolved)
        #expect(idle.protectedOutcomes.first?.kind == .suppressedByProtectedApp)
        #expect(idle.currentActual?.executionID == idleExecutionID)
        #expect(idle.currentActual?.kind == .idle)

        let focus = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { focus.close() }
        let originalFocusID = try #require(focus.currentActual?.executionID)
        try focus.signalProtectedApp()
        let focusEnd = try #require(focus.protectedState).occurrenceEndsAt
        try focus.jumpClock(to: focusEnd)
        #expect(focus.protectedState?.phase == .delayed)
        #expect(focus.protectedOutcomes.isEmpty)
        #expect(focus.currentActual?.executionID == originalFocusID)
        let nextFocus = try #require(focus.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3ProtectedRestLabScenario.nextFocusID
        })
        try focus.advanceClock(seconds: nextFocus.startsAt.timeIntervalSince(focus.now))
        let snapshot = try focus.repository.loadSnapshot()
        let oldFocus = try #require(snapshot.actualIntervals.first(where: {
            $0.executionID == originalFocusID
        }))
        let newFocus = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(oldFocus.endedAt == nextFocus.startsAt)
        #expect(newFocus.kind == .focus)
        #expect(newFocus.executionID != originalFocusID)
        #expect(newFocus.plannedOccurrenceID == nextFocus.occurrenceID)
        #expect(focus.protectedOutcomes.first?.kind == .suppressedByProtectedApp)
    }

    @Test("Idle expiry remains ordered before a same-time lifecycle closure")
    func idleExpiryAndLifecycleAtSameTimestamp() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .idle,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        let idleExecutionID = try #require(session.currentActual?.executionID)
        try session.signalProtectedApp()
        let restEnd = try #require(session.protectedState).occurrenceEndsAt
        try session.advanceClock(seconds: restEnd.timeIntervalSince(session.now))
        let expiryCommand = try protectedCommand(.suppressAtIdleExpiry, in: session.repository.loadSnapshot())
        #expect(expiryCommand.reading.wallTime == restEnd)
        #expect(session.protectedState?.phase == .resolved)

        try session.simulateAway(isActive: true)
        let snapshot = try session.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.first(where: { $0.executionID == idleExecutionID })?.endedAt == restEnd)
        #expect(snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.kind == .away)
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("A later transaction cannot backdate an idle close ahead of Protected expiry")
    func backdatedIdleClosureIsRejectedLive() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .idle,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        let state = try #require(session.protectedState)
        try session.advanceClock(seconds: state.occurrenceEndsAt.timeIntervalSince(session.now))
        #expect(session.protectedState?.phase == .resolved)

        let before = try session.repository.loadSnapshot()
        let backdatedAt = state.occurrenceEndsAt.addingTimeInterval(-1)
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            _ = try session.repository.transitionActual(M3ActualTransition(
                operationID: UUID(),
                at: backdatedAt,
                start: M3ActualStart(executionID: UUID(), kind: .idle, plannedOccurrenceID: nil)
            ))
        }
        #expect(try session.repository.loadSnapshot() == before)
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("Tracking end closes both Focus and Idle origins without an open Actual")
    func trackingEndClosesOrigin() throws {
        for origin in [M3ProtectedRestLabOrigin.focus, .idle] {
            let session = try M3ProtectedRestLabSession.openIsolated(
                origin: origin,
                resolution: .trackingEnd,
                strategy: .askFirst(topology: .asymmetric, retryDelay: .off)
            )
            defer { session.close() }
            let originID = try #require(session.currentActual?.executionID)
            try session.signalProtectedApp()
            let end = try #require(session.protectedState).workday.endsAt
            try session.advanceClock(seconds: end.timeIntervalSince(session.now))
            let snapshot = try session.repository.loadSnapshot()
            #expect(snapshot.actualIntervals.first(where: { $0.executionID == originID })?.endedAt == end)
            #expect(snapshot.actualIntervals.first(where: { $0.endedAt == nil }) == nil)
            #expect(snapshot.runtime?.activeExecutionID == nil)
            #expect(session.protectedOutcomes.first?.kind == .suppressedByProtectedApp)
        }
    }

    @Test("Away at a shared timestamp atomically interrupts delay and wins without suppression")
    func awayWinsAndInterruptsDelay() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.offerAskFirstAtBoundary()
        let originalPending = try #require(session.pending)
        try session.signalProtectedApp()
        let at = try #require(session.protectedState).occurrenceEndsAt
        let reading = ClockReading(
            wallTime: at,
            continuousTime: session.reading.continuousTime
        )
        try session.simulateAway(isActive: true, at: reading)

        let snapshot = try session.repository.loadSnapshot()
        let state = try #require(try M3ProtectedRestState.current(in: snapshot.actionEvents))
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        #expect(state.phase == .interruptedByAway)
        #expect(state.generationID == originalPending.generationID)
        #expect(pending.status == .interruptedByAway)
        #expect(session.protectedOutcomes.isEmpty)
        #expect(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).isEmpty)
        #expect(snapshot.actualIntervals.first(where: { $0.executionID == state.originExecutionID })?.endedAt == at)
        #expect(session.currentActual?.kind == .away)
        #expect(throws: M3DataRepositoryError.staleProtectedRestTransition) {
            try session.restNow()
        }
    }

    @Test("Adjacent Rest is rejected by fixture admission before the isolated store is created")
    func adjacentRestAdmissionRejects() throws {
        #expect(throws: M3RuntimeActionServiceError.unsupportedScenario) {
            try M3ProtectedRestLabScenario.makeSnapshot(
                identity: UUID(),
                origin: .focus,
                resolution: .nextFocus,
                includeAdjacentRest: true
            )
        }
    }

    @Test("Focus and Idle origins can be delayed without manufacturing an Ask First card")
    func bothOriginsCanBeginWithoutPending() throws {
        let strategies: [M3ProtectedRestStrategy] = [
            .autoStart,
            .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes),
        ]
        for origin in [M3ProtectedRestLabOrigin.focus, .idle] {
            for strategy in strategies {
                let session = try M3ProtectedRestLabSession.openIsolated(
                    origin: origin,
                    resolution: .nextFocus,
                    strategy: strategy
                )
                defer { session.close() }
                let actual = try #require(session.currentActual)
                try session.signalProtectedApp()
                #expect(session.protectedState?.phase == .delayed)
                #expect(session.pending == nil)
                #expect(session.currentActual?.executionID == actual.executionID)
                #expect(session.protectedOutcomes.isEmpty)
            }
        }
    }

    @Test("Ask protection preserves its generation, initial boundary, and retry budget")
    func protectedExistingAskKeepsRetryClock() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }

        try session.offerAskFirstAtBoundary()
        let offered = try #require(session.pending)
        let offeredDetails = try #require(offered.askFirst)
        try session.signalProtectedApp()
        let hidden = try #require(session.pending)
        let hiddenDetails = try #require(hidden.askFirst)
        #expect(hidden.generationID == offered.generationID)
        #expect(hidden.revision == offered.revision + 1)
        #expect(hiddenDetails.initialBoundary == offeredDetails.initialBoundary)
        #expect(hiddenDetails.finalRetryAt == offeredDetails.finalRetryAt)
        #expect(hiddenDetails.promptState == .hiddenUntilFinalRetry)

        try session.signalOtherNonProtectedApp()
        try session.advanceClock(seconds: 5)
        let released = try #require(session.pending)
        #expect(released.generationID == offered.generationID)
        #expect(released.askFirst?.initialBoundary == offeredDetails.initialBoundary)
        #expect(released.askFirst?.finalRetryAt == offeredDetails.finalRetryAt)
        #expect(released.askFirst?.promptState == .hiddenUntilFinalRetry)

        try session.advanceClock(seconds: 5 * 60 - 5)
        let retried = try #require(session.pending)
        #expect(retried.generationID == offered.generationID)
        #expect(retried.askFirst?.initialBoundary == offeredDetails.initialBoundary)
        #expect(retried.askFirst?.finalRetryAt
            == offeredDetails.initialBoundary.addingTimeInterval(5 * 60))
        #expect(retried.askFirst?.promptState == .visible)
    }

    @Test("A no-op Begin Delay cannot leave a visible Ask First card actionable")
    func noOpBeginDelayCannotPreserveVisiblePending() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.offerAskFirstAtBoundary()

        let snapshot = try session.repository.loadSnapshot()
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        let details = try #require(pending.askFirst)
        let actual = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        let occurrence = try #require(snapshot.plannedOccurrences.first {
            $0.occurrenceID == pending.occurrenceID
        })
        let runtime = try #require(snapshot.runtime)
        let at = session.reading
        let state = M3ProtectedRestState(
            generationID: pending.generationID,
            revision: 0,
            occurrenceID: occurrence.occurrenceID,
            planRevision: occurrence.planRevision,
            occurrenceStartsAt: occurrence.startsAt,
            occurrenceEndsAt: occurrence.endsAt,
            workday: try #require(actual.workdaySnapshot),
            originExecutionID: actual.executionID,
            originKind: actual.kind,
            strategy: .askFirst(topology: details.topology, retryDelay: details.retryDelay),
            firstDelayedAt: at.wallTime,
            updatedAt: at.wallTime,
            protectedBundleIdentifier: "com.example.protected",
            protectionReason: "fixture protection",
            phase: .delayed
        )
        let command = M3ProtectedRestTransitionCommand(
            operationID: UUID(),
            reading: at,
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: actual.executionID,
            expectedProtectedState: nil,
            expectedPending: pending,
            effect: .beginDelay,
            replacementProtectedState: state,
            pendingTransition: M3PendingTransition(
                expected: pending, replacement: pending, eventID: nil
            )
        )
        let before = try session.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.repository.applyProtectedRestTransition(command: command)
        }
        #expect(try session.repository.loadSnapshot() == before)
    }

    @Test("An already-hidden Ask First card remains unchanged when protection returns")
    func hiddenBeginDelayKeepsPendingUnchanged() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.offerAskFirstAtBoundary()
        try session.signalProtectedApp()
        try session.removeSelectedProtection()
        try session.advanceClock(seconds: 5)
        #expect(session.protectedState?.phase == .releasedToAsk)
        let hiddenBefore = try #require(session.pending)
        #expect(hiddenBefore.askFirst?.promptState == .hiddenUntilFinalRetry)

        try session.signalProtectedApp()
        let snapshot = try session.repository.loadSnapshot()
        let state = try #require(try M3ProtectedRestState.current(in: snapshot.actionEvents))
        let command = try #require(snapshot.actionReceipts.compactMap {
            try? JSONDecoder().decode(M3ProtectedRestTransitionCommand.self, from: $0.requestData)
        }.first(where: {
            $0.effect == .beginDelay && $0.replacementProtectedState == state
        }))
        #expect(command.pendingTransition == nil)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents) == hiddenBefore)
        #expect(try M3ProtectedRestState.current(in: snapshot.actionEvents)?.phase == .delayed)
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("Release to Ask First cannot use a no-op Pending transition to skip its first card")
    func noOpReleaseToAskCannotSkipPendingCreation() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.signalProtectedApp()
        let snapshot = try session.repository.loadSnapshot()
        let state = try #require(try M3ProtectedRestState.current(in: snapshot.actionEvents))
        let runtime = try #require(snapshot.runtime)
        let at = session.reading
        let replacement = M3ProtectedRestState(
            generationID: state.generationID,
            revision: state.revision + 1,
            occurrenceID: state.occurrenceID,
            planRevision: state.planRevision,
            occurrenceStartsAt: state.occurrenceStartsAt,
            occurrenceEndsAt: state.occurrenceEndsAt,
            workday: state.workday,
            originExecutionID: state.originExecutionID,
            originKind: state.originKind,
            strategy: state.strategy,
            firstDelayedAt: state.firstDelayedAt,
            updatedAt: at.wallTime,
            protectedBundleIdentifier: state.protectedBundleIdentifier,
            protectionReason: state.protectionReason,
            phase: .releasedToAsk
        )
        let command = M3ProtectedRestTransitionCommand(
            operationID: UUID(),
            reading: at,
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: state.originExecutionID,
            expectedProtectedState: state,
            expectedPending: nil,
            effect: .releaseToAsk,
            replacementProtectedState: replacement,
            pendingTransition: M3PendingTransition(expected: nil, replacement: nil, eventID: nil)
        )
        let before = try session.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.repository.applyProtectedRestTransition(command: command)
        }
        #expect(try session.repository.loadSnapshot() == before)
    }

    @Test("After a legal release, ordinary A08 owns unanswered resolution at the next Focus")
    func releasedAskFirstOwnsNoResponse() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.signalOtherNonProtectedApp()
        try session.advanceClock(seconds: 5)
        let releasedState = try #require(session.protectedState)
        let releasedPending = try #require(session.pending)
        #expect(releasedState.phase == .releasedToAsk)
        #expect(releasedPending.status == .awaitingDecision)

        try session.advanceToNextResolution()
        let snapshot = try session.repository.loadSnapshot()
        let askOutcome = try #require(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).last?.1)
        #expect(askOutcome.generationID == releasedState.generationID)
        #expect(askOutcome.kind == .missedNoResponse)
        #expect(try M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents).isEmpty)
        #expect(try M3ProtectedRestState.current(in: snapshot.actionEvents)?.phase == .releasedToAsk)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)
        #expect(session.currentActual?.kind == .focus)
        #expect(session.currentActual?.plannedOccurrenceID == M3ProtectedRestLabScenario.nextFocusID)
    }

    @Test("A released card can start through ordinary A08 without inventing a Protected outcome")
    func releasedAskStartsThroughAskFirst() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.signalOtherNonProtectedApp()
        try session.advanceClock(seconds: 5)
        let state = try #require(session.protectedState)
        let pending = try #require(session.pending)
        try session.startReleasedAskRest()

        let snapshot = try session.repository.loadSnapshot()
        let askOutcome = try #require(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).last?.1)
        #expect(askOutcome.generationID == state.generationID)
        #expect(askOutcome.occurrenceID == state.occurrenceID)
        #expect(askOutcome.kind == .started)
        #expect(try M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents).isEmpty)
        #expect(try M3ProtectedRestState.current(in: snapshot.actionEvents)?.phase == .releasedToAsk)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)
        let rest = try #require(snapshot.actualIntervals.first(where: { $0.endedAt == nil }))
        #expect(rest.kind == .rest)
        #expect(rest.plannedOccurrenceID == state.occurrenceID)
        #expect(rest.startedAt == pending.updatedAt)
        let protectedRelease = try #require(snapshot.actionReceipts.compactMap {
            try? JSONDecoder().decode(M3ProtectedRestTransitionCommand.self, from: $0.requestData)
        }.first(where: { $0.effect == .releaseToAsk }))
        let askStart = try #require(snapshot.actionReceipts.compactMap {
            try? JSONDecoder().decode(M3AskFirstTransitionCommand.self, from: $0.requestData)
        }.first(where: { $0.effect == .start }))
        #expect(protectedRelease.reading.wallTime == askStart.reading.wallTime)
        let releaseReceipt = try protectedReceipt(for: protectedRelease, in: snapshot)
        #expect(askStart.expectedSessionRevision == releaseReceipt.sessionRevision)
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("Away after an Ask First winner preserves that finalized result")
    func awayAfterAskWinnerDoesNotRewriteDecision() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.signalOtherNonProtectedApp()
        try session.advanceClock(seconds: 5)
        try session.advanceToNextResolution()
        let beforeAway = try session.repository.loadSnapshot()
        let askOutcome = try #require(try M3AskFirstOutcomeEvent.all(in: beforeAway.actionEvents).last?.1)
        #expect(askOutcome.kind == .missedNoResponse)
        #expect(try M3ProtectedRestState.current(in: beforeAway.actionEvents)?.phase == .releasedToAsk)

        try session.advanceClock(seconds: 1)
        try session.simulateAway(isActive: true)
        let afterAway = try session.repository.loadSnapshot()
        #expect(try M3AskFirstOutcomeEvent.all(in: afterAway.actionEvents).last?.1 == askOutcome)
        #expect(try M3ProtectedRestState.all(in: afterAway.actionEvents).count
            == M3ProtectedRestState.all(in: beforeAway.actionEvents).count)
        #expect(try M3ProtectedRestState.current(in: afterAway.actionEvents)?.phase == .releasedToAsk)
        #expect(try M3ProtectedRestOutcomeEvent.all(in: afterAway.actionEvents).isEmpty)
        #expect(session.currentActual?.kind == .away)
    }

    @Test("A failed start rolls back all rows and survives repository reopen")
    func failedTransitionRollsBackAndReopens() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        let before = try session.repository.loadSnapshot()
        session.repository.failNextProtectedRestTransitionForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try session.restNow()
        }
        #expect(try session.repository.loadSnapshot() == before)
        try session.reopenRepository()
        #expect(try session.repository.loadSnapshot() == before)
        try session.restNow()
        #expect(session.currentActual?.kind == .rest)
        #expect(session.protectedOutcomes.count == 1)
    }

    @Test("Canceled clear callback and stale Rest Now cannot win after automatic start")
    func staleCallbacksCannotWin() throws {
        let cancelled = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { cancelled.close() }
        try cancelled.signalProtectedApp()
        try cancelled.signalOtherNonProtectedApp()
        let staleCandidate = try #require(cancelled.clearCandidate)
        try cancelled.signalGentleLoop()
        let beforeStaleCallback = try cancelled.repository.loadSnapshot()
        let callback = try cancelled.deliverStableClearCallback(candidateToken: staleCandidate.token)
        #expect(callback == .unchanged)
        #expect(try cancelled.repository.loadSnapshot() == beforeStaleCallback)
        #expect(cancelled.protectedState?.phase == .delayed)
        #expect(cancelled.protectedOutcomes.isEmpty)

        let raced = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { raced.close() }
        try raced.signalProtectedApp()
        let delayed = try #require(raced.protectedState)
        try raced.signalOtherNonProtectedApp()
        try raced.advanceClock(seconds: 5)
        let afterStart = try raced.repository.loadSnapshot()
        let staleRestNow = M3ProtectedRestRuntimeService(
            repository: raced.repository,
            strategy: .autoStart
        )
        #expect(throws: M3DataRepositoryError.staleProtectedRestTransition) {
            try staleRestNow.restNow(
                generationID: delayed.generationID,
                protectedRevision: delayed.revision,
                at: raced.reading
            )
        }
        #expect(try raced.repository.loadSnapshot() == afterStart)
        #expect(raced.protectedOutcomes.count == 1)
    }

    @Test("Remove starts a fresh clear gate and Rest Now at E is rejected")
    func removeProtectionAndExpiryBoundary() throws {
        let removed = try M3ProtectedRestLabSession.openIsolated(
            origin: .idle,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { removed.close() }
        try removed.signalProtectedApp()
        try removed.removeSelectedProtection()
        #expect(removed.clearCandidate != nil)
        try removed.advanceClock(seconds: 5)
        #expect(removed.currentActual?.kind == .rest)
        #expect(removed.protectedOutcomes.first?.startSource == .autoAfterStableClear)

        let atEnd = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { atEnd.close() }
        try atEnd.signalProtectedApp()
        let state = try #require(atEnd.protectedState)
        try atEnd.jumpClock(to: state.occurrenceEndsAt)
        let before = try atEnd.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.staleProtectedRestTransition) {
            try atEnd.restNow()
        }
        #expect(try atEnd.repository.loadSnapshot() == before)
        #expect(atEnd.protectedState?.phase == .delayed)
        #expect(atEnd.protectedOutcomes.isEmpty)
    }

    @Test("Removing protection uses the last injected foreground signal",
          arguments: ["gentleLoop", "unknown", "unavailable"])
    func removeProtectionDoesNotAssumeProtectedForeground(_ signal: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        switch signal {
        case "gentleLoop": try session.signalGentleLoop()
        case "unknown": try session.signalUnknown()
        default: try session.signalUnavailable()
        }

        try session.removeSelectedProtection()
        #expect(session.clearCandidate == nil)
        try session.advanceClock(seconds: 5)
        #expect(session.currentActual?.kind == .focus)
        #expect(session.protectedState?.phase == .delayed)
        #expect(session.protectedOutcomes.isEmpty)
    }

    @Test("Rest Now Actual remains auditable after a later Away closure")
    func restNowActualAuditAcceptsLaterAwayClosure() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.restNow()
        let rest = try #require(session.currentActual)
        try session.advanceClock(seconds: 1)
        try session.simulateAway(isActive: true)
        let snapshot = try session.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.first(where: { $0.executionID == rest.executionID })?.endedAt
            == session.now)
        #expect(snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.kind == .away)
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("Later Actual closures preserve protected transition audit identity")
    func protectedActualAuditAcceptsLaterAwayAndActualTransitions() throws {
        let automatic = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { automatic.close() }
        try automatic.signalProtectedApp()
        try automatic.signalOtherNonProtectedApp()
        try automatic.advanceClock(seconds: 5)
        #expect(automatic.currentActual?.kind == .rest)
        try automatic.advanceClock(seconds: 1)
        try automatic.simulateAway(isActive: true)
        try automatic.repository.validate()
        try automatic.reopenRepository()
        try automatic.repository.validate()

        let replacement = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { replacement.close() }
        try replacement.signalProtectedApp()
        try replacement.advanceToNextResolution()
        let protectedFocus = try #require(replacement.currentActual)
        #expect(protectedFocus.kind == .focus)
        try replacement.advanceClock(seconds: 1)
        try replacement.simulateAway(isActive: true)
        try replacement.repository.validate()
        try replacement.reopenRepository()
        try replacement.repository.validate()

        let transitioned = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { transitioned.close() }
        try transitioned.signalProtectedApp()
        try transitioned.advanceToNextResolution()
        let openedFocus = try #require(transitioned.currentActual)
        let at = transitioned.now.addingTimeInterval(1)
        _ = try transitioned.repository.transitionActual(M3ActualTransition(
            operationID: UUID(),
            at: at,
            start: M3ActualStart(executionID: UUID(), kind: .idle, plannedOccurrenceID: nil)
        ))
        #expect(try transitioned.repository.loadSnapshot().actualIntervals.first(where: {
            $0.executionID == openedFocus.executionID
        })?.endedAt == at)
        try transitioned.repository.validate()
        try transitioned.reopenRepository()
        try transitioned.repository.validate()
    }

    @Test("An equal-time unindexed Actual write is rejected before it can corrupt Protected history")
    func equalTimeUnindexedActualClosureIsRejected() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.reopenRepository()
        let at = session.now
        let before = try session.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            _ = try session.repository.transitionActual(M3ActualTransition(
                operationID: UUID(),
                at: at,
                start: M3ActualStart(executionID: UUID(), kind: .idle, plannedOccurrenceID: nil)
            ))
        }
        #expect(try session.repository.loadSnapshot() == before)
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("Reopen requires the receipt that owns a later Protected Rest close")
    func missingLaterActualClosingReceiptIsRejected() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.restNow()
        let closedAt = session.now.addingTimeInterval(1)
        let closeOperationID = UUID()
        _ = try session.repository.transitionActual(M3ActualTransition(
            operationID: closeOperationID,
            at: closedAt,
            start: nil
        ))
        try session.repository.validate()
        try session.reopenRepository()
        try session.repository.validate()

        try deleteActualTransitionReceiptOnly(in: session, operationID: closeOperationID)
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Retention accepts eligible Actual rows removed with Protected Rest receipts preserved")
    func expiredProtectedActualRowsCanBeRetained() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.restNow()
        let closedAt = session.now.addingTimeInterval(1)
        let closeOperationID = UUID()
        _ = try session.repository.transitionActual(M3ActualTransition(
            operationID: closeOperationID,
            at: closedAt,
            start: nil
        ))

        let prior = try session.repository.loadSnapshot()
        #expect(prior.actualIntervals.allSatisfy { $0.endedAt != nil })
        let cutoff = try #require(prior.actualIntervals.compactMap(\.endedAt).max())
            .addingTimeInterval(1)
        let retained = M3DataSnapshot(
            plannedOccurrences: prior.plannedOccurrences,
            actualIntervals: [],
            runtime: prior.runtime,
            quarantine: prior.quarantine,
            planDocuments: prior.planDocuments,
            reminderDocuments: prior.reminderDocuments,
            actionReceipts: prior.actionReceipts,
            lifecycleIntervals: prior.lifecycleIntervals,
            actionEvents: prior.actionEvents,
            deviceIdentities: prior.deviceIdentities,
            retentionState: M3RetentionState(
                historyClearedBefore: cutoff,
                sampledTimeZoneIdentifier: "America/Vancouver",
                configurationRevision: 1,
                resolutionCode: "iso-monday-first"
            ),
            planProposals: prior.planProposals
        )
        try CoreDataM3DataRepository.validateHistorySnapshot(retained)

        let withoutRetentionProof = M3DataSnapshot(
            plannedOccurrences: prior.plannedOccurrences,
            actualIntervals: [],
            runtime: prior.runtime,
            quarantine: prior.quarantine,
            planDocuments: prior.planDocuments,
            reminderDocuments: prior.reminderDocuments,
            actionReceipts: prior.actionReceipts,
            lifecycleIntervals: prior.lifecycleIntervals,
            actionEvents: prior.actionEvents,
            deviceIdentities: prior.deviceIdentities,
            planProposals: prior.planProposals
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try CoreDataM3DataRepository.validateHistorySnapshot(withoutRetentionProof)
        }

        let closeReceiptIndex = try #require(prior.actionReceipts.firstIndex(where: {
            $0.operationID == closeOperationID
        }))
        let closeReceipt = prior.actionReceipts[closeReceiptIndex]
        let closeCommand = try JSONDecoder().decode(
            M3ActualTransition.self,
            from: closeReceipt.requestData
        )
        let equalTimeClose = M3ActualTransition(
            operationID: closeCommand.operationID,
            at: try #require(prior.actualIntervals.first(where: { $0.kind == .rest })?.startedAt),
            start: closeCommand.start,
            runtimeContext: closeCommand.runtimeContext
        )
        var equalTimeReceipts = prior.actionReceipts
        equalTimeReceipts[closeReceiptIndex] = M3ActionReceipt(
            operationID: closeReceipt.operationID,
            requestData: try JSONEncoder().encode(equalTimeClose),
            resultData: closeReceipt.resultData
        )
        let equalTimeRetained = M3DataSnapshot(
            plannedOccurrences: prior.plannedOccurrences,
            actualIntervals: [],
            runtime: prior.runtime,
            quarantine: prior.quarantine,
            planDocuments: prior.planDocuments,
            reminderDocuments: prior.reminderDocuments,
            actionReceipts: equalTimeReceipts,
            lifecycleIntervals: prior.lifecycleIntervals,
            actionEvents: prior.actionEvents,
            deviceIdentities: prior.deviceIdentities,
            retentionState: retained.retentionState,
            planProposals: prior.planProposals
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try CoreDataM3DataRepository.validateHistorySnapshot(equalTimeRetained)
        }

        let startCommand = try protectedCommand(.startRest(source: .restNowOverride), in: retained)
        let opening = try #require(startCommand.openingActual)
        for corruption in ["reason", "workday"] {
            let changedOpening = M3ActualInterval(
                executionID: opening.executionID,
                kind: opening.kind,
                startedAt: opening.startedAt,
                endedAt: opening.endedAt,
                plannedOccurrenceID: opening.plannedOccurrenceID,
                provenanceKind: opening.provenanceKind,
                provenancePayload: opening.provenancePayload,
                reasonCode: corruption == "reason" ? "nativeTransition" : opening.reasonCode,
                evidencePayload: opening.evidencePayload,
                workdaySnapshot: corruption == "workday" ? nil : opening.workdaySnapshot
            )
            let changedCommand = copy(
                startCommand,
                expectedPending: startCommand.expectedPending,
                pendingTransition: startCommand.pendingTransition,
                openingActual: changedOpening
            )
            let changedReceipts = try retained.actionReceipts.map { receipt in
                guard receipt.operationID == startCommand.operationID else { return receipt }
                return M3ActionReceipt(
                    operationID: receipt.operationID,
                    requestData: try JSONEncoder().encode(changedCommand),
                    resultData: receipt.resultData
                )
            }
            #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
                try CoreDataM3DataRepository.validateHistorySnapshot(
                    replacingActionReceipts(in: retained, with: changedReceipts)
                )
            }
        }

        let priorTargetID = UUID()
        let priorTargetStart = M3ActualTransition(
            operationID: UUID(),
            at: startCommand.reading.wallTime.addingTimeInterval(-2),
            start: M3ActualStart(
                executionID: priorTargetID, kind: .rest,
                plannedOccurrenceID: startCommand.replacementProtectedState.occurrenceID
            )
        )
        let priorTargetClose = M3ActualTransition(
            operationID: UUID(),
            at: startCommand.reading.wallTime.addingTimeInterval(-1),
            start: nil
        )
        let priorTargetReceipts = retained.actionReceipts + [
            M3ActionReceipt(
                operationID: priorTargetStart.operationID,
                requestData: try JSONEncoder().encode(priorTargetStart),
                resultData: try JSONEncoder().encode(M3ActualTransitionResult(
                    endedExecutionID: nil, activeExecutionID: priorTargetID
                ))
            ),
            M3ActionReceipt(
                operationID: priorTargetClose.operationID,
                requestData: try JSONEncoder().encode(priorTargetClose),
                resultData: try JSONEncoder().encode(M3ActualTransitionResult(
                    endedExecutionID: priorTargetID, activeExecutionID: nil
                ))
            )
        ]
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try CoreDataM3DataRepository.validateHistorySnapshot(
                replacingActionReceipts(in: retained, with: priorTargetReceipts)
            )
        }

        try session.repository.install(retained)
        try session.reopenRepository()
        try session.repository.validate()
        let reopenedRetained = try session.repository.loadSnapshot()
        #expect(reopenedRetained.actualIntervals.isEmpty)
        #expect(reopenedRetained.retentionState == retained.retentionState)

        let delayCommand = try protectedCommand(.beginDelay, in: retained)
        let delayResult = try protectedReceipt(for: delayCommand, in: retained)
        let wrongExecutionID = UUID()
        let wrongOriginCommand = replacingExpectedExecutionID(
            in: delayCommand,
            with: wrongExecutionID
        )
        let wrongOriginResult = M3ProtectedRestTransitionReceipt(
            endedExecutionID: delayResult.endedExecutionID,
            activeExecutionID: wrongExecutionID,
            sessionRevision: delayResult.sessionRevision,
            generationID: delayResult.generationID,
            protectedRevision: delayResult.protectedRevision,
            protectedStateEventID: delayResult.protectedStateEventID,
            pendingEventID: delayResult.pendingEventID,
            pendingRevision: delayResult.pendingRevision,
            outcomeEventID: delayResult.outcomeEventID
        )
        try rewriteProtectedReceipt(
            in: session,
            command: wrongOriginCommand,
            receipt: wrongOriginResult
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Retention still audits actionable Pending closure when Actual rows were removed")
    func retainedProtectedRestStillAuditsPendingClosure() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.signalOtherNonProtectedApp()
        try session.advanceClock(seconds: 5)
        #expect(session.protectedState?.phase == .releasedToAsk)
        #expect(session.pending?.status == .awaitingDecision)

        try session.restNow()
        let closeOperationID = UUID()
        _ = try session.repository.transitionActual(M3ActualTransition(
            operationID: closeOperationID,
            at: session.now.addingTimeInterval(1),
            start: nil
        ))
        let prior = try session.repository.loadSnapshot()
        let cutoff = try #require(prior.actualIntervals.compactMap(\.endedAt).max())
            .addingTimeInterval(1)
        let retained = M3DataSnapshot(
            plannedOccurrences: prior.plannedOccurrences,
            actualIntervals: [],
            runtime: prior.runtime,
            quarantine: prior.quarantine,
            planDocuments: prior.planDocuments,
            reminderDocuments: prior.reminderDocuments,
            actionReceipts: prior.actionReceipts,
            lifecycleIntervals: prior.lifecycleIntervals,
            actionEvents: prior.actionEvents,
            deviceIdentities: prior.deviceIdentities,
            retentionState: M3RetentionState(
                historyClearedBefore: cutoff,
                sampledTimeZoneIdentifier: "America/Vancouver",
                configurationRevision: 1,
                resolutionCode: "iso-monday-first"
            ),
            planProposals: prior.planProposals
        )
        try CoreDataM3DataRepository.validateHistorySnapshot(retained)

        let startReceiptIndex = try #require(prior.actionReceipts.firstIndex { receipt in
            guard let command = try? JSONDecoder().decode(
                M3ProtectedRestTransitionCommand.self,
                from: receipt.requestData
            ) else { return false }
            return command.effect == .startRest(source: .restNowOverride)
        })
        let startReceipt = prior.actionReceipts[startReceiptIndex]
        let startCommand = try JSONDecoder().decode(
            M3ProtectedRestTransitionCommand.self,
            from: startReceipt.requestData
        )
        let startResult = try JSONDecoder().decode(
            M3ProtectedRestTransitionReceipt.self,
            from: startReceipt.resultData
        )
        let pendingTransition = try #require(startCommand.pendingTransition)
        let pendingEventID = try #require(pendingTransition.eventID)
        #expect(startCommand.expectedPending?.status == .awaitingDecision)
        #expect(pendingTransition.replacement?.status != .awaitingDecision)

        let omittedPendingCommand = M3ProtectedRestTransitionCommand(
            operationID: startCommand.operationID,
            reading: startCommand.reading,
            observedAt: startCommand.observedAt,
            configurationToken: startCommand.configurationToken,
            expectedSessionRevision: startCommand.expectedSessionRevision,
            expectedExecutionID: startCommand.expectedExecutionID,
            expectedProtectedState: startCommand.expectedProtectedState,
            expectedPending: startCommand.expectedPending,
            effect: startCommand.effect,
            replacementProtectedState: startCommand.replacementProtectedState,
            pendingTransition: nil,
            openingActual: startCommand.openingActual
        )
        let omittedPendingResult = M3ProtectedRestTransitionReceipt(
            endedExecutionID: startResult.endedExecutionID,
            activeExecutionID: startResult.activeExecutionID,
            sessionRevision: startResult.sessionRevision,
            generationID: startResult.generationID,
            protectedRevision: startResult.protectedRevision,
            protectedStateEventID: startResult.protectedStateEventID,
            pendingEventID: nil,
            pendingRevision: nil,
            outcomeEventID: startResult.outcomeEventID
        )
        var corruptedReceipts = prior.actionReceipts
        corruptedReceipts[startReceiptIndex] = M3ActionReceipt(
            operationID: startReceipt.operationID,
            requestData: try JSONEncoder().encode(omittedPendingCommand),
            resultData: try JSONEncoder().encode(omittedPendingResult)
        )
        let missingPendingEvent = M3DataSnapshot(
            plannedOccurrences: prior.plannedOccurrences,
            actualIntervals: [],
            runtime: prior.runtime,
            quarantine: prior.quarantine,
            planDocuments: prior.planDocuments,
            reminderDocuments: prior.reminderDocuments,
            actionReceipts: corruptedReceipts,
            lifecycleIntervals: prior.lifecycleIntervals,
            actionEvents: prior.actionEvents.filter { $0.eventID != pendingEventID },
            deviceIdentities: prior.deviceIdentities,
            retentionState: retained.retentionState,
            planProposals: prior.planProposals
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try CoreDataM3DataRepository.validateHistorySnapshot(missingPendingEvent)
        }
    }

    @Test("Protected origin identity matches its lifecycle opening receipt")
    func lifecycleOriginIdentityIsBoundToOpeningReceipt() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        let continuousTime = session.reading.continuousTime
        let returnedAt = M3ProtectedRestLabScenario.start.addingTimeInterval(-1)
        let awayReading = ClockReading(
            wallTime: returnedAt.addingTimeInterval(-1),
            continuousTime: continuousTime
        )
        let returnedReading = ClockReading(
            wallTime: returnedAt,
            continuousTime: continuousTime
        )
        try session.simulateAway(isActive: true, at: awayReading)
        try session.simulateAway(isActive: false, at: returnedReading)
        let lifecycleOpenedFocus = try #require(session.currentActual)
        #expect(lifecycleOpenedFocus.kind == .focus)
        session.clock.jump(to: M3ProtectedRestLabScenario.start)
        let beforeProtected = try session.repository.loadSnapshot()
        let lifecycleOwnsFocus = beforeProtected.actionReceipts.contains { receipt in
            guard let command = try? JSONDecoder().decode(
                M3LifecycleBoundaryCommand.self, from: receipt.requestData
            ), case let .replace(opening) = command.actualMutation else {
                return false
            }
            return opening?.executionID == lifecycleOpenedFocus.executionID
        }
        #expect(lifecycleOwnsFocus)

        try session.signalProtectedApp()
        try session.repository.validate()
        try session.reopenRepository()
        try mutateOpenFocusReasonCode(in: session)
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Automatic starts require Auto Start policy and 180 seconds remaining")
    func automaticStartPolicyAndRemainingTimeBoundary() throws {
        let eligible = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { eligible.close() }
        try eligible.signalProtectedApp()
        let state = try #require(eligible.protectedState)
        let exactBoundary = state.occurrenceEndsAt.addingTimeInterval(-180)
        let acceptedCommand = try automaticStartCommand(in: eligible, at: exactBoundary)
        _ = try eligible.repository.applyProtectedRestTransition(command: acceptedCommand)
        #expect(try eligible.repository.loadSnapshot().actualIntervals.contains(where: {
            $0.kind == .rest && $0.startedAt == exactBoundary
        }))

        let tooLate = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { tooLate.close() }
        try tooLate.signalProtectedApp()
        let lateState = try #require(tooLate.protectedState)
        let lateAt = lateState.occurrenceEndsAt.addingTimeInterval(-179.999)
        let rejectedLateCommand = try automaticStartCommand(in: tooLate, at: lateAt)
        let beforeLate = try tooLate.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try tooLate.repository.applyProtectedRestTransition(command: rejectedLateCommand)
        }
        #expect(try tooLate.repository.loadSnapshot() == beforeLate)

        let askFirst = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { askFirst.close() }
        try askFirst.signalProtectedApp()
        let askState = try #require(askFirst.protectedState)
        let rejectedPolicyCommand = try automaticStartCommand(
            in: askFirst,
            at: askState.occurrenceEndsAt.addingTimeInterval(-180)
        )
        let beforePolicy = try askFirst.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try askFirst.repository.applyProtectedRestTransition(command: rejectedPolicyCommand)
        }
        #expect(try askFirst.repository.loadSnapshot() == beforePolicy)
    }

    @Test("Reopen audit enforces prompt-only Begin Delay and keeps retry timing",
          arguments: ["closed", "retry"])
    func beginDelayPendingCorruptionIsRejected(_ corruption: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.offerAskFirstAtBoundary()
        try session.signalProtectedApp()
        try session.reopenRepository()
        let snapshot = try session.repository.loadSnapshot()
        let command = try protectedCommand(.beginDelay, in: snapshot)
        let transition = try #require(command.pendingTransition)
        let prior = try #require(transition.replacement)
        let details = try #require(prior.askFirst)
        let corruptedDetails = M3AskFirstPendingDetails(
            topology: details.topology,
            targetKind: details.targetKind,
            planRevision: details.planRevision,
            occurrenceStartsAt: details.occurrenceStartsAt,
            occurrenceEndsAt: details.occurrenceEndsAt,
            initialBoundary: details.initialBoundary,
            retryDelay: details.retryDelay,
            finalRetryAt: corruption == "retry"
                ? details.initialBoundary.addingTimeInterval(300) : details.finalRetryAt,
            promptState: details.promptState,
            continuingFocusExecutionID: details.continuingFocusExecutionID
        )
        let replacement = M3PendingPayload(
            generationID: prior.generationID,
            occurrenceID: prior.occurrenceID,
            status: corruption == "closed" ? .closed : prior.status,
            revision: prior.revision,
            createdAt: prior.createdAt,
            updatedAt: prior.updatedAt,
            askFirst: corruptedDetails
        )
        let alteredCommand = copy(
            command,
            expectedPending: command.expectedPending,
            pendingTransition: M3PendingTransition(
                expected: transition.expected,
                replacement: replacement,
                eventID: transition.eventID
            ),
            openingActual: command.openingActual
        )
        try rewritePendingEventAndProtectedReceipt(
            in: session,
            command: alteredCommand,
            replacementPending: replacement,
            replacementReceipt: nil
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Reopen audit rejects missing Pending close on start or suppression",
          arguments: ["start", "suppress", "noOpStart"])
    func missingPendingClosureIsRejected(_ resolution: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.offerAskFirstAtBoundary()
        try session.signalProtectedApp()
        if resolution == "start" || resolution == "noOpStart" {
            try session.restNow()
        } else {
            try session.advanceToNextResolution()
        }
        try session.reopenRepository()
        let snapshot = try session.repository.loadSnapshot()
        let effect: M3ProtectedRestTransitionEffect = resolution == "suppress"
            ? .suppressAtNextFocus
            : .startRest(source: .restNowOverride)
        let command = try protectedCommand(effect, in: snapshot)
        let transition = try #require(command.pendingTransition)
        let closed = try #require(transition.replacement)
        #expect(closed.status == .closed)
        let pendingTransition: M3PendingTransition? = resolution == "noOpStart"
            ? M3PendingTransition(
                expected: transition.expected,
                replacement: transition.expected,
                eventID: nil
            )
            : nil
        let alteredCommand = copy(
            command,
            expectedPending: command.expectedPending,
            pendingTransition: pendingTransition,
            openingActual: command.openingActual
        )
        let oldReceipt = try protectedReceipt(for: command, in: snapshot)
        let alteredReceipt = M3ProtectedRestTransitionReceipt(
            endedExecutionID: oldReceipt.endedExecutionID,
            activeExecutionID: oldReceipt.activeExecutionID,
            sessionRevision: oldReceipt.sessionRevision,
            generationID: oldReceipt.generationID,
            protectedRevision: oldReceipt.protectedRevision,
            protectedStateEventID: oldReceipt.protectedStateEventID,
            pendingEventID: nil,
            pendingRevision: nil,
            outcomeEventID: oldReceipt.outcomeEventID
        )
        try removePendingEventAndRewriteProtectedReceipt(
            in: session,
            generationID: closed.generationID,
            revision: closed.revision,
            command: alteredCommand,
            replacementReceipt: alteredReceipt
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Deleting only the Protected Pending receipt event invalidates reopen")
    func missingProtectedPendingEventIsRejected() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
        )
        defer { session.close() }
        try session.offerAskFirstAtBoundary()
        try session.signalProtectedApp()
        let snapshot = try session.repository.loadSnapshot()
        let command = try protectedCommand(.beginDelay, in: snapshot)
        let replacement = try #require(command.pendingTransition?.replacement)
        try session.reopenRepository()
        try deletePendingEventOnly(
            in: session,
            generationID: replacement.generationID,
            revision: replacement.revision
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Reopen audit binds the expected Actual execution to the Protected origin")
    func alteredExpectedExecutionIDIsRejected() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.reopenRepository()
        let snapshot = try session.repository.loadSnapshot()
        let command = try protectedCommand(.beginDelay, in: snapshot)
        let originalReceipt = try protectedReceipt(for: command, in: snapshot)
        let forgedExecutionID = UUID()
        let alteredCommand = replacingExpectedExecutionID(
            in: command, with: forgedExecutionID
        )
        let alteredReceipt = M3ProtectedRestTransitionReceipt(
            endedExecutionID: originalReceipt.endedExecutionID,
            activeExecutionID: forgedExecutionID,
            sessionRevision: originalReceipt.sessionRevision,
            generationID: originalReceipt.generationID,
            protectedRevision: originalReceipt.protectedRevision,
            protectedStateEventID: originalReceipt.protectedStateEventID,
            pendingEventID: originalReceipt.pendingEventID,
            pendingRevision: originalReceipt.pendingRevision,
            outcomeEventID: originalReceipt.outcomeEventID
        )
        try rewriteProtectedReceipt(
            in: session, command: alteredCommand, receipt: alteredReceipt
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Reopen audit rejects duplicate typed transaction commit revisions")
    func duplicateTypedSessionRevisionIsRejected() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.restNow()
        try session.reopenRepository()
        let snapshot = try session.repository.loadSnapshot()
        let command = try protectedCommand(
            .startRest(source: .restNowOverride), in: snapshot
        )
        let oldReceipt = try protectedReceipt(for: command, in: snapshot)
        let earlierRevision = command.expectedSessionRevision - 1
        #expect(earlierRevision >= 0)
        let alteredCommand = replacingExpectedSessionRevision(
            in: command, with: earlierRevision
        )
        let alteredReceipt = M3ProtectedRestTransitionReceipt(
            endedExecutionID: oldReceipt.endedExecutionID,
            activeExecutionID: oldReceipt.activeExecutionID,
            sessionRevision: earlierRevision + 1,
            generationID: oldReceipt.generationID,
            protectedRevision: oldReceipt.protectedRevision,
            protectedStateEventID: oldReceipt.protectedStateEventID,
            pendingEventID: oldReceipt.pendingEventID,
            pendingRevision: oldReceipt.pendingRevision,
            outcomeEventID: oldReceipt.outcomeEventID
        )
        try rewriteProtectedReceipt(
            in: session, command: alteredCommand, receipt: alteredReceipt
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Reopen audit rejects an Actual start boundary that differs from the receipt")
    func corruptedActualStartBoundaryIsRejected() throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: .focus,
            resolution: .nextFocus,
            strategy: .autoStart
        )
        defer { session.close() }
        try session.signalProtectedApp()
        try session.restNow()
        try session.reopenRepository()
        try mutateOpenRestStartedAt(in: session)
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    private func automaticStartCommand(
        in session: M3ProtectedRestLabSession,
        at: Date
    ) throws -> M3ProtectedRestTransitionCommand {
        let snapshot = try session.repository.loadSnapshot()
        let state = try #require(try M3ProtectedRestState.current(in: snapshot.actionEvents))
        let delayCommand = try #require(snapshot.actionReceipts.compactMap {
            try? JSONDecoder().decode(M3ProtectedRestTransitionCommand.self, from: $0.requestData)
        }.first(where: { $0.effect == .beginDelay }))
        let baseReading = session.reading
        let reading = ClockReading(
            wallTime: at,
            continuousTime: ContinuousClockReading(
                scopeID: baseReading.continuousTime.scopeID,
                seconds: baseReading.continuousTime.seconds + at.timeIntervalSince(baseReading.wallTime)
            )
        )
        let replacement = M3ProtectedRestState(
            generationID: state.generationID,
            revision: state.revision + 1,
            occurrenceID: state.occurrenceID,
            planRevision: state.planRevision,
            occurrenceStartsAt: state.occurrenceStartsAt,
            occurrenceEndsAt: state.occurrenceEndsAt,
            workday: state.workday,
            originExecutionID: state.originExecutionID,
            originKind: state.originKind,
            strategy: state.strategy,
            firstDelayedAt: state.firstDelayedAt,
            updatedAt: at,
            protectedBundleIdentifier: state.protectedBundleIdentifier,
            protectionReason: state.protectionReason,
            phase: .resolved
        )
        let opening = M3ActualInterval(
            executionID: UUID(),
            kind: .rest,
            startedAt: at,
            endedAt: nil,
            plannedOccurrenceID: state.occurrenceID,
            reasonCode: "m3.protectedRest.autoStart",
            workdaySnapshot: state.workday
        )
        return M3ProtectedRestTransitionCommand(
            operationID: UUID(),
            reading: reading,
            configurationToken: delayCommand.configurationToken,
            expectedSessionRevision: try #require(snapshot.runtime?.sessionRevision),
            expectedExecutionID: state.originExecutionID,
            expectedProtectedState: state,
            expectedPending: try M3PendingPayload.current(in: snapshot.actionEvents),
            effect: .startRest(source: .autoAfterStableClear),
            replacementProtectedState: replacement,
            openingActual: opening
        )
    }

    private func protectedCommand(
        _ effect: M3ProtectedRestTransitionEffect,
        in snapshot: M3DataSnapshot
    ) throws -> M3ProtectedRestTransitionCommand {
        try #require(snapshot.actionReceipts.compactMap {
            try? JSONDecoder().decode(M3ProtectedRestTransitionCommand.self, from: $0.requestData)
        }.last(where: { $0.effect == effect }))
    }

    private func replacingActionReceipts(
        in snapshot: M3DataSnapshot,
        with receipts: [M3ActionReceipt]
    ) -> M3DataSnapshot {
        M3DataSnapshot(
            plannedOccurrences: snapshot.plannedOccurrences,
            actualIntervals: snapshot.actualIntervals,
            runtime: snapshot.runtime,
            quarantine: snapshot.quarantine,
            planDocuments: snapshot.planDocuments,
            reminderDocuments: snapshot.reminderDocuments,
            actionReceipts: receipts,
            lifecycleIntervals: snapshot.lifecycleIntervals,
            actionEvents: snapshot.actionEvents,
            deviceIdentities: snapshot.deviceIdentities,
            retentionState: snapshot.retentionState,
            planProposals: snapshot.planProposals
        )
    }

    private func protectedReceipt(
        for command: M3ProtectedRestTransitionCommand,
        in snapshot: M3DataSnapshot
    ) throws -> M3ProtectedRestTransitionReceipt {
        let receipt = try #require(snapshot.actionReceipts.first {
            $0.operationID == command.operationID
        })
        return try JSONDecoder().decode(M3ProtectedRestTransitionReceipt.self, from: receipt.resultData)
    }

    private func copy(
        _ command: M3ProtectedRestTransitionCommand,
        expectedPending: M3PendingPayload?,
        pendingTransition: M3PendingTransition?,
        openingActual: M3ActualInterval?
    ) -> M3ProtectedRestTransitionCommand {
        M3ProtectedRestTransitionCommand(
            operationID: command.operationID,
            reading: command.reading,
            observedAt: command.observedAt,
            configurationToken: command.configurationToken,
            expectedSessionRevision: command.expectedSessionRevision,
            expectedExecutionID: command.expectedExecutionID,
            expectedProtectedState: command.expectedProtectedState,
            expectedPending: expectedPending,
            effect: command.effect,
            replacementProtectedState: command.replacementProtectedState,
            pendingTransition: pendingTransition,
            openingActual: openingActual
        )
    }

    private func replacingExpectedExecutionID(
        in command: M3ProtectedRestTransitionCommand,
        with expectedExecutionID: UUID
    ) -> M3ProtectedRestTransitionCommand {
        M3ProtectedRestTransitionCommand(
            format: command.format,
            version: command.version,
            operationID: command.operationID,
            reading: command.reading,
            observedAt: command.observedAt,
            configurationToken: command.configurationToken,
            expectedSessionRevision: command.expectedSessionRevision,
            expectedExecutionID: expectedExecutionID,
            expectedProtectedState: command.expectedProtectedState,
            expectedPending: command.expectedPending,
            effect: command.effect,
            replacementProtectedState: command.replacementProtectedState,
            pendingTransition: command.pendingTransition,
            openingActual: command.openingActual
        )
    }

    private func replacingExpectedSessionRevision(
        in command: M3ProtectedRestTransitionCommand,
        with expectedSessionRevision: Int
    ) -> M3ProtectedRestTransitionCommand {
        M3ProtectedRestTransitionCommand(
            format: command.format,
            version: command.version,
            operationID: command.operationID,
            reading: command.reading,
            observedAt: command.observedAt,
            configurationToken: command.configurationToken,
            expectedSessionRevision: expectedSessionRevision,
            expectedExecutionID: command.expectedExecutionID,
            expectedProtectedState: command.expectedProtectedState,
            expectedPending: command.expectedPending,
            effect: command.effect,
            replacementProtectedState: command.replacementProtectedState,
            pendingTransition: command.pendingTransition,
            openingActual: command.openingActual
        )
    }

    private func rewriteProtectedReceipt(
        in session: M3ProtectedRestLabSession,
        command: M3ProtectedRestTransitionCommand,
        receipt: M3ProtectedRestTransitionReceipt
    ) throws {
        let requestData = try JSONEncoder().encode(command)
        let resultData = try JSONEncoder().encode(receipt)
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                try updateProtectedReceipt(
                    database,
                    operationID: command.operationID,
                    requestData: requestData,
                    resultData: resultData
                )
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func rewritePendingEventAndProtectedReceipt(
        in session: M3ProtectedRestLabSession,
        command: M3ProtectedRestTransitionCommand,
        replacementPending: M3PendingPayload,
        replacementReceipt: M3ProtectedRestTransitionReceipt?
    ) throws {
        let requestData = try JSONEncoder().encode(command)
        let replacementData = try JSONEncoder().encode(replacementPending)
        let receiptData = try replacementReceipt.map { try JSONEncoder().encode($0) }
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                let eventRowID = try pendingRowID(
                    in: database,
                    generationID: replacementPending.generationID,
                    revision: replacementPending.revision
                )
                try updateBlob(
                    database,
                    table: "ZM3ACTIONEVENT",
                    column: "ZPAYLOAD",
                    rowID: eventRowID,
                    data: replacementData
                )
                try updateProtectedReceipt(
                    database,
                    operationID: command.operationID,
                    requestData: requestData,
                    resultData: receiptData
                )
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func removePendingEventAndRewriteProtectedReceipt(
        in session: M3ProtectedRestLabSession,
        generationID: UUID,
        revision: Int,
        command: M3ProtectedRestTransitionCommand,
        replacementReceipt: M3ProtectedRestTransitionReceipt
    ) throws {
        let requestData = try JSONEncoder().encode(command)
        let resultData = try JSONEncoder().encode(replacementReceipt)
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                let eventRowID = try pendingRowID(
                    in: database,
                    generationID: generationID,
                    revision: revision
                )
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(
                    database,
                    "DELETE FROM ZM3ACTIONEVENT WHERE Z_PK = ?",
                    -1,
                    &statement,
                    nil
                ) == SQLITE_OK, let statement else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                defer { sqlite3_finalize(statement) }
                guard sqlite3_bind_int64(statement, 1, eventRowID) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE,
                      sqlite3_changes(database) == 1 else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                try updateProtectedReceipt(
                    database,
                    operationID: command.operationID,
                    requestData: requestData,
                    resultData: resultData
                )
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func deletePendingEventOnly(
        in session: M3ProtectedRestLabSession,
        generationID: UUID,
        revision: Int
    ) throws {
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                let eventRowID = try pendingRowID(
                    in: database,
                    generationID: generationID,
                    revision: revision
                )
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(
                    database,
                    "DELETE FROM ZM3ACTIONEVENT WHERE Z_PK = ?",
                    -1,
                    &statement,
                    nil
                ) == SQLITE_OK, let statement else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                defer { sqlite3_finalize(statement) }
                guard sqlite3_bind_int64(statement, 1, eventRowID) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE,
                      sqlite3_changes(database) == 1 else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func mutateOpenRestStartedAt(in session: M3ProtectedRestLabSession) throws {
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                try execute(
                    database,
                    "UPDATE ZM3ACTUALINTERVAL SET ZSTARTEDAT = ZSTARTEDAT + 1 "
                        + "WHERE ZKIND = 'rest' AND ZENDEDAT IS NULL"
                )
                guard sqlite3_changes(database) == 1 else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func deleteActualTransitionReceiptOnly(
        in session: M3ProtectedRestLabSession,
        operationID: UUID
    ) throws {
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                var query: OpaquePointer?
                guard sqlite3_prepare_v2(
                    database,
                    "SELECT Z_PK, ZREQUESTDATA FROM ZM3ACTIONRECEIPT",
                    -1,
                    &query,
                    nil
                ) == SQLITE_OK, let query else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                defer { sqlite3_finalize(query) }
                var rowID: Int64?
                while sqlite3_step(query) == SQLITE_ROW {
                    guard let data = columnData(query, at: 1),
                          let command = try? JSONDecoder().decode(
                            M3ActualTransition.self, from: data
                          ), command.operationID == operationID else {
                        continue
                    }
                    rowID = sqlite3_column_int64(query, 0)
                    break
                }
                guard let rowID else {
                    throw M3DataRepositoryError.invalidProtectedRestTransition
                }
                var deletion: OpaquePointer?
                guard sqlite3_prepare_v2(
                    database,
                    "DELETE FROM ZM3ACTIONRECEIPT WHERE Z_PK = ?",
                    -1,
                    &deletion,
                    nil
                ) == SQLITE_OK, let deletion else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                defer { sqlite3_finalize(deletion) }
                guard sqlite3_bind_int64(deletion, 1, rowID) == SQLITE_OK,
                      sqlite3_step(deletion) == SQLITE_DONE,
                      sqlite3_changes(database) == 1 else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func mutateOpenFocusReasonCode(in session: M3ProtectedRestLabSession) throws {
        try withRawDatabase(session) { database in
            try execute(database, "BEGIN IMMEDIATE")
            do {
                try execute(
                    database,
                    "UPDATE ZM3ACTUALINTERVAL SET ZREASONCODE = 'forged.opening.identity' "
                        + "WHERE ZKIND = 'focus' AND ZENDEDAT IS NULL"
                )
                guard sqlite3_changes(database) == 1 else {
                    throw M3DataRepositoryError.storeUnavailable
                }
                try execute(database, "COMMIT")
            } catch {
                _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private func withRawDatabase<T>(
        _ session: M3ProtectedRestLabSession,
        body: (OpaquePointer) throws -> T
    ) throws -> T {
        let root = URL(fileURLWithPath: session.storePath).deletingLastPathComponent()
        return try M3AuthorityLock.withLock(at: root) {
            var database: OpaquePointer?
            guard sqlite3_open_v2(
                session.storePath,
                &database,
                SQLITE_OPEN_READWRITE,
                nil
            ) == SQLITE_OK, let database else {
                if let database { sqlite3_close(database) }
                throw M3DataRepositoryError.storeUnavailable
            }
            defer { sqlite3_close(database) }
            return try body(database)
        }
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw M3DataRepositoryError.storeUnavailable
        }
    }

    private func pendingRowID(
        in database: OpaquePointer,
        generationID: UUID,
        revision: Int
    ) throws -> Int64 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT Z_PK, ZPAYLOAD FROM ZM3ACTIONEVENT WHERE ZKIND = 'm3.pending.state.v1'",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw M3DataRepositoryError.storeUnavailable
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let data = columnData(statement, at: 1),
                  let pending = try? JSONDecoder().decode(M3PendingPayload.self, from: data) else {
                continue
            }
            if pending.generationID == generationID, pending.revision == revision {
                return sqlite3_column_int64(statement, 0)
            }
        }
        throw M3DataRepositoryError.invalidTypedPayload
    }

    private func updateBlob(
        _ database: OpaquePointer,
        table: String,
        column: String,
        rowID: Int64,
        data: Data
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "UPDATE \(table) SET \(column) = ? WHERE Z_PK = ?",
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw M3DataRepositoryError.storeUnavailable
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let bound = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), transient)
        }
        guard bound == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, rowID) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE,
              sqlite3_changes(database) == 1 else {
            throw M3DataRepositoryError.storeUnavailable
        }
    }

    private func updateProtectedReceipt(
        _ database: OpaquePointer,
        operationID: UUID,
        requestData: Data,
        resultData replacementResult: Data?
    ) throws {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT Z_PK, ZREQUESTDATA, ZRESULTDATA FROM ZM3ACTIONRECEIPT",
            -1,
            &query,
            nil
        ) == SQLITE_OK, let query else {
            throw M3DataRepositoryError.storeUnavailable
        }
        defer { sqlite3_finalize(query) }
        var rowID: Int64?
        var resultData: Data?
        while sqlite3_step(query) == SQLITE_ROW {
            guard let data = columnData(query, at: 1),
                  let command = try? JSONDecoder().decode(
                    M3ProtectedRestTransitionCommand.self,
                    from: data
                  ), command.operationID == operationID else {
                continue
            }
            rowID = sqlite3_column_int64(query, 0)
            resultData = columnData(query, at: 2)
            break
        }
        guard let rowID, let resultData = replacementResult ?? resultData else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }

        var update: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "UPDATE ZM3ACTIONRECEIPT SET ZREQUESTDATA = ?, ZRESULTDATA = ? WHERE Z_PK = ?",
            -1,
            &update,
            nil
        ) == SQLITE_OK, let update else {
            throw M3DataRepositoryError.storeUnavailable
        }
        defer { sqlite3_finalize(update) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let requestBound = requestData.withUnsafeBytes { bytes in
            sqlite3_bind_blob(update, 1, bytes.baseAddress, Int32(bytes.count), transient)
        }
        let resultBound = resultData.withUnsafeBytes { bytes in
            sqlite3_bind_blob(update, 2, bytes.baseAddress, Int32(bytes.count), transient)
        }
        guard requestBound == SQLITE_OK,
              resultBound == SQLITE_OK,
              sqlite3_bind_int64(update, 3, rowID) == SQLITE_OK,
              sqlite3_step(update) == SQLITE_DONE,
              sqlite3_changes(database) == 1 else {
            throw M3DataRepositoryError.storeUnavailable
        }
    }

    private func columnData(_ statement: OpaquePointer, at index: Int32) -> Data? {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return nil }
        return Data(bytes: bytes, count: count)
    }
}
#endif
