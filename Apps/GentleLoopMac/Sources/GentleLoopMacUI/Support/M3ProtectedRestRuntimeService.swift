#if DEBUG
import Foundation

import GentleLoopCore

enum M3ProtectedRestRuntimeResult: Equatable, Sendable {
    case signal(M3ProtectedRestSignalEffect)
    case delayed(M3ProtectedRestTransitionReceipt)
    case waitingForClear
    case suppressed(M3ProtectedRestTransitionReceipt)
    case locked(M3ProtectedRestTransitionReceipt)
    case releasedToAsk(M3ProtectedRestTransitionReceipt)
    case started(M3ProtectedRestTransitionReceipt)
    case unchanged
}

/// One serialized Debug/Lab owner for signal reduction, stable-clear timing,
/// explicit Rest Now, and Protected Rest boundary finalization.
@MainActor
final class M3ProtectedRestRuntimeService {
    private let repository: any M3DataRepository
    private let makeID: () -> UUID
    private let selectedStrategy: M3ProtectedRestStrategy
    private let fallbackTopology: M3AskFirstTopology
    private let fallbackRetryDelay: M3AskFirstRetryDelay
    private var policy = M3ProtectedRestPolicy()

    init(
        repository: any M3DataRepository,
        strategy: M3ProtectedRestStrategy,
        topology: M3AskFirstTopology = .asymmetric,
        retryDelay: M3AskFirstRetryDelay = .fiveMinutes,
        makeID: @escaping () -> UUID = UUID.init
    ) {
        self.repository = repository
        self.makeID = makeID
        selectedStrategy = strategy
        fallbackTopology = topology
        fallbackRetryDelay = retryDelay
    }

    var clearCandidate: M3ProtectedRestClearCandidate? { policy.clearCandidate }

    func observe(
        _ signal: M3ProtectedRestSignal,
        at reading: ClockReading
    ) throws -> M3ProtectedRestRuntimeResult {
        let snapshot = try repository.loadSnapshot()
        let state = try M3ProtectedRestState.current(in: snapshot.actionEvents)
        let selectedBundleIdentifier = state?.protectedBundleIdentifier

        if case let .protected(bundleIdentifier) = signal,
           !bundleIdentifier.isEmpty,
           selectedBundleIdentifier == nil || bundleIdentifier == selectedBundleIdentifier {
            if let state, state.protectedBundleIdentifier == bundleIdentifier, state.ownsDelay {
                policy.reset()
                return .signal(.latch(bundleIdentifier: bundleIdentifier))
            }
            if let delay = try beginDelay(
                protectedBundleIdentifier: bundleIdentifier,
                at: reading,
                snapshot: snapshot,
                expected: state
            ) {
                policy.reset()
                let delayedState = try M3ProtectedRestState.current(
                    in: repository.loadSnapshot().actionEvents
                )
                if let delayedState,
                   delayedState.occurrenceEndsAt.timeIntervalSince(reading.wallTime) < 180 {
                    if let locked = try lockSuppression(delayedState, at: reading) {
                        return .locked(locked)
                    }
                }
                return .delayed(delay)
            }
            policy.reset()
            return .signal(.ignored)
        }

        let effect = policy.observe(
            signal,
            selectedBundleIdentifier: selectedBundleIdentifier,
            protectedState: state,
            reading: reading,
            makeID: makeID
        )
        return .signal(effect)
    }

    /// Removing the selected app reclassifies that app as a qualifying
    /// non-protected signal only when it is currently frontmost. A Gentle Loop,
    /// unknown, unavailable, or unrelated Protected foreground does not start
    /// the clear timer.
    func removeSelectedProtection(
        currentForeground: M3ProtectedRestSignal,
        at reading: ClockReading
    ) throws -> M3ProtectedRestRuntimeResult {
        let snapshot = try repository.loadSnapshot()
        let state = try M3ProtectedRestState.current(in: snapshot.actionEvents)
        guard let selected = state?.protectedBundleIdentifier else { return .unchanged }
        let reclassified: M3ProtectedRestSignal
        switch currentForeground {
        case let .protected(bundleIdentifier) where bundleIdentifier == selected:
            reclassified = .otherNonProtected(bundleIdentifier: bundleIdentifier)
        case .gentleLoop:
            reclassified = .gentleLoop
        case let .otherNonProtected(bundleIdentifier):
            reclassified = .otherNonProtected(bundleIdentifier: bundleIdentifier)
        case .unknown:
            reclassified = .unknown
        case .unavailable:
            reclassified = .unavailable
        case .protected:
            reclassified = .unknown
        }
        let effect = policy.observe(
            reclassified,
            selectedBundleIdentifier: selected,
            protectedState: state,
            reading: reading,
            makeID: makeID
        )
        return .signal(effect)
    }

    func checkStableClear(
        candidateToken: UUID? = nil,
        at reading: ClockReading
    ) throws -> M3ProtectedRestRuntimeResult {
        guard let candidate = policy.clearCandidate,
              candidateToken == nil || candidate.token == candidateToken else {
            return .unchanged
        }
        let snapshot = try repository.loadSnapshot()
        guard let state = try M3ProtectedRestState.current(in: snapshot.actionEvents),
              state.ownsDelay,
              candidate.generationID == state.generationID,
              candidate.protectedRevision == state.revision else {
            policy.reset()
            return .unchanged
        }
        guard reading.continuousTime.scopeID == candidate.continuousScopeID else {
            policy.reset()
            return .unchanged
        }
        guard candidate.hasElapsed(at: reading) else {
            return .waitingForClear
        }

        let remaining = state.occurrenceEndsAt.timeIntervalSince(reading.wallTime)
        guard state.occurrenceStartsAt <= reading.wallTime,
              reading.wallTime < state.occurrenceEndsAt else {
            policy.reset()
            return .unchanged
        }
        guard remaining >= 180 else {
            policy.reset()
            if let receipt = try lockSuppression(state, at: reading) { return .locked(receipt) }
            return .unchanged
        }

        policy.reset()
        switch state.strategy {
        case .autoStart:
            return .started(try startRest(
                state,
                source: .autoAfterStableClear,
                at: reading,
                snapshot: snapshot
            ))
        case .askFirst:
            return .releasedToAsk(try releaseToAsk(state, at: reading, snapshot: snapshot))
        }
    }

    func lockAutomaticPathIfNeeded(
        at reading: ClockReading
    ) throws -> M3ProtectedRestRuntimeResult {
        let snapshot = try repository.loadSnapshot()
        guard let state = try M3ProtectedRestState.current(in: snapshot.actionEvents),
              state.phase == .delayed,
              reading.wallTime < state.occurrenceEndsAt,
              state.occurrenceEndsAt.timeIntervalSince(reading.wallTime) < 180 else {
            return .unchanged
        }
        guard let receipt = try lockSuppression(state, at: reading) else { return .unchanged }
        return .locked(receipt)
    }

    func restNow(
        generationID: UUID,
        protectedRevision: Int,
        at reading: ClockReading
    ) throws -> M3ProtectedRestTransitionReceipt {
        let snapshot = try repository.loadSnapshot()
        guard let state = try M3ProtectedRestState.current(in: snapshot.actionEvents),
              state.generationID == generationID,
              state.revision == protectedRevision,
              state.isUnresolved,
              state.occurrenceStartsAt <= reading.wallTime,
              reading.wallTime < state.occurrenceEndsAt else {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }
        policy.reset()
        return try startRest(state, source: .restNowOverride, at: reading, snapshot: snapshot)
    }

    /// Finalizes only delay-owned decisions. A released Ask First generation
    /// returns to the existing A08 no-response boundary policy.
    func finalizeScheduledBoundary(
        at observedReading: ClockReading
    ) throws -> M3ProtectedRestRuntimeResult {
        let snapshot = try repository.loadSnapshot()
        guard let state = try M3ProtectedRestState.current(in: snapshot.actionEvents),
              state.ownsDelay,
              let actual = snapshot.actualIntervals.first(where: { $0.endedAt == nil }),
              actual.executionID == state.originExecutionID,
              actual.kind == state.originKind,
              let workday = actual.workdaySnapshot,
              workday == state.workday else {
            return .unchanged
        }

        let observedAt = observedReading.wallTime
        if observedAt >= workday.endsAt {
            let effectiveReading = ClockReading(
                wallTime: workday.endsAt,
                continuousTime: observedReading.continuousTime
            )
            policy.reset()
            return .suppressed(try suppress(
                state,
                effect: .suppressAtTrackingEnd,
                at: effectiveReading,
                observedAt: observedAt > workday.endsAt ? observedAt : nil,
                snapshot: snapshot,
                openingActual: nil
            ))
        }

        guard observedAt >= state.occurrenceEndsAt else { return .unchanged }
        if state.originKind == .idle {
            let trackingEndWins = state.occurrenceEndsAt == workday.endsAt
            let effectiveReading = ClockReading(
                wallTime: state.occurrenceEndsAt,
                continuousTime: observedReading.continuousTime
            )
            policy.reset()
            return .suppressed(try suppress(
                state,
                effect: trackingEndWins ? .suppressAtTrackingEnd : .suppressAtIdleExpiry,
                at: effectiveReading,
                observedAt: observedAt > state.occurrenceEndsAt ? observedAt : nil,
                snapshot: snapshot,
                openingActual: nil
            ))
        }

        let nextFocus = snapshot.plannedOccurrences
            .filter {
                $0.kind == .focus
                    && $0.dateKey == workday.localDayKey
                    && $0.startsAt >= state.occurrenceEndsAt
                    && $0.startsAt < workday.endsAt
                    && $0.startsAt <= observedAt
                    && observedAt < $0.endsAt
            }
            .min(by: { $0.startsAt < $1.startsAt })
        if let nextFocus {
            let opening = M3ActualInterval(
                executionID: makeID(), kind: .focus,
                startedAt: observedAt, endedAt: nil,
                plannedOccurrenceID: nextFocus.occurrenceID,
                reasonCode: "m3.protectedRest.nextFocus",
                workdaySnapshot: workday
            )
            let reading = ClockReading(
                wallTime: observedAt,
                continuousTime: observedReading.continuousTime
            )
            policy.reset()
            return .suppressed(try suppress(
                state,
                effect: .suppressAtNextFocus,
                at: reading,
                observedAt: nil,
                snapshot: snapshot,
                openingActual: opening
            ))
        }
        return .unchanged
    }

    func resetVolatileState() {
        policy.reset()
    }

    private func beginDelay(
        protectedBundleIdentifier: String,
        at reading: ClockReading,
        snapshot: M3DataSnapshot,
        expected: M3ProtectedRestState?
    ) throws -> M3ProtectedRestTransitionReceipt? {
        guard let occurrence = Self.restOccurrence(at: reading.wallTime, in: snapshot.plannedOccurrences),
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              let actual = snapshot.actualIntervals.first(where: { $0.endedAt == nil }),
              actual.kind == .focus || actual.kind == .idle,
              let workday = actual.workdaySnapshot,
              workday.startsAt <= reading.wallTime,
              reading.wallTime < workday.endsAt,
              !snapshot.lifecycleIntervals.contains(where: { $0.endedAt == nil }),
              try !M3ScheduledRestResolution.hasFinalizedDecision(
                  for: occurrence.occurrenceID,
                  in: snapshot.actionEvents
              ) else {
            return nil
        }
        guard actual.kind != .focus || actual.startedAt <= reading.wallTime else {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }

        let currentPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let askPending = currentPending.flatMap { pending -> M3PendingPayload? in
            guard pending.status == .awaitingDecision,
                  pending.occurrenceID == occurrence.occurrenceID,
                  pending.askFirst?.targetKind == .rest else { return nil }
            return pending
        }
        if let currentPending, currentPending.status == .awaitingDecision,
           askPending == nil {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }

        let sameGeneration = expected?.phase == .releasedToAsk
            && expected?.occurrenceID == occurrence.occurrenceID
        let strategy: M3ProtectedRestStrategy
        if sameGeneration, let expected {
            strategy = expected.strategy
        } else if let details = askPending?.askFirst {
            strategy = .askFirst(topology: details.topology, retryDelay: details.retryDelay)
        } else {
            strategy = selectedStrategy
        }
        let generationID = sameGeneration
            ? expected!.generationID
            : (askPending?.generationID ?? makeID())
        let state = M3ProtectedRestState(
            generationID: generationID,
            revision: (expected?.revision ?? -1) + 1,
            occurrenceID: occurrence.occurrenceID,
            planRevision: occurrence.planRevision,
            occurrenceStartsAt: occurrence.startsAt,
            occurrenceEndsAt: occurrence.endsAt,
            workday: workday,
            originExecutionID: actual.executionID,
            originKind: actual.kind,
            strategy: strategy,
            firstDelayedAt: sameGeneration ? expected!.firstDelayedAt : reading.wallTime,
            updatedAt: reading.wallTime,
            protectedBundleIdentifier: protectedBundleIdentifier,
            protectionReason: "selected protected application",
            phase: .delayed
        )
        let pendingTransition: M3PendingTransition?
        if let pending = askPending, pending.generationID == generationID,
           let details = pending.askFirst {
            let hiddenState: M3AskFirstPromptState = details.finalRetryAt == nil
                ? .hiddenUntilFinalRetry : .hiddenAfterFinalRetry
            if details.promptState == hiddenState {
                pendingTransition = nil
            } else {
                let hiddenDetails = Self.copy(details, promptState: hiddenState)
                let replacement = M3PendingPayload(
                    generationID: pending.generationID,
                    occurrenceID: pending.occurrenceID,
                    status: .awaitingDecision,
                    revision: pending.revision + 1,
                    createdAt: pending.createdAt,
                    updatedAt: reading.wallTime,
                    askFirst: hiddenDetails
                )
                pendingTransition = M3PendingTransition(
                    expected: pending, replacement: replacement, eventID: nil
                )
            }
        } else {
            pendingTransition = nil
        }
        return try apply(
            replacement: state,
            effect: .beginDelay,
            reading: reading,
            snapshot: snapshot,
            pendingTransition: pendingTransition
        )
    }

    private func lockSuppression(
        _ state: M3ProtectedRestState,
        at reading: ClockReading
    ) throws -> M3ProtectedRestTransitionReceipt? {
        guard state.phase == .delayed,
              reading.wallTime < state.occurrenceEndsAt,
              state.occurrenceEndsAt.timeIntervalSince(reading.wallTime) < 180 else {
            return nil
        }
        let snapshot = try repository.loadSnapshot()
        let current = try M3ProtectedRestState.current(in: snapshot.actionEvents)
        guard current == state else { throw M3DataRepositoryError.staleProtectedRestTransition }
        let locked = Self.copy(state, revision: state.revision + 1,
                               updatedAt: reading.wallTime, phase: .suppressionLocked)
        return try apply(
            replacement: locked,
            effect: .lockSuppression,
            reading: reading,
            snapshot: snapshot
        )
    }

    private func releaseToAsk(
        _ state: M3ProtectedRestState,
        at reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3ProtectedRestTransitionReceipt {
        guard case let .askFirst(topology, retryDelay) = state.strategy else {
            throw M3DataRepositoryError.invalidProtectedRestTransition
        }
        let currentPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let pendingTransition: M3PendingTransition?
        if let currentPending, currentPending.status == .awaitingDecision {
            guard currentPending.generationID == state.generationID,
                  currentPending.occurrenceID == state.occurrenceID,
                  currentPending.askFirst?.targetKind == .rest else {
                throw M3DataRepositoryError.staleProtectedRestTransition
            }
            pendingTransition = nil
        } else {
            let details = M3AskFirstPendingDetails(
                topology: topology, targetKind: .rest,
                planRevision: state.planRevision,
                occurrenceStartsAt: state.occurrenceStartsAt,
                occurrenceEndsAt: state.occurrenceEndsAt,
                initialBoundary: reading.wallTime,
                retryDelay: retryDelay,
                promptState: .visible,
                continuingFocusExecutionID: state.originKind == .focus
                    ? state.originExecutionID : nil
            )
            let replacement = M3PendingPayload(
                generationID: state.generationID,
                occurrenceID: state.occurrenceID,
                status: .awaitingDecision,
                revision: (currentPending?.revision ?? -1) + 1,
                createdAt: reading.wallTime,
                updatedAt: reading.wallTime,
                askFirst: details
            )
            let operationID = makeID()
            pendingTransition = M3PendingTransition(
                expected: currentPending,
                replacement: replacement,
                eventID: M3ProtectedRestTransitionCommand.pendingEventIdentifier(for: operationID)
            )
            let released = Self.copy(state, revision: state.revision + 1,
                                     updatedAt: reading.wallTime, phase: .releasedToAsk)
            return try apply(
                replacement: released,
                effect: .releaseToAsk,
                reading: reading,
                snapshot: snapshot,
                pendingTransition: pendingTransition,
                operationID: operationID
            )
        }
        let released = Self.copy(state, revision: state.revision + 1,
                                 updatedAt: reading.wallTime, phase: .releasedToAsk)
        return try apply(
            replacement: released,
            effect: .releaseToAsk,
            reading: reading,
            snapshot: snapshot,
            pendingTransition: pendingTransition
        )
    }

    private func startRest(
        _ state: M3ProtectedRestState,
        source: M3ProtectedRestStartSource,
        at reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3ProtectedRestTransitionReceipt {
        let currentPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let pendingTransition = try Self.closePendingIfOwned(
            currentPending,
            generationID: state.generationID,
            occurrenceID: state.occurrenceID,
            at: reading.wallTime
        )
        let replacement = Self.copy(state, revision: state.revision + 1,
                                    updatedAt: reading.wallTime, phase: .resolved)
        let opening = M3ActualInterval(
            executionID: makeID(), kind: .rest,
            startedAt: reading.wallTime, endedAt: nil,
            plannedOccurrenceID: state.occurrenceID,
            reasonCode: source == .autoAfterStableClear
                ? "m3.protectedRest.autoStart" : "m3.protectedRest.restNow",
            workdaySnapshot: state.workday
        )
        return try apply(
            replacement: replacement,
            effect: .startRest(source: source),
            reading: reading,
            snapshot: snapshot,
            pendingTransition: pendingTransition,
            openingActual: opening
        )
    }

    private func suppress(
        _ state: M3ProtectedRestState,
        effect: M3ProtectedRestTransitionEffect,
        at reading: ClockReading,
        observedAt: Date?,
        snapshot: M3DataSnapshot,
        openingActual: M3ActualInterval?
    ) throws -> M3ProtectedRestTransitionReceipt {
        let currentPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let pendingTransition = try Self.closePendingIfOwned(
            currentPending,
            generationID: state.generationID,
            occurrenceID: state.occurrenceID,
            at: reading.wallTime
        )
        let replacement = Self.copy(state, revision: state.revision + 1,
                                    updatedAt: reading.wallTime, phase: .resolved)
        return try apply(
            replacement: replacement,
            effect: effect,
            reading: reading,
            observedAt: observedAt,
            snapshot: snapshot,
            pendingTransition: pendingTransition,
            openingActual: openingActual
        )
    }

    private func apply(
        replacement: M3ProtectedRestState,
        effect: M3ProtectedRestTransitionEffect,
        reading: ClockReading,
        observedAt: Date? = nil,
        snapshot: M3DataSnapshot,
        pendingTransition: M3PendingTransition? = nil,
        openingActual: M3ActualInterval? = nil,
        operationID: UUID? = nil
    ) throws -> M3ProtectedRestTransitionReceipt {
        let operationID = operationID ?? makeID()
        let runtime = try Self.requireRuntime(snapshot)
        let currentActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let expectedState = try M3ProtectedRestState.current(in: snapshot.actionEvents)
        let expectedPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let commandPendingTransition: M3PendingTransition?
        if let pendingTransition {
            let expectedEventID = pendingTransition.expected == pendingTransition.replacement
                ? nil : M3ProtectedRestTransitionCommand.pendingEventIdentifier(for: operationID)
            commandPendingTransition = M3PendingTransition(
                expected: pendingTransition.expected,
                replacement: pendingTransition.replacement,
                eventID: expectedEventID
            )
        } else {
            commandPendingTransition = nil
        }
        let command = M3ProtectedRestTransitionCommand(
            operationID: operationID,
            reading: reading,
            observedAt: observedAt,
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: currentActual?.executionID,
            expectedProtectedState: expectedState,
            expectedPending: expectedPending,
            effect: effect,
            replacementProtectedState: replacement,
            pendingTransition: commandPendingTransition,
            openingActual: openingActual
        )
        let receipt = try repository.applyProtectedRestTransition(command: command)
        policy.reset()
        return receipt
    }

    private static func closePendingIfOwned(
        _ pending: M3PendingPayload?,
        generationID: UUID,
        occurrenceID: UUID,
        at: Date
    ) throws -> M3PendingTransition? {
        guard let pending, pending.status == .awaitingDecision else { return nil }
        guard pending.generationID == generationID,
              pending.occurrenceID == occurrenceID else {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }
        let replacement = M3PendingPayload(
            generationID: pending.generationID,
            occurrenceID: pending.occurrenceID,
            status: .closed,
            revision: pending.revision + 1,
            createdAt: pending.createdAt,
            updatedAt: at,
            askFirst: pending.askFirst
        )
        return M3PendingTransition(expected: pending, replacement: replacement, eventID: nil)
    }

    private static func restOccurrence(
        at date: Date,
        in occurrences: [M3PlannedOccurrence]
    ) -> M3PlannedOccurrence? {
        occurrences.first(where: { $0.kind == .rest && $0.startsAt <= date && date < $0.endsAt })
    }

    private static func requireRuntime(_ snapshot: M3DataSnapshot) throws -> M3RuntimeState {
        guard let runtime = snapshot.runtime, runtime.session == nil, runtime.onboarding == nil else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        return runtime
    }

    private static func copy(
        _ state: M3ProtectedRestState,
        revision: Int? = nil,
        updatedAt: Date,
        phase: M3ProtectedRestPhase
    ) -> M3ProtectedRestState {
        M3ProtectedRestState(
            generationID: state.generationID,
            revision: revision ?? state.revision,
            occurrenceID: state.occurrenceID,
            planRevision: state.planRevision,
            occurrenceStartsAt: state.occurrenceStartsAt,
            occurrenceEndsAt: state.occurrenceEndsAt,
            workday: state.workday,
            originExecutionID: state.originExecutionID,
            originKind: state.originKind,
            strategy: state.strategy,
            firstDelayedAt: state.firstDelayedAt,
            updatedAt: updatedAt,
            protectedBundleIdentifier: state.protectedBundleIdentifier,
            protectionReason: state.protectionReason,
            phase: phase
        )
    }

    private static func copy(
        _ details: M3AskFirstPendingDetails,
        promptState: M3AskFirstPromptState
    ) -> M3AskFirstPendingDetails {
        M3AskFirstPendingDetails(
            topology: details.topology,
            targetKind: details.targetKind,
            planRevision: details.planRevision,
            occurrenceStartsAt: details.occurrenceStartsAt,
            occurrenceEndsAt: details.occurrenceEndsAt,
            initialBoundary: details.initialBoundary,
            retryDelay: details.retryDelay,
            finalRetryAt: details.finalRetryAt,
            promptState: promptState,
            continuingFocusExecutionID: details.continuingFocusExecutionID
        )
    }
}
#endif
