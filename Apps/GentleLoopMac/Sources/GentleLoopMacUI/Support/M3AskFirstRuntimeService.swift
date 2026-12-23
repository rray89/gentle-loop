#if DEBUG
import Foundation

import GentleLoopCore

enum M3AskFirstStep: Equatable, Sendable {
    case dayBoundary(M3DayBoundaryReceipt)
    case persisted(M3AskFirstTransitionReceipt)
    case automaticTransition(M3ActualTransitionResult)
    case lightConfirmation(M3ActualTransitionResult)
    case unchanged
}

struct M3AskFirstPendingToken: Equatable, Sendable {
    let generationID: UUID
    let occurrenceID: UUID
    let revision: Int

    init(_ pending: M3PendingPayload) {
        generationID = pending.generationID
        occurrenceID = pending.occurrenceID
        revision = pending.revision
    }
}

/// A08's isolated Lab policy owner. Every user-visible Pending change goes
/// through the repository's single atomic command; ordinary asymmetric
/// Rest-to-Focus auto-start reuses the established runtime transition seam.
struct M3AskFirstRuntimeService: Sendable {
    private let repository: any M3DataRepository
    private let makeID: @Sendable () -> UUID
    private let admission: M3RuntimeScenarioAdmissionProvider
    private let dayBoundaryOwner = M3DayBoundaryOperationOwner()

    init(
        repository: any M3DataRepository,
        makeID: @escaping @Sendable () -> UUID = UUID.init,
        admission: @escaping M3RuntimeScenarioAdmissionProvider = M3RuntimeActionService.a08Admission
    ) {
        self.repository = repository
        self.makeID = makeID
        self.admission = admission
    }

    func advance(
        at reading: ClockReading,
        topology: M3AskFirstTopology,
        retryDelay: M3AskFirstRetryDelay
    ) throws -> M3AskFirstStep {
        let snapshot = try repository.loadSnapshot()
        guard let runtime = snapshot.runtime, runtime.session == nil, runtime.onboarding == nil,
              reading.wallTime.timeIntervalSinceReferenceDate.isFinite else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let now = reading.wallTime
        let currentActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let currentPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let protectedState = try M3ProtectedRestState.current(in: snapshot.actionEvents)

        // Day ownership precedes same-day Pending expiry/adjacency. The
        // repository closes and enters in one commit, including Idle + Pending.
        if dayBoundaryOwner.hasUnacknowledgedOperation
            || (currentActual?.workdaySnapshot.map { now >= $0.endsAt } == true
                && currentActual?.kind != .away) {
            if let receipt = try dayBoundaryOwner.advance(repository: repository, at: reading,
                globalPolicy: .askFirst, topology: topology, retryDelay: retryDelay) {
                return .dayBoundary(receipt)
            }
        }

        if protectedState?.ownsDelay == true {
            return .unchanged
        }

        if let currentPending, currentPending.status == .awaitingDecision,
           let details = currentPending.askFirst {
            if details.continuingFocusExecutionID != nil,
               currentActual?.kind == .focus,
               currentActual?.executionID == details.continuingFocusExecutionID {
                if let workday = currentActual?.workdaySnapshot,
                   now >= workday.endsAt {
                    return try closeAtTrackingEnd(
                        currentPending, workdayEnd: workday.endsAt,
                        reading: reading, snapshot: snapshot
                    )
                }
                if let adjacentRest = snapshot.plannedOccurrences.first(where: {
                    $0.kind == .rest && $0.startsAt == details.occurrenceEndsAt
                        && now >= $0.startsAt && now < $0.endsAt
                }) {
                    return try replaceWithAdjacentRest(
                        currentPending, occurrence: adjacentRest, reading: reading,
                        snapshot: snapshot
                    )
                }
                if let nextFocus = snapshot.plannedOccurrences.first(where: {
                    $0.kind == .focus && $0.startsAt >= details.occurrenceEndsAt
                        && now >= $0.startsAt && now < $0.endsAt
                }) {
                    return try closeAtNextFocus(
                        currentPending, occurrence: nextFocus, reading: reading,
                        snapshot: snapshot
                    )
                }
            } else if details.continuingFocusExecutionID == nil,
                      now >= details.occurrenceEndsAt {
                let result = try expireIdlePending(
                    currentPending,
                    reading: readingAt(details.occurrenceEndsAt, basedOn: reading),
                    snapshot: snapshot
                )
                let afterExpiry = try repository.loadSnapshot()
                if let next = Self.occurrence(at: now, in: afterExpiry.plannedOccurrences),
                   let nextSnapshot = afterExpiry.runtime {
                    return try evaluateOccurrence(
                        next, reading: reading, topology: topology,
                        retryDelay: retryDelay, snapshot: afterExpiry,
                        runtime: nextSnapshot
                    ) ?? result
                }
                return result
            }

            if now < details.occurrenceEndsAt {
                let retry = M3AskFirstRetryPolicy.decision(
                    now: now, initialBoundary: details.initialBoundary,
                    occurrenceEnd: details.occurrenceEndsAt,
                    delay: details.retryDelay,
                    pendingIsOpen: true, awayIsActive: false,
                    finalRetryWasDelivered: details.finalRetryAt != nil
                )
                if retry == .deliverFinalRetry {
                    return try deliverFinalRetry(currentPending, reading: reading, snapshot: snapshot)
                }
            }
            return .unchanged
        }

        if currentPending?.status != .awaitingDecision,
           let currentActual, currentActual.kind != .away,
           let workday = currentActual.workdaySnapshot,
           now >= workday.endsAt {
            let actions = M3RuntimeActionService(repository: repository, admission: admission)
            let action = try actions.prepare(.leaveTracking, operationID: makeID(), at: workday.endsAt)
            let closed = try actions.apply(action)
            let refreshed = try repository.loadSnapshot()
            if let occurrence = Self.occurrence(at: now, in: refreshed.plannedOccurrences),
               let nextRuntime = refreshed.runtime {
                return try evaluateOccurrence(
                    occurrence, reading: reading, topology: topology,
                    retryDelay: retryDelay, snapshot: refreshed, runtime: nextRuntime
                ) ?? .automaticTransition(closed)
            }
            return .automaticTransition(closed)
        }

        if let occurrence = Self.occurrence(at: now, in: snapshot.plannedOccurrences) {
            return try evaluateOccurrence(
                occurrence, reading: reading, topology: topology,
                retryDelay: retryDelay, snapshot: snapshot, runtime: runtime
            ) ?? .unchanged
        }

        guard let currentActual else { return .unchanged }
        if let workday = currentActual.workdaySnapshot, now >= workday.endsAt {
            let actions = M3RuntimeActionService(repository: repository, admission: admission)
            let action = try actions.prepare(.leaveTracking, operationID: makeID(), at: workday.endsAt)
            return .automaticTransition(try actions.apply(action))
        }
        if currentActual.kind == .focus || currentActual.kind == .rest,
           let planned = snapshot.plannedOccurrences.first(where: {
               $0.occurrenceID == currentActual.plannedOccurrenceID
           }), now >= planned.endsAt {
            let actions = M3RuntimeActionService(repository: repository, admission: admission)
            let action = try actions.prepare(.syncTrackedState(target: .idle, plannedOccurrenceID: nil),
                                             operationID: makeID(), at: now)
            return .automaticTransition(try actions.apply(action))
        }
        return .unchanged
    }

    func startPending(expected token: M3AskFirstPendingToken, at reading: ClockReading) throws -> M3AskFirstStep {
        let snapshot = try repository.loadSnapshot()
        let pending = try requireCurrentPending(in: snapshot, token: token)
        let details = try requireDetails(pending)
        guard M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: reading.wallTime,
            occurrenceStart: details.occurrenceStartsAt,
            occurrenceEnd: details.occurrenceEndsAt
        ) else { throw M3RuntimeActionServiceError.invalidOccurrenceBinding }
        let occurrence = try requireOccurrence(pending.occurrenceID, in: snapshot)
        let workday = try Self.workday(for: occurrence, runtime: snapshot.runtime!)
        let opening = M3ActualInterval(
            executionID: makeID(),
            kind: details.targetKind == .focus ? .focus : .rest,
            startedAt: reading.wallTime,
            endedAt: nil,
            plannedOccurrenceID: occurrence.occurrenceID,
            reasonCode: "m3.askFirst.start",
            workdaySnapshot: workday
        )
        return try apply(
            .start, from: pending, details: details, replacementStatus: .closed,
            replacementDetails: details, openingActual: opening,
            reading: reading, snapshot: snapshot
        )
    }

    func skipPending(expected token: M3AskFirstPendingToken, at reading: ClockReading) throws -> M3AskFirstStep {
        let snapshot = try repository.loadSnapshot()
        let pending = try requireCurrentPending(in: snapshot, token: token)
        let details = try requireDetails(pending)
        guard M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: reading.wallTime,
            occurrenceStart: details.occurrenceStartsAt,
            occurrenceEnd: details.occurrenceEndsAt
        ) else { throw M3RuntimeActionServiceError.invalidOccurrenceBinding }
        return try apply(
            .skip, from: pending, details: details, replacementStatus: .closed,
            replacementDetails: details, openingActual: nil,
            reading: reading, snapshot: snapshot
        )
    }

    func hidePending(expected token: M3AskFirstPendingToken, at reading: ClockReading) throws -> M3AskFirstStep {
        let snapshot = try repository.loadSnapshot()
        let pending = try requireCurrentPending(in: snapshot, token: token)
        let details = try requireDetails(pending)
        guard M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: reading.wallTime,
            occurrenceStart: details.occurrenceStartsAt,
            occurrenceEnd: details.occurrenceEndsAt
        ) else { throw M3RuntimeActionServiceError.invalidOccurrenceBinding }
        let hidden: M3AskFirstPromptState = details.finalRetryAt == nil
            ? .hiddenUntilFinalRetry : .hiddenAfterFinalRetry
        let updated = Self.copy(details, finalRetryAt: details.finalRetryAt, promptState: hidden)
        return try apply(
            .hide, from: pending, details: details, replacementStatus: .awaitingDecision,
            replacementDetails: updated, openingActual: nil,
            reading: reading, snapshot: snapshot
        )
    }

    private func evaluateOccurrence(
        _ occurrence: M3PlannedOccurrence,
        reading: ClockReading,
        topology: M3AskFirstTopology,
        retryDelay: M3AskFirstRetryDelay,
        snapshot: M3DataSnapshot,
        runtime: M3RuntimeState
    ) throws -> M3AskFirstStep? {
        guard try !M3ScheduledRestResolution.hasFinalizedDecision(
            for: occurrence.occurrenceID,
            in: snapshot.actionEvents
        ) else {
            return nil
        }
        guard let currentActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil }) else {
            let decision = M3AskFirstPolicy.decision(from: nil, to: occurrence.kind, topology: topology)
            return decision == .ask || decision == .confirmSameType
                ? try offer(occurrence, topology: topology, retryDelay: retryDelay,
                            reading: reading, snapshot: snapshot)
                : nil
        }
        if currentActual.plannedOccurrenceID == occurrence.occurrenceID
            || snapshot.actualIntervals.contains(where: {
                $0.plannedOccurrenceID == occurrence.occurrenceID
            }) {
            return nil
        }
        let decision = M3AskFirstPolicy.decision(
            from: currentActual.kind, to: occurrence.kind, topology: topology
        )
        switch decision {
        case .ask:
            return try offer(occurrence, topology: topology, retryDelay: retryDelay,
                             reading: reading, snapshot: snapshot)
        case .confirmSameType:
            let actions = M3RuntimeActionService(repository: repository, admission: admission)
            let target: M3RuntimeTrackedTarget = occurrence.kind == .focus ? .focus : .rest
            let action = try actions.prepare(
                .syncTrackedState(target: target, plannedOccurrenceID: occurrence.occurrenceID),
                operationID: makeID(), at: reading.wallTime
            )
            return .lightConfirmation(try actions.apply(action))
        case .autoStart:
            let actions = M3RuntimeActionService(repository: repository, admission: admission)
            let target: M3RuntimeTrackedTarget = occurrence.kind == .focus ? .focus : .rest
            let action = try actions.prepare(
                .syncTrackedState(target: target, plannedOccurrenceID: occurrence.occurrenceID),
                operationID: makeID(), at: reading.wallTime
            )
            return .automaticTransition(try actions.apply(action))
        case .unavailable:
            return nil
        }
    }

    private func offer(
        _ occurrence: M3PlannedOccurrence,
        topology: M3AskFirstTopology,
        retryDelay: M3AskFirstRetryDelay,
        reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3AskFirstStep {
        let runtime = try requireRuntime(snapshot)
        let previousPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        guard previousPending?.status != .awaitingDecision else {
            throw M3DataRepositoryError.staleAskFirstTransition
        }
        let currentActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let continuesFocus = currentActual?.kind == .focus && occurrence.kind == .rest
        let workday = try Self.workday(for: occurrence, runtime: runtime)
        let details = M3AskFirstPendingDetails(
            topology: topology, targetKind: occurrence.kind,
            planRevision: occurrence.planRevision,
            occurrenceStartsAt: occurrence.startsAt,
            occurrenceEndsAt: occurrence.endsAt,
            initialBoundary: reading.wallTime,
            retryDelay: retryDelay,
            promptState: .visible,
            continuingFocusExecutionID: continuesFocus ? currentActual?.executionID : nil
        )
        let replacement = M3PendingPayload(
            generationID: makeID(), occurrenceID: occurrence.occurrenceID,
            status: .awaitingDecision, revision: (previousPending?.revision ?? -1) + 1,
            createdAt: reading.wallTime, updatedAt: reading.wallTime, askFirst: details
        )
        let openingIdle: M3ActualInterval?
        if continuesFocus || currentActual?.kind == .idle {
            openingIdle = nil
        } else {
            openingIdle = M3ActualInterval(
                executionID: makeID(), kind: .idle,
                startedAt: reading.wallTime, endedAt: nil,
                plannedOccurrenceID: nil,
                reasonCode: "m3.askFirst.pending",
                workdaySnapshot: workday
            )
        }
        let command = M3AskFirstTransitionCommand(
            operationID: makeID(), reading: reading,
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: currentActual?.executionID,
            expectedPending: previousPending,
            replacementPending: replacement,
            effect: .offer, openingActual: openingIdle
        )
        return .persisted(try repository.applyAskFirstTransition(command: command))
    }

    private func replaceWithAdjacentRest(
        _ pending: M3PendingPayload,
        occurrence: M3PlannedOccurrence,
        reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3AskFirstStep {
        let details = try requireDetails(pending)
        let runtime = try requireRuntime(snapshot)
        let nextDetails = M3AskFirstPendingDetails(
            topology: details.topology, targetKind: .rest,
            planRevision: occurrence.planRevision,
            occurrenceStartsAt: occurrence.startsAt,
            occurrenceEndsAt: occurrence.endsAt,
            initialBoundary: reading.wallTime,
            retryDelay: details.retryDelay,
            continuingFocusExecutionID: details.continuingFocusExecutionID
        )
        let replacement = M3PendingPayload(
            generationID: makeID(), occurrenceID: occurrence.occurrenceID,
            status: .awaitingDecision, revision: pending.revision + 1,
            createdAt: reading.wallTime, updatedAt: reading.wallTime,
            askFirst: nextDetails
        )
        let command = M3AskFirstTransitionCommand(
            operationID: makeID(), reading: reading,
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: details.continuingFocusExecutionID,
            expectedPending: pending, replacementPending: replacement,
            effect: .replaceAdjacentRest, openingActual: nil
        )
        return .persisted(try repository.applyAskFirstTransition(command: command))
    }

    private func closeAtNextFocus(
        _ pending: M3PendingPayload,
        occurrence: M3PlannedOccurrence,
        reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3AskFirstStep {
        let details = try requireDetails(pending)
        let runtime = try requireRuntime(snapshot)
        let workday = try Self.workday(for: occurrence, runtime: runtime)
        let operationID = makeID()
        let missedRestOccurrences = observedMissedRestOccurrences(
            after: pending, operationID: operationID, snapshot: snapshot
        )
        let opening = M3ActualInterval(
            executionID: makeID(), kind: .focus,
            startedAt: reading.wallTime, endedAt: nil,
            plannedOccurrenceID: occurrence.occurrenceID,
            reasonCode: "m3.askFirst.nextFocus",
            workdaySnapshot: workday
        )
        return try closePending(
            pending, details: details, effect: .closeAtNextFocus,
            opening: opening, reading: reading, snapshot: snapshot,
            operationID: operationID,
            observedMissedRestOccurrences: missedRestOccurrences
        )
    }

    private func closeAtTrackingEnd(
        _ pending: M3PendingPayload,
        workdayEnd: Date,
        reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3AskFirstStep {
        let details = try requireDetails(pending)
        let operationID = makeID()
        return try closePending(
            pending, details: details, effect: .closeAtTrackingEnd,
            opening: nil, reading: readingAt(workdayEnd, basedOn: reading), snapshot: snapshot,
            operationID: operationID,
            observedMissedRestOccurrences: observedMissedRestOccurrences(
                after: pending, operationID: operationID, snapshot: snapshot
            ),
            observedAt: reading.wallTime
        )
    }

    private func expireIdlePending(
        _ pending: M3PendingPayload,
        reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3AskFirstStep {
        let details = try requireDetails(pending)
        return try closePending(
            pending, details: details, effect: .expireIdle,
            opening: nil, reading: reading, snapshot: snapshot
        )
    }

    private func closePending(
        _ pending: M3PendingPayload,
        details: M3AskFirstPendingDetails,
        effect: M3AskFirstTransitionEffect,
        opening: M3ActualInterval?,
        reading: ClockReading,
        snapshot: M3DataSnapshot,
        operationID: UUID? = nil,
        observedMissedRestOccurrences: [M3AskFirstMissedRestOccurrence]? = nil,
        observedAt: Date? = nil
    ) throws -> M3AskFirstStep {
        let closed = Self.updated(
            pending, status: .closed, details: details,
            at: reading.wallTime
        )
        return try apply(
            effect, from: pending, details: details, replacementStatus: .closed,
            replacementDetails: details, openingActual: opening,
            reading: reading, snapshot: snapshot, replacementOverride: closed,
            operationID: operationID,
            observedMissedRestOccurrences: observedMissedRestOccurrences,
            observedAt: observedAt
        )
    }

    private func deliverFinalRetry(
        _ pending: M3PendingPayload,
        reading: ClockReading,
        snapshot: M3DataSnapshot
    ) throws -> M3AskFirstStep {
        let details = try requireDetails(pending)
        let updated = Self.copy(
            details, finalRetryAt: reading.wallTime, promptState: .visible
        )
        return try apply(
            .finalRetry, from: pending, details: details,
            replacementStatus: .awaitingDecision,
            replacementDetails: updated, openingActual: nil,
            reading: reading, snapshot: snapshot
        )
    }

    private func apply(
        _ effect: M3AskFirstTransitionEffect,
        from pending: M3PendingPayload,
        details: M3AskFirstPendingDetails,
        replacementStatus: M3PendingPayload.Status,
        replacementDetails: M3AskFirstPendingDetails,
        openingActual: M3ActualInterval?,
        reading: ClockReading,
        snapshot: M3DataSnapshot,
        replacementOverride: M3PendingPayload? = nil,
        operationID: UUID? = nil,
        observedMissedRestOccurrences: [M3AskFirstMissedRestOccurrence]? = nil,
        observedAt: Date? = nil
    ) throws -> M3AskFirstStep {
        guard pending.askFirst == details else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        let runtime = try requireRuntime(snapshot)
        let replacement = replacementOverride ?? Self.updated(
            pending, status: replacementStatus,
            details: replacementDetails, at: reading.wallTime
        )
        let command = M3AskFirstTransitionCommand(
            operationID: operationID ?? makeID(), reading: reading,
            configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.executionID,
            expectedPending: pending, replacementPending: replacement,
            effect: effect, openingActual: openingActual,
            observedMissedRestOccurrences: observedMissedRestOccurrences,
            observedAt: observedAt
        )
        return .persisted(try repository.applyAskFirstTransition(command: command))
    }

    private func observedMissedRestOccurrences(
        after pending: M3PendingPayload,
        operationID: UUID,
        snapshot: M3DataSnapshot
    ) -> [M3AskFirstMissedRestOccurrence]? {
        guard let details = pending.askFirst,
              details.continuingFocusExecutionID != nil,
              let workday = snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.workdaySnapshot,
              let original = snapshot.plannedOccurrences.first(where: {
                  $0.occurrenceID == pending.occurrenceID
              }) else { return nil }
        let ordered = snapshot.plannedOccurrences.sorted { $0.startsAt < $1.startsAt }
        var cursor = details.occurrenceEndsAt
        var missed: [M3AskFirstMissedRestOccurrence] = []
        while cursor < workday.endsAt,
              let next = ordered.first(where: { $0.startsAt == cursor }),
              next.kind == .rest,
              next.dateKey == original.dateKey {
            missed.append(M3AskFirstMissedRestOccurrence(
                generationID: M3AskFirstTransitionCommand.missedRestGenerationID(
                    operationID: operationID, index: missed.count
                ),
                occurrenceID: next.occurrenceID,
                planRevision: next.planRevision,
                startsAt: next.startsAt,
                endsAt: next.endsAt
            ))
            cursor = next.endsAt
        }
        return missed.isEmpty ? nil : missed
    }

    private func requireCurrentPending(
        in snapshot: M3DataSnapshot,
        token: M3AskFirstPendingToken
    ) throws -> M3PendingPayload {
        guard let pending = try M3PendingPayload.current(in: snapshot.actionEvents),
              pending.status == .awaitingDecision,
              pending.generationID == token.generationID,
              pending.occurrenceID == token.occurrenceID,
              pending.revision == token.revision else {
            if let current = try M3PendingPayload.current(in: snapshot.actionEvents),
               current.status == .awaitingDecision {
                throw M3DataRepositoryError.staleAskFirstTransition
            }
            throw M3RuntimeActionServiceError.invalidAction
        }
        return pending
    }

    private func requireDetails(_ pending: M3PendingPayload) throws -> M3AskFirstPendingDetails {
        guard let details = pending.askFirst else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        return details
    }

    private func requireOccurrence(_ id: UUID, in snapshot: M3DataSnapshot) throws -> M3PlannedOccurrence {
        guard let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }) else {
            throw M3RuntimeActionServiceError.invalidOccurrenceBinding
        }
        return occurrence
    }

    private func requireRuntime(_ snapshot: M3DataSnapshot) throws -> M3RuntimeState {
        guard let runtime = snapshot.runtime, runtime.session == nil, runtime.onboarding == nil else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        return runtime
    }

    private func readingAt(_ wallTime: Date, basedOn reading: ClockReading) -> ClockReading {
        ClockReading(wallTime: wallTime, continuousTime: reading.continuousTime)
    }

    private static func updated(
        _ pending: M3PendingPayload,
        status: M3PendingPayload.Status,
        details: M3AskFirstPendingDetails,
        at date: Date
    ) -> M3PendingPayload {
        M3PendingPayload(
            generationID: pending.generationID, occurrenceID: pending.occurrenceID,
            status: status, revision: pending.revision + 1,
            createdAt: pending.createdAt, updatedAt: date, askFirst: details
        )
    }

    private static func copy(
        _ details: M3AskFirstPendingDetails,
        finalRetryAt: Date?,
        promptState: M3AskFirstPromptState
    ) -> M3AskFirstPendingDetails {
        M3AskFirstPendingDetails(
            topology: details.topology, targetKind: details.targetKind,
            planRevision: details.planRevision,
            occurrenceStartsAt: details.occurrenceStartsAt,
            occurrenceEndsAt: details.occurrenceEndsAt,
            initialBoundary: details.initialBoundary,
            retryDelay: details.retryDelay,
            finalRetryAt: finalRetryAt,
            promptState: promptState,
            continuingFocusExecutionID: details.continuingFocusExecutionID
        )
    }

    private static func occurrence(at date: Date, in occurrences: [M3PlannedOccurrence]) -> M3PlannedOccurrence? {
        let matches = occurrences.filter { $0.startsAt <= date && date < $0.endsAt }
        guard matches.count <= 1 else { return nil }
        return matches.first
    }

    private static func workday(
        for occurrence: M3PlannedOccurrence,
        runtime: M3RuntimeState
    ) throws -> M3WorkdaySnapshot {
        let configuration: GentleLoopConfiguration
        do {
            configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            try configuration.validate()
        } catch { throw M3DataRepositoryError.invalidTypedPayload }
        guard let date = SelectedDayPlanDate(iso8601Date: occurrence.dateKey),
              let zone = TimeZone(identifier: occurrence.anchorTimeZoneIdentifier),
              let window = try configuration.workWindow(on: date, fallbackTimeZone: zone) else {
            throw M3DataRepositoryError.invalidRuntimeContext
        }
        return M3WorkdaySnapshot(
            ruleID: window.ruleID, ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey, startsAt: window.startAt,
            endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier
        )
    }
}
#endif
