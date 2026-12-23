import Foundation

enum RoutineMutation {
    case applied(SessionState)
    case rejected(SessionRejectionReason)
}

enum RoutineSessionReducer {
    static func reconcile(
        _ state: SessionState,
        command: SessionCommand,
        context: RoutineReconciliationContext
    ) -> RoutineMutation {
        guard context.cadence.isValid else {
            return .rejected(.invalidRoutineContext)
        }
        if let match = context.workWindow {
            guard
                isFinite(match.startAt),
                isFinite(match.endAt),
                match.startAt < match.endAt,
                match.contains(command.issuedAt),
                TimeZone(identifier: match.timeZoneIdentifier) != nil
            else {
                return .rejected(.invalidRoutineContext)
            }
        }

        var nextState = state
        if let rejection = transitionWorkday(
            &nextState,
            at: command.clock,
            context: context
        ) {
            return .rejected(rejection)
        }

        guard let currentInstance = currentInstance(in: nextState) else {
            closeForWorkWindowEnd(&nextState, at: command.clock)
            return .applied(nextState)
        }

        switch nextState.automation {
        case let .paused(until: .date(date))
            where date <= command.issuedAt:
            nextState.automation = .running
        case .running:
            break
        case .paused, .suspendedForAccess:
            return .applied(nextState)
        case let .stoppedForLogicalWorkday(logicalWorkdayID):
            guard logicalWorkdayID != currentInstance.logicalWorkdayID else {
                return .applied(nextState)
            }
            nextState.automation = .running
        }

        if
            nextState.pendingScheduleOccurrence != nil
                || nextState.activeScheduleOccurrence != nil
        {
            return .applied(nextState)
        }

        if
            let activeIntent = nextState.activeIntent,
            activeIntent.source == .routine,
            activeIntent.workdayInstanceID != currentInstance.id
        {
            closeActiveIntent(
                &nextState,
                at: command.clock,
                reason: .workWindowEnded
            )
        }

        if
            let activeIntent = nextState.activeIntent,
            activeIntent.authoritativeRemainingDuration(
                at: command.clock
            ) == 0
        {
            if
                activeIntent.source == .routine,
                activeIntent.kind == .focus,
                context.presence == .active,
                activeIntent.plannedEnd.addingTimeInterval(
                    context.cadence.headsUpDuration
                ) < currentInstance.endAt,
                containsOccurrence(
                    context.ids.nextOccurrenceID,
                    in: nextState
                )
            {
                return .rejected(.duplicateOccurrenceID)
            }
            completeDeadline(
                &nextState,
                intent: activeIntent,
                at: command.clock,
                context: context,
                instance: currentInstance
            )
            if
                activeIntent.source != .routine
                    || nextState.activeIntent != nil
            {
                return .applied(nextState)
            }
        } else if nextState.activeIntent != nil {
            return .applied(nextState)
        }

        if let pending = nextState.pendingRoutineRest {
            if
                pending.workdayInstanceID != currentInstance.id
                    || command.issuedAt >= currentInstance.endAt
            {
                closePending(
                    &nextState,
                    at: command.issuedAt,
                    reason: .workWindowEnded
                )
                return .applied(nextState)
            }
            let ordinaryExpiry = min(
                pending.scheduledStartAt.addingTimeInterval(5 * 60),
                pending.latestStartAt
            )
            if
                context.presence != .active,
                command.issuedAt >= ordinaryExpiry
            {
                closePending(
                    &nextState,
                    at: ordinaryExpiry,
                    reason: .suppressedWhileAway
                )
                return .applied(nextState)
            }
            guard
                command.issuedAt >= pending.scheduledStartAt,
                context.presence == .active
            else {
                return .applied(nextState)
            }
            switch context.protection {
            case .blocked:
                if pending.totalProtectionDeferredDuration >= 30 * 60 {
                    nextState.protectionSuppression =
                        ProtectionSuppressionRecord(
                            source: .routine,
                            confidence: .blocked,
                            suppressedAt: command.issuedAt
                        )
                    closePending(
                        &nextState,
                        at: command.issuedAt,
                        reason: .suppressedByProtection
                    )
                    guard
                        startFocus(
                            &nextState,
                            at: command.clock,
                            cadence: context.cadence,
                            instance: currentInstance,
                            intentID: context.ids.nextIntentID
                        )
                    else {
                        return .rejected(.duplicateIntentID)
                    }
                    return .applied(nextState)
                }
                let availableDeferral = pending.latestStartAt
                    .timeIntervalSince(pending.scheduledStartAt)
                let deferral = min(5 * 60, availableDeferral)
                guard deferral > 0 else {
                    return .applied(nextState)
                }
                nextState.pendingRoutineRest =
                    pending.deferredByProtection(by: deferral)
                return .applied(nextState)

            case .unknown:
                if command.issuedAt >= ordinaryExpiry {
                    nextState.protectionSuppression =
                        ProtectionSuppressionRecord(
                            source: .routine,
                            confidence: .unknown,
                            suppressedAt: ordinaryExpiry
                        )
                    closePending(
                        &nextState,
                        at: ordinaryExpiry,
                        reason: .suppressedByProtection
                    )
                    guard
                        startFocus(
                            &nextState,
                            at: command.clock,
                            cadence: context.cadence,
                            instance: currentInstance,
                            intentID: context.ids.nextIntentID
                        )
                    else {
                        return .rejected(.duplicateIntentID)
                    }
                } else {
                    nextState.pendingRoutineRest =
                        pending.awaitingProtection(.unknown)
                }
                return .applied(nextState)

            case .clear:
                break
            }
            guard
                startPendingRest(
                    &nextState,
                    at: command.clock,
                    intentID: context.ids.nextIntentID
                )
            else {
                return .rejected(.duplicateIntentID)
            }
            return .applied(nextState)
        }

        guard context.presence == .active else {
            return .applied(nextState)
        }
        guard
            startFocus(
                &nextState,
                at: command.clock,
                cadence: context.cadence,
                instance: currentInstance,
                intentID: context.ids.nextIntentID
            )
        else {
            return .rejected(.duplicateIntentID)
        }
        return .applied(nextState)
    }

    static func skipPendingRest(
        _ state: SessionState,
        command: SessionCommand,
        context: RoutineReconciliationContext
    ) -> RoutineMutation {
        guard
            context.cadence.isValid,
            let pending = state.pendingRoutineRest
        else {
            return .rejected(
                state.pendingRoutineRest == nil
                    ? .noPendingRoutineRest
                    : .invalidRoutineContext
            )
        }
        var nextState = state
        closePending(
            &nextState,
            at: command.issuedAt,
            reason: .skipped
        )

        guard
            case .running = nextState.automation,
            context.presence == .active,
            let match = context.workWindow,
            match.contains(command.issuedAt),
            let instance = currentInstance(in: nextState),
            instance.matches(match),
            instance.id == pending.workdayInstanceID
        else {
            return .applied(nextState)
        }
        guard
            startFocus(
                &nextState,
                at: command.clock,
                cadence: context.cadence,
                instance: instance,
                intentID: context.ids.nextIntentID
            )
        else {
            return .rejected(.duplicateIntentID)
        }
        return .applied(nextState)
    }

    static func snoozePendingRest(
        _ state: SessionState,
        duration: TimeInterval
    ) -> RoutineMutation {
        guard let pending = state.pendingRoutineRest else {
            return .rejected(.noPendingRoutineRest)
        }
        guard duration.isFinite, duration > 0 else {
            return .rejected(.invalidDuration)
        }
        let total = pending.totalSnoozedDuration + duration
        let proposedStart = pending.scheduledStartAt.addingTimeInterval(
            duration
        )
        guard
            total <= 30 * 60,
            proposedStart <= pending.latestStartAt
        else {
            return .rejected(.routineLimitExceeded)
        }
        var nextState = state
        nextState.pendingRoutineRest = pending.snoozed(by: duration)
        return .applied(nextState)
    }

    static func beginPendingRest(
        _ state: SessionState,
        command: SessionCommand,
        context: RoutineReconciliationContext
    ) -> RoutineMutation {
        guard
            context.presence == .active,
            let match = context.workWindow,
            match.contains(command.issuedAt),
            let instance = currentInstance(in: state),
            instance.matches(match)
        else {
            return .rejected(.invalidRoutineContext)
        }
        var nextState = state
        if
            context.protection == .blocked,
            let pending = nextState.pendingRoutineRest
        {
            nextState.pendingRoutineRest =
                pending.overridingProtection()
        }
        guard
            startPendingRest(
                &nextState,
                at: command.clock,
                intentID: context.ids.nextIntentID
            )
        else {
            return .rejected(
                state.pendingRoutineRest == nil
                    ? .noPendingRoutineRest
                    : .duplicateIntentID
            )
        }
        return .applied(nextState)
    }

    static func extendCurrentRest(
        _ state: SessionState,
        command: SessionCommand,
        duration: TimeInterval,
        hardEnd: Date?
    ) -> RoutineMutation {
        guard
            duration.isFinite,
            duration > 0,
            hardEnd.map({
                $0.timeIntervalSinceReferenceDate.isFinite
            }) ?? true
        else {
            return .rejected(.invalidDuration)
        }
        guard
            let intent = state.activeIntent,
            intent.kind == .timedRest
        else {
            return .rejected(.invalidRoutineRest)
        }
        let occurrence = state.activeRoutineRest.flatMap {
            intent.source == .routine
                && intent.routineOccurrenceID == $0.id ? $0 : nil
        }
        guard intent.source != .routine || occurrence != nil else {
            return .rejected(.invalidRoutineRest)
        }
        let priorTotal = max(
            intent.totalExtendedDuration,
            occurrence?.totalExtendedDuration ?? 0
        )
        let total = priorTotal + duration
        let proposedDuration = intent.clockAnchor.plannedDuration + duration
        let proposedEnd = intent.startedAt.addingTimeInterval(
            proposedDuration
        )
        var boundaries = [hardEnd].compactMap { $0 }
        if
            let workdayInstanceID = intent.workdayInstanceID,
            let instance = state.workdayInstances.first(
                where: { $0.id == workdayInstanceID }
            )
        {
            boundaries.append(instance.endAt)
        }
        guard
            total <= 15 * 60,
            boundaries.allSatisfy({ proposedEnd <= $0 })
        else {
            return .rejected(.routineLimitExceeded)
        }

        var nextState = state
        nextState.activeIntent = Intent(
            id: intent.id,
            kind: intent.kind,
            source: intent.source,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: intent.startedAt,
                continuousStartedAt:
                    intent.clockAnchor.continuousStartedAt,
                plannedDuration: proposedDuration,
                elapsedDurationBeforeContinuousAnchor:
                    intent.clockAnchor
                        .elapsedDurationBeforeContinuousAnchor
            ),
            workdayInstanceID: intent.workdayInstanceID,
            routineOccurrenceID: intent.routineOccurrenceID,
            scheduleOccurrenceID: intent.scheduleOccurrenceID,
            totalExtendedDuration: total
        )
        if let occurrence {
            nextState.activeRoutineRest = occurrence.extended(by: duration)
        }
        return .applied(nextState)
    }

    static func endCurrentRoutineRest(
        _ state: SessionState,
        command: SessionCommand,
        context: RoutineReconciliationContext
    ) -> RoutineMutation {
        guard
            let intent = state.activeIntent,
            intent.kind == .timedRest,
            intent.source == .routine,
            state.activeRoutineRest?.id == intent.routineOccurrenceID
        else {
            return .rejected(.invalidRoutineRest)
        }

        var nextState = state
        closeActiveIntent(
            &nextState,
            at: command.clock,
            reason: .endedEarly
        )

        guard
            context.cadence.isValid,
            context.presence == .active,
            case .running = state.automation,
            let match = context.workWindow,
            match.contains(command.issuedAt),
            let instance = currentInstance(in: state),
            instance.matches(match)
        else {
            return .applied(nextState)
        }

        guard
            startFocus(
                &nextState,
                at: command.clock,
                cadence: context.cadence,
                instance: instance,
                intentID: context.ids.nextIntentID
            )
        else {
            return .applied(nextState)
        }
        return .applied(nextState)
    }

    static func stopForToday(
        _ state: SessionState,
        command: SessionCommand
    ) -> RoutineMutation {
        guard let instance = currentInstance(in: state) else {
            return .rejected(.invalidRoutineContext)
        }
        var nextState = state
        ScheduleSessionReducer.closePending(
            &nextState,
            at: command.issuedAt,
            reason: .stoppedForToday
        )
        closePending(
            &nextState,
            at: command.issuedAt,
            reason: .stoppedForToday
        )
        closeActiveIntent(
            &nextState,
            at: command.clock,
            reason: .stoppedForToday
        )
        nextState.automation = .stoppedForLogicalWorkday(
            instance.logicalWorkdayID
        )
        return .applied(nextState)
    }

    private static func transitionWorkday(
        _ state: inout SessionState,
        at reading: ClockReading,
        context: RoutineReconciliationContext
    ) -> SessionRejectionReason? {
        guard let match = context.workWindow else {
            state.currentWorkdayInstanceID = nil
            return nil
        }

        let matchingInstance = state.workdayInstances.first {
            $0.matches(match)
        }
        let instance: WorkdayInstance
        if let matchingInstance {
            instance = matchingInstance
        } else {
            let candidate = WorkdayInstance(
                id: context.ids.workdayInstanceID,
                logicalWorkdayID: context.ids.logicalWorkdayID,
                match: match
            )
            guard
                !state.workdayInstances.contains(
                    where: { $0.id == candidate.id }
                )
            else {
                return .duplicateWorkdayInstanceID
            }
            state.workdayInstances.append(candidate)
            instance = candidate
        }

        let priorLogicalWorkdayID =
            state.routineLogicalWorkdayID
                ?? currentInstance(in: state)?.logicalWorkdayID
        if priorLogicalWorkdayID != instance.logicalWorkdayID {
            closePending(
                &state,
                at: reading.wallTime,
                reason: .workWindowEnded
            )
            if state.activeIntent?.source == .routine {
                closeActiveIntent(
                    &state,
                    at: reading,
                    reason: .workWindowEnded
                )
            }
            state.routineCompletedFocusCount = 0
            state.routineCadenceSequence = 0
            if
                case .stoppedForLogicalWorkday =
                    state.automation
            {
                state.automation = .running
            }
        }
        state.routineLogicalWorkdayID = instance.logicalWorkdayID
        state.currentWorkdayInstanceID = instance.id
        return nil
    }

    private static func completeDeadline(
        _ state: inout SessionState,
        intent: Intent,
        at reading: ClockReading,
        context: RoutineReconciliationContext,
        instance: WorkdayInstance
    ) {
        let reason: TerminalReason = context.presence == .active
            ? .completed
            : .elapsedWhileAway
        state.completedIntents.append(
            CompletedIntent(
                intent: intent,
                endedAt: intent.plannedEnd,
                reason: reason
            )
        )
        state.activeIntent = nil

        guard intent.source == .routine else {
            return
        }
        switch intent.kind {
        case .focus:
            guard context.presence == .active else {
                return
            }
            state.routineCompletedFocusCount += 1
            let kind: RoutineRestKind =
                state.routineCompletedFocusCount
                    >= context.cadence.longRestAfterFocusCount
                ? .long
                : .short
            let duration = kind == .long
                ? context.cadence.longRestDuration
                : context.cadence.shortRestDuration
            let scheduledStartAt = intent.plannedEnd.addingTimeInterval(
                context.cadence.headsUpDuration
            )
            guard scheduledStartAt < instance.endAt else {
                return
            }
            state.pendingRoutineRest = RoutineRestOccurrence(
                id: context.ids.nextOccurrenceID,
                revision: 0,
                workdayInstanceID: instance.id,
                logicalWorkdayID: instance.logicalWorkdayID,
                cadenceSequence: state.routineCadenceSequence,
                kind: kind,
                plannedDuration: duration,
                scheduledStartAt: scheduledStartAt,
                latestStartAt: instance.endAt,
                totalSnoozedDuration: 0,
                totalProtectionDeferredDuration: 0,
                totalExtendedDuration: 0
            )

        case .timedRest:
            if let occurrence = state.activeRoutineRest {
                state.completedRoutineOccurrences.append(
                    CompletedRoutineOccurrence(
                        occurrence: occurrence,
                        endedAt: intent.plannedEnd,
                        reason: reason
                    )
                )
                if occurrence.kind == .long {
                    state.routineCompletedFocusCount = 0
                }
            }
            state.activeRoutineRest = nil
        }
    }

    private static func startFocus(
        _ state: inout SessionState,
        at reading: ClockReading,
        cadence: RoutineCadence,
        instance: WorkdayInstance,
        intentID: UUID
    ) -> Bool {
        guard
            state.activeIntent == nil,
            state.pendingRoutineRest == nil,
            !containsIntent(intentID, in: state),
            reading.wallTime < instance.endAt
        else {
            return false
        }
        state.routineCadenceSequence += 1
        state.activeIntent = Intent(
            id: intentID,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime,
                continuousStartedAt: reading.continuousTime,
                plannedDuration: cadence.focusDuration
            ),
            workdayInstanceID: instance.id
        )
        return true
    }

    private static func startPendingRest(
        _ state: inout SessionState,
        at reading: ClockReading,
        intentID: UUID
    ) -> Bool {
        guard
            state.activeIntent == nil,
            let pending = state.pendingRoutineRest,
            !containsIntent(intentID, in: state)
        else {
            return false
        }
        state.activeIntent = Intent(
            id: intentID,
            kind: .timedRest,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime,
                continuousStartedAt: reading.continuousTime,
                plannedDuration: pending.plannedDuration
            ),
            workdayInstanceID: pending.workdayInstanceID,
            routineOccurrenceID: pending.id
        )
        state.activeRoutineRest = pending
        state.pendingRoutineRest = nil
        return true
    }

    private static func closeForWorkWindowEnd(
        _ state: inout SessionState,
        at reading: ClockReading
    ) {
        ScheduleSessionReducer.closePending(
            &state,
            at: reading.wallTime,
            reason: .workWindowEnded
        )
        closePending(
            &state,
            at: reading.wallTime,
            reason: .workWindowEnded
        )
        if
            state.activeIntent?.source == .routine
                || state.activeIntent?.source == .schedule
        {
            closeActiveIntent(
                &state,
                at: reading,
                reason: .workWindowEnded
            )
        }
    }

    static func closePending(
        _ state: inout SessionState,
        at date: Date,
        reason: TerminalReason
    ) {
        guard let pending = state.pendingRoutineRest else {
            return
        }
        state.completedRoutineOccurrences.append(
            CompletedRoutineOccurrence(
                occurrence: pending,
                endedAt: date,
                reason: reason
            )
        )
        state.pendingRoutineRest = nil
    }

    static func closeActiveIntent(
        _ state: inout SessionState,
        at reading: ClockReading,
        reason: TerminalReason
    ) {
        guard let intent = state.activeIntent else {
            return
        }
        closeActiveIntent(
            &state,
            intent: intent,
            endedAt: eventDate(for: intent, at: reading),
            reason: reason
        )
    }

    static func closeActiveIntent(
        _ state: inout SessionState,
        at endedAt: Date,
        reason: TerminalReason
    ) {
        guard let intent = state.activeIntent else {
            return
        }
        closeActiveIntent(
            &state,
            intent: intent,
            endedAt: endedAt,
            reason: reason
        )
    }

    private static func closeActiveIntent(
        _ state: inout SessionState,
        intent: Intent,
        endedAt: Date,
        reason: TerminalReason
    ) {
        state.completedIntents.append(
            CompletedIntent(
                intent: intent,
                endedAt: endedAt,
                reason: reason
            )
        )
        ScheduleSessionReducer.closeActiveOccurrence(
            &state,
            intent: intent,
            endedAt: endedAt,
            reason: reason
        )
        if
            let occurrence = state.activeRoutineRest,
            intent.routineOccurrenceID == occurrence.id
        {
            state.completedRoutineOccurrences.append(
                CompletedRoutineOccurrence(
                    occurrence: occurrence,
                    endedAt: endedAt,
                    reason: reason
                )
            )
            if
                reason == .endedEarly,
                occurrence.kind == .long,
                endedAt.timeIntervalSince(intent.startedAt)
                    >= intent.clockAnchor.plannedDuration / 2
            {
                state.routineCompletedFocusCount = 0
            }
        }
        state.activeRoutineRest = nil
        state.activeIntent = nil
    }

    private static func currentInstance(
        in state: SessionState
    ) -> WorkdayInstance? {
        guard let id = state.currentWorkdayInstanceID else {
            return nil
        }
        return state.workdayInstances.first { $0.id == id }
    }

    private static func containsIntent(
        _ id: UUID,
        in state: SessionState
    ) -> Bool {
        state.activeIntent?.id == id
            || state.completedIntents.contains { $0.intent.id == id }
    }

    private static func containsOccurrence(
        _ id: UUID,
        in state: SessionState
    ) -> Bool {
        state.pendingRoutineRest?.id == id
            || state.activeRoutineRest?.id == id
            || state.completedRoutineOccurrences.contains {
                $0.occurrence.id == id
            }
    }

    private static func eventDate(
        for intent: Intent,
        at reading: ClockReading
    ) -> Date {
        let anchor = intent.clockAnchor
        guard
            anchor.continuousStartedAt.scopeID
                == reading.continuousTime.scopeID
        else {
            return reading.wallTime
        }
        return anchor.wallStartedAt.addingTimeInterval(
            anchor.elapsedDurationBeforeContinuousAnchor
                + reading.continuousTime.seconds
                - anchor.continuousStartedAt.seconds
        )
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite
    }
}
