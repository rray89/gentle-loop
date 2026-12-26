import Foundation

public enum IntentDeadlinePresence: Equatable, Sendable {
    case active
    case away
}

public struct UncleanRelaunchContext: Equatable, Sendable {
    public let lastDurableObservation: ClockReading
    public let greatestTrustedWallTime: Date

    public init(
        lastDurableObservation: ClockReading,
        greatestTrustedWallTime: Date
    ) {
        self.lastDurableObservation = lastDurableObservation
        self.greatestTrustedWallTime = greatestTrustedWallTime
    }
}

public enum SessionAction: Equatable, Sendable {
    case pauseReminders(until: PauseUntil)
    case resumeAutomation
    case restrictAccess(reason: AccessRestrictionReason)
    case quarantineForOnboarding
    case restorePaidAccess
    case startManualIntent(id: UUID, kind: IntentKind, duration: TimeInterval)
    case endCurrentIntent
    case reconcileDeadline(presence: IntentDeadlinePresence)
    case reconcileSchedule(ScheduleReconciliationContext)
    case beginPendingScheduleOccurrence(
        presence: IntentDeadlinePresence,
        nextIntentID: UUID
    )
    case snoozePendingScheduleOccurrence(by: TimeInterval)
    case skipPendingScheduleOccurrence
    /// Closes a scheduled occurrence an earlier build queued, as superseded
    /// by today's plan, once the planner app's executor owns reminders. It
    /// is never started.
    case retirePendingScheduleOccurrence
    case reconcileRoutine(RoutineReconciliationContext)
    case skipPendingRoutineRest(RoutineReconciliationContext)
    case snoozePendingRoutineRest(by: TimeInterval)
    case beginPendingRoutineRest(RoutineReconciliationContext)
    case extendCurrentRest(by: TimeInterval, hardEnd: Date?)
    case endCurrentRoutineRest(RoutineReconciliationContext)
    case stopForToday
    case setHistoryRetention(HistoryRetentionPolicy)
    case dismissProtectionSuppression
    case deleteHistory(HistoryDeletionContext)
    case reconcileClockDiscontinuity(lastTrustedObservation: ClockReading)
    case reconcileUncleanRelaunch(UncleanRelaunchContext)
}

public struct SessionCommand: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let clock: ClockReading
    public let action: SessionAction

    public var issuedAt: Date {
        clock.wallTime
    }

    public init(id: UUID, clock: ClockReading, action: SessionAction) {
        self.id = id
        self.clock = clock
        self.action = action
    }
}

/// Whether this call executed a command or returned its durable prior result.
public enum ReductionDisposition: Equatable, Sendable {
    case executed
    case replayed
}

public struct SessionReduction: Equatable, Sendable {
    public let state: SessionState
    public let result: SessionCommandResult
    public let disposition: ReductionDisposition

    public init(
        state: SessionState,
        result: SessionCommandResult,
        disposition: ReductionDisposition
    ) {
        self.state = state
        self.result = result
        self.disposition = disposition
    }
}

public enum SessionReducer {
    public static func reduce(
        _ state: SessionState,
        command: SessionCommand
    ) -> SessionReduction {
        if let originalResult = state.commandResultsByID[command.id] {
            return SessionReduction(
                state: state,
                result: originalResult,
                disposition: .replayed
            )
        }

        var nextState = state

        guard
            command.issuedAt.timeIntervalSinceReferenceDate.isFinite,
            command.clock.continuousTime.seconds.isFinite
        else {
            return rejected(
                nextState,
                commandID: command.id,
                because: .invalidClockReading
            )
        }

        if
            let activeIntent = nextState.activeIntent,
            !activeIntent.clockAnchor.plannedDuration.isFinite
                || activeIntent.clockAnchor.plannedDuration <= 0
                || !activeIntent.clockAnchor.wallStartedAt
                    .timeIntervalSinceReferenceDate.isFinite
                || !activeIntent.clockAnchor.continuousStartedAt
                    .seconds.isFinite
                || !activeIntent.clockAnchor
                    .elapsedDurationBeforeContinuousAnchor.isFinite
                || activeIntent.clockAnchor
                    .elapsedDurationBeforeContinuousAnchor < 0
                || activeIntent.clockAnchor
                    .elapsedDurationBeforeContinuousAnchor
                    > activeIntent.clockAnchor.plannedDuration
                || !activeIntent.totalExtendedDuration.isFinite
                || activeIntent.totalExtendedDuration < 0
                || activeIntent.totalExtendedDuration > 15 * 60
                || activeIntent.totalExtendedDuration
                    > activeIntent.clockAnchor.plannedDuration
        {
            return rejected(
                nextState,
                commandID: command.id,
                because: .invalidActiveIntent
            )
        }

        if
            let activeIntent = nextState.activeIntent,
            !command.action.permitsUntrustedCommandClock
        {
            let anchor = activeIntent.clockAnchor
            guard
                anchor.continuousStartedAt.scopeID
                    == command.clock.continuousTime.scopeID
            else {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .continuousClockScopeMismatch
                )
            }
            guard
                command.clock.continuousTime.seconds
                    >= anchor.continuousStartedAt.seconds
            else {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .commandPredatesActiveIntent
                )
            }
        }

        switch command.action {
        case let .pauseReminders(until):
            ScheduleSessionReducer.closePending(
                &nextState,
                at: command.issuedAt,
                reason: .suppressedWhilePaused
            )
            RoutineSessionReducer.closePending(
                &nextState,
                at: command.issuedAt,
                reason: .suppressedWhilePaused
            )
            if nextState.activeIntent != nil {
                RoutineSessionReducer.closeActiveIntent(
                    &nextState,
                    at: command.clock,
                    reason: .pausedByUser
                )
            }
            nextState.automation = .paused(until: until)

        case .resumeAutomation:
            nextState.automation = .running
            nextState.historyDeletionAt = nil

        case let .restrictAccess(reason):
            closeProductionState(
                &nextState,
                command: command,
                reason: reason.terminalReason
            )
            nextState.automation = .suspendedForAccess
            nextState.protectionSuppression = nil

        case .quarantineForOnboarding:
            let priorAutomation = nextState.automation
            closeProductionState(
                &nextState,
                command: command,
                reason: .accessRestricted
            )
            if case .running = priorAutomation {
                nextState.automation = .suspendedForAccess
            } else {
                nextState.automation = priorAutomation
            }
            nextState.protectionSuppression = nil

        case .restorePaidAccess:
            if case .suspendedForAccess = nextState.automation {
                nextState.automation = .paused(until: .indefinitely)
            }

        case let .startManualIntent(id, kind, duration):
            guard nextState.automation != .suspendedForAccess else {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .accessSuspended
                )
            }
            guard duration.isFinite, duration > 0 else {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .invalidDuration
                )
            }
            guard !containsIntent(withID: id, in: nextState) else {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .duplicateIntentID
                )
            }

            if nextState.activeIntent != nil {
                RoutineSessionReducer.closeActiveIntent(
                    &nextState,
                    at: command.issuedAt,
                    reason: .replacedByManual
                )
            }
            RoutineSessionReducer.closePending(
                &nextState,
                at: command.issuedAt,
                reason: .blockedByManual
            )
            ScheduleSessionReducer.markPendingBlockedByManual(
                &nextState
            )
            nextState.activeIntent = Intent(
                id: id,
                kind: kind,
                source: .manual,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: command.issuedAt,
                    continuousStartedAt: command.clock.continuousTime,
                    plannedDuration: duration
                ),
                workdayInstanceID: nextState.currentWorkdayInstanceID
            )
            nextState.historyDeletionAt = nil

        case .endCurrentIntent:
            guard nextState.activeIntent != nil else {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .noActiveIntent
                )
            }
            RoutineSessionReducer.closeActiveIntent(
                &nextState,
                at: command.clock,
                reason: .endedEarly
            )

        case let .reconcileDeadline(presence):
            guard
                let activeIntent = nextState.activeIntent,
                activeIntent.authoritativeRemainingDuration(
                    at: command.clock
                ) == 0
            else {
                return applied(nextState, commandID: command.id)
            }

            let reason: TerminalReason = presence == .active
                ? .completed
                : .elapsedWhileAway
            nextState.completedIntents.append(
                CompletedIntent(
                    intent: activeIntent,
                    endedAt: activeIntent.plannedEnd,
                    reason: reason
                )
            )
            nextState.activeIntent = nil
            if
                let occurrence = nextState.activeRoutineRest,
                activeIntent.routineOccurrenceID == occurrence.id
            {
                nextState.completedRoutineOccurrences.append(
                    CompletedRoutineOccurrence(
                        occurrence: occurrence,
                        endedAt: activeIntent.plannedEnd,
                        reason: reason
                    )
                )
                if occurrence.kind == .long {
                    nextState.routineCompletedFocusCount = 0
                }
                nextState.activeRoutineRest = nil
            }
            ScheduleSessionReducer.closeActiveOccurrence(
                &nextState,
                intent: activeIntent,
                endedAt: activeIntent.plannedEnd,
                reason: reason
            )
            if
                presence == .active,
                activeIntent.kind == .focus,
                activeIntent.source == .routine
            {
                nextState.routineCompletedFocusCount += 1
            }

        case let .reconcileSchedule(context):
            switch ScheduleSessionReducer.reconcile(
                nextState,
                command: command,
                context: context
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .beginPendingScheduleOccurrence(
            presence,
            nextIntentID
        ):
            switch ScheduleSessionReducer.beginPending(
                nextState,
                command: command,
                presence: presence,
                nextIntentID: nextIntentID
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .snoozePendingScheduleOccurrence(duration):
            switch ScheduleSessionReducer.snoozePending(
                nextState,
                duration: duration
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case .skipPendingScheduleOccurrence:
            switch ScheduleSessionReducer.skipPending(
                nextState,
                at: command.issuedAt
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case .retirePendingScheduleOccurrence:
            switch ScheduleSessionReducer.retirePending(
                nextState,
                at: command.issuedAt
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .reconcileRoutine(context):
            switch RoutineSessionReducer.reconcile(
                nextState,
                command: command,
                context: context
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .skipPendingRoutineRest(context):
            switch RoutineSessionReducer.skipPendingRest(
                nextState,
                command: command,
                context: context
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .snoozePendingRoutineRest(duration):
            switch RoutineSessionReducer.snoozePendingRest(
                nextState,
                duration: duration
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .beginPendingRoutineRest(context):
            switch RoutineSessionReducer.beginPendingRest(
                nextState,
                command: command,
                context: context
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .extendCurrentRest(duration, hardEnd):
            switch RoutineSessionReducer.extendCurrentRest(
                nextState,
                command: command,
                duration: duration,
                hardEnd: hardEnd
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .endCurrentRoutineRest(context):
            switch RoutineSessionReducer.endCurrentRoutineRest(
                nextState,
                command: command,
                context: context
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case .stopForToday:
            switch RoutineSessionReducer.stopForToday(
                nextState,
                command: command
            ) {
            case let .applied(state):
                nextState = state
            case let .rejected(reason):
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: reason
                )
            }

        case let .setHistoryRetention(policy):
            HistoryRetentionPruner.prune(
                &nextState,
                policy: policy,
                through: command.issuedAt
            )

        case .dismissProtectionSuppression:
            nextState.protectionSuppression = nil

        case let .deleteHistory(context):
            if
                let workWindow = context.currentWorkWindow,
                !workWindow.contains(command.issuedAt)
            {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .invalidHistoryDeletionContext
                )
            }
            // Run the normal terminal transitions before removing product
            // history so active and pending state cannot disappear without
            // exercising their shared close semantics.
            RoutineSessionReducer.closeActiveIntent(
                &nextState,
                at: command.clock,
                reason: .historyDeleted
            )
            ScheduleSessionReducer.closePending(
                &nextState,
                at: command.issuedAt,
                reason: .historyDeleted
            )
            RoutineSessionReducer.closePending(
                &nextState,
                at: command.issuedAt,
                reason: .historyDeleted
            )
            nextState.completedIntents.removeAll(keepingCapacity: false)
            nextState.activeRoutineRest = nil
            nextState.completedRoutineOccurrences.removeAll(
                keepingCapacity: false
            )
            nextState.activeScheduleOccurrence = nil
            nextState.completedScheduleOccurrences.removeAll(
                keepingCapacity: false
            )
            nextState.lastScheduleEvaluationAt = nil
            nextState.presenceTransitions.removeAll(
                keepingCapacity: false
            )
            nextState.routineCompletedFocusCount = 0
            nextState.routineCadenceSequence = 0
            nextState.automation = .paused(until: .indefinitely)
            nextState.historyDeletionAt = command.issuedAt
            nextState.protectionSuppression = nil

            if let workWindow = context.currentWorkWindow {
                let fresh = WorkdayInstance(
                    id: context.newWorkdayInstanceID,
                    logicalWorkdayID:
                        context.newLogicalWorkdayID,
                    ruleID: workWindow.ruleID,
                    ruleRevision: workWindow.ruleRevision,
                    lineageSegment: 0,
                    localDayKey: workWindow.localDayKey,
                    startAt: command.issuedAt,
                    endAt: workWindow.endAt,
                    timeZoneIdentifier:
                        workWindow.timeZoneIdentifier,
                    utcOffsetAtStart:
                        workWindow.utcOffsetAtStart
                )
                nextState.workdayInstances = [fresh]
                nextState.currentWorkdayInstanceID = fresh.id
                nextState.routineLogicalWorkdayID =
                    fresh.logicalWorkdayID
            } else {
                nextState.workdayInstances.removeAll(
                    keepingCapacity: false
                )
                nextState.currentWorkdayInstanceID = nil
                nextState.routineLogicalWorkdayID = nil
            }

        case let .reconcileClockDiscontinuity(lastTrustedObservation):
            let hasRecoverableState = nextState.activeIntent != nil
                || nextState.pendingScheduleOccurrence != nil
                || nextState.pendingRoutineRest != nil
            if
                hasRecoverableState,
                !lastTrustedObservation.wallTime
                    .timeIntervalSinceReferenceDate.isFinite
                    || !lastTrustedObservation.continuousTime
                        .seconds.isFinite
            {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .invalidTrustedObservation
                )
            }
            if
                let activeIntent = nextState.activeIntent,
                !isValidTrustedObservation(
                    lastTrustedObservation,
                    for: activeIntent
                )
            {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .invalidTrustedObservation
                )
            }
            nextState.lastScheduleEvaluationAt = command.issuedAt
            if !hasProtectedPendingSchedule(nextState) {
                ScheduleSessionReducer.closePending(
                    &nextState,
                    at: lastTrustedObservation.wallTime,
                    reason: .clockDiscontinuity
                )
            }
            if
                nextState.pendingRoutineRest?
                    .pendingProtectionConfidence == nil
            {
                RoutineSessionReducer.closePending(
                    &nextState,
                    at: lastTrustedObservation.wallTime,
                    reason: .clockDiscontinuity
                )
            }
            guard nextState.activeIntent != nil else {
                return applied(nextState, commandID: command.id)
            }
            closeRecoveredIntent(
                &nextState,
                at: lastTrustedObservation,
                reason: .clockDiscontinuity
            )

        case let .reconcileUncleanRelaunch(context):
            let hasRecoverableState = nextState.activeIntent != nil
                || nextState.pendingScheduleOccurrence != nil
                || nextState.pendingRoutineRest != nil
            if
                hasRecoverableState,
                !context.lastDurableObservation.wallTime
                    .timeIntervalSinceReferenceDate.isFinite
                    || !context.lastDurableObservation.continuousTime
                        .seconds.isFinite
                    || !context.greatestTrustedWallTime
                        .timeIntervalSinceReferenceDate.isFinite
                    || context.lastDurableObservation.wallTime
                        > context.greatestTrustedWallTime
            {
                return rejected(
                    nextState,
                    commandID: command.id,
                    because: .invalidRecoveryContext
                )
            }
            if let activeIntent = nextState.activeIntent {
                guard
                    isValidTrustedObservation(
                        context.lastDurableObservation,
                        for: activeIntent
                    )
                else {
                    return rejected(
                        nextState,
                        commandID: command.id,
                        because: .invalidRecoveryContext
                    )
                }
            }
            nextState.lastScheduleEvaluationAt = command.issuedAt
            let reason: TerminalReason = command.issuedAt
                < context.greatestTrustedWallTime
                ? .clockDiscontinuity
                : .uncleanExit
            if !hasProtectedPendingSchedule(nextState) {
                ScheduleSessionReducer.closePending(
                    &nextState,
                    at: context.lastDurableObservation.wallTime,
                    reason: reason
                )
            }
            if
                nextState.pendingRoutineRest?
                    .pendingProtectionConfidence == nil
            {
                RoutineSessionReducer.closePending(
                    &nextState,
                    at: context.lastDurableObservation.wallTime,
                    reason: reason
                )
            }
            guard nextState.activeIntent != nil else {
                return applied(nextState, commandID: command.id)
            }
            closeRecoveredIntent(
                &nextState,
                at: context.lastDurableObservation,
                reason: reason
            )
        }

        if
            nextState.activeIntent?.kind == .timedRest,
            nextState.activeIntent?.id != state.activeIntent?.id
        {
            nextState.protectionSuppression = nil
        }
        return applied(nextState, commandID: command.id)
    }

    /// Closes the intent a recovery found open. One that was never seen running
    /// after its start is not recorded: it has no length, and the store refuses
    /// a record without one.
    private static func closeRecoveredIntent(
        _ state: inout SessionState,
        at observation: ClockReading,
        reason: TerminalReason
    ) {
        guard let intent = state.activeIntent else {
            return
        }
        RoutineSessionReducer.closeActiveIntent(
            &state,
            at: observation,
            reason: reason
        )
        if !intent.wasObservedRunning(at: observation) {
            state.completedIntents.removeAll { $0.intent.id == intent.id }
        }
    }

    private static func closeProductionState(
        _ state: inout SessionState,
        command: SessionCommand,
        reason: TerminalReason
    ) {
        if
            let workdayID = state.currentWorkdayInstanceID,
            let workday = state.workdayInstances.first(
                where: { $0.id == workdayID }
            ),
            command.issuedAt >= workday.startAt,
            command.issuedAt <= workday.endAt
        {
            state.presenceTransitions.removeAll {
                $0.workdayInstanceID == workdayID
                    && $0.at > command.issuedAt
            }
            try? PresenceHistoryRecorder.record(
                .unknown,
                for: workdayID,
                at: command.issuedAt,
                id: command.id,
                in: &state
            )
        }
        ScheduleSessionReducer.closePending(
            &state,
            at: command.issuedAt,
            reason: reason
        )
        RoutineSessionReducer.closePending(
            &state,
            at: command.issuedAt,
            reason: reason
        )
        if state.activeIntent != nil {
            RoutineSessionReducer.closeActiveIntent(
                &state,
                at: command.clock,
                reason: reason
            )
        }
    }

    private static func rejected(
        _ state: SessionState,
        commandID: UUID,
        because reason: SessionRejectionReason
    ) -> SessionReduction {
        var recordedState = state
        let result = SessionCommandResult.rejected(reason)
        recordedState.commandResultsByID[commandID] = result
        return SessionReduction(
            state: recordedState,
            result: result,
            disposition: .executed
        )
    }

    private static func applied(
        _ state: SessionState,
        commandID: UUID
    ) -> SessionReduction {
        var recordedState = state
        let result = SessionCommandResult.applied
        recordedState.commandResultsByID[commandID] = result
        return SessionReduction(
            state: recordedState,
            result: result,
            disposition: .executed
        )
    }

    private static func containsIntent(
        withID id: UUID,
        in state: SessionState
    ) -> Bool {
        state.activeIntent?.id == id
            || state.completedIntents.contains { $0.intent.id == id }
    }

    private static func hasProtectedPendingSchedule(
        _ state: SessionState
    ) -> Bool {
        guard let reason = state.pendingScheduleOccurrence?.reason else {
            return false
        }
        return reason == .protectionBlocked
            || reason == .protectionUnknown
    }

    private static func isValidTrustedObservation(
        _ observation: ClockReading,
        for intent: Intent
    ) -> Bool {
        let anchor = intent.clockAnchor
        return observation.continuousTime.scopeID
                == anchor.continuousStartedAt.scopeID
            && observation.continuousTime.seconds.isFinite
            && observation.continuousTime.seconds
                >= anchor.continuousStartedAt.seconds
            && observation.wallTime.timeIntervalSinceReferenceDate.isFinite
            && observation.wallTime >= intent.startedAt
    }
}

private extension SessionAction {
    var permitsUntrustedCommandClock: Bool {
        switch self {
        case .reconcileClockDiscontinuity, .reconcileUncleanRelaunch:
            return true

        default:
            return false
        }
    }
}
