import Foundation

enum ScheduleMutation {
    case applied(SessionState)
    case rejected(SessionRejectionReason)
}

enum ScheduleSessionReducer {
    static func reconcile(
        _ state: SessionState,
        command: SessionCommand,
        context: ScheduleReconciliationContext
    ) -> ScheduleMutation {
        let occurrences = validOccurrences(context)

        var nextState = state
        nextState.lastScheduleEvaluationAt = command.issuedAt
        if
            case let .paused(until: .date(date)) =
                nextState.automation,
            date <= command.issuedAt
        {
            nextState.automation = .running
        }

        if let pending = nextState.pendingScheduleOccurrence {
            return reconcilePending(
                &nextState,
                pending: pending,
                command: command,
                context: context
            )
        }
        if nextState.activeScheduleOccurrence != nil {
            return .applied(nextState)
        }

        for occurrence in occurrences {
            guard
                occurrence.scheduledStartAt <= command.issuedAt,
                !contains(occurrence.id, in: nextState)
            else {
                continue
            }

            let terminalBoundary = min(
                occurrence.graceEndsAt,
                occurrence.scheduledEndAt
            )
            if command.issuedAt >= terminalBoundary {
                complete(
                    &nextState,
                    occurrence: occurrence,
                    endedAt: terminalBoundary,
                    reason: expiryReason(
                        for: occurrence,
                        state: nextState,
                        presence: context.presence,
                        pendingReason: nil
                    )
                )
                continue
            }

            guard case .running = nextState.automation else {
                complete(
                    &nextState,
                    occurrence: occurrence,
                    endedAt: command.issuedAt,
                    reason: suppressionReason(
                        for: nextState.automation
                    )
                )
                continue
            }

            if nextState.activeIntent?.source == .manual {
                nextState.pendingScheduleOccurrence =
                    PendingScheduleOccurrence(
                        occurrence: occurrence,
                        reason: .blockedByManual,
                        eligibleAt: command.issuedAt
                    )
                return .applied(nextState)
            }

            if nextState.activeIntent?.source == .routine {
                RoutineSessionReducer.closeActiveIntent(
                    &nextState,
                    at: command.clock,
                    reason: .supersededBySchedule
                )
            }
            RoutineSessionReducer.closePending(
                &nextState,
                at: command.issuedAt,
                reason: .supersededBySchedule
            )

            if context.presence == .away {
                nextState.pendingScheduleOccurrence =
                    PendingScheduleOccurrence(
                        occurrence: occurrence,
                        reason: .away,
                        eligibleAt: command.issuedAt
                    )
                return .applied(nextState)
            }
            if occurrence.startPolicy == .notify {
                nextState.pendingScheduleOccurrence =
                    PendingScheduleOccurrence(
                        occurrence: occurrence,
                        reason: .awaitingConfirmation,
                        eligibleAt: command.issuedAt
                )
                return .applied(nextState)
            }
            if
                occurrence.kind == .rest,
                let protectedPending = protectedPendingOccurrence(
                    occurrence,
                    at: command.issuedAt,
                    protection: context.protection
                )
            {
                nextState.pendingScheduleOccurrence =
                    protectedPending
                return .applied(nextState)
            }
            guard
                start(
                    &nextState,
                    occurrence: occurrence,
                    at: command.clock,
                    intentID: context.nextIntentID
                )
            else {
                return .rejected(.duplicateIntentID)
            }
            return .applied(nextState)
        }
        return .applied(nextState)
    }

    static func beginPending(
        _ state: SessionState,
        command: SessionCommand,
        presence: IntentDeadlinePresence,
        nextIntentID: UUID
    ) -> ScheduleMutation {
        guard let pending = state.pendingScheduleOccurrence else {
            return .rejected(.noPendingScheduleOccurrence)
        }
        guard
            !state.completedScheduleOccurrences.contains(where: {
                $0.occurrence.id.logicalSlot
                    == pending.occurrence.id.logicalSlot
            })
        else {
            return .rejected(.duplicateOccurrenceID)
        }
        let latestStart = min(
            pending.occurrence.graceEndsAt,
            pending.occurrence.scheduledEndAt
        )
        guard
            presence == .active,
            case .running = state.automation,
            (
                command.issuedAt >= pending.eligibleAt
                    || pending.reason == .protectionBlocked
                    || pending.reason == .protectionUnknown
            ),
            command.issuedAt < latestStart
        else {
            return .rejected(.invalidScheduleContext)
        }

        var nextState = state
        if nextState.activeIntent?.source == .manual {
            return .rejected(.invalidScheduleContext)
        }
        if nextState.activeIntent?.source == .routine {
            RoutineSessionReducer.closeActiveIntent(
                &nextState,
                at: command.clock,
                reason: .supersededBySchedule
            )
        }
        RoutineSessionReducer.closePending(
            &nextState,
            at: command.issuedAt,
            reason: .supersededBySchedule
        )
        nextState.pendingScheduleOccurrence = nil
        guard
            start(
                &nextState,
                occurrence: pending.occurrence,
                at: command.clock,
                intentID: nextIntentID,
                totalSnoozedDuration:
                    pending.totalSnoozedDuration
            )
        else {
            return .rejected(.duplicateIntentID)
        }
        return .applied(nextState)
    }

    static func snoozePending(
        _ state: SessionState,
        duration: TimeInterval
    ) -> ScheduleMutation {
        guard let pending = state.pendingScheduleOccurrence else {
            return .rejected(.noPendingScheduleOccurrence)
        }
        guard duration.isFinite, duration > 0 else {
            return .rejected(.invalidDuration)
        }
        let total = pending.totalSnoozedDuration + duration
        let proposedEligibility = pending.eligibleAt.addingTimeInterval(
            duration
        )
        let latestStart = min(
            pending.occurrence.graceEndsAt,
            pending.occurrence.scheduledEndAt
        )
        guard total <= 30 * 60, proposedEligibility < latestStart else {
            return .rejected(.scheduleLimitExceeded)
        }
        var nextState = state
        nextState.pendingScheduleOccurrence = pending.snoozed(
            by: duration
        )
        return .applied(nextState)
    }

    static func skipPending(
        _ state: SessionState,
        at date: Date
    ) -> ScheduleMutation {
        guard state.pendingScheduleOccurrence != nil else {
            return .rejected(.noPendingScheduleOccurrence)
        }
        var nextState = state
        closePending(
            &nextState,
            at: date,
            reason: state.pendingScheduleOccurrence?
                .occurrence.kind == .focus
                ? .cancelledByUser
                : .skipped
        )
        return .applied(nextState)
    }

    /// A queued occurrence superseded by the planner app's own execution.
    static func retirePending(
        _ state: SessionState,
        at date: Date
    ) -> ScheduleMutation {
        guard state.pendingScheduleOccurrence != nil else {
            return .rejected(.noPendingScheduleOccurrence)
        }
        var nextState = state
        closePending(&nextState, at: date, reason: .supersededBySchedule)
        return .applied(nextState)
    }

    static func closePending(
        _ state: inout SessionState,
        at date: Date,
        reason: TerminalReason
    ) {
        guard let pending = state.pendingScheduleOccurrence else {
            return
        }
        complete(
            &state,
            occurrence: pending.occurrence.recordingSnooze(
                pending.totalSnoozedDuration
            ),
            endedAt: date,
            reason: reason
        )
        state.pendingScheduleOccurrence = nil
    }

    static func markPendingBlockedByManual(
        _ state: inout SessionState
    ) {
        guard let pending = state.pendingScheduleOccurrence else {
            return
        }
        state.pendingScheduleOccurrence = pending.updating(
            reason: .blockedByManual,
            eligibleAt: pending.eligibleAt
        )
    }

    static func closeActiveOccurrence(
        _ state: inout SessionState,
        intent: Intent,
        endedAt: Date,
        reason: TerminalReason
    ) {
        guard
            let occurrence = state.activeScheduleOccurrence,
            intent.source == .schedule,
            intent.scheduleOccurrenceID == occurrence.id
        else {
            return
        }
        complete(
            &state,
            occurrence: occurrence,
            endedAt: endedAt,
            reason: reason
        )
        state.activeScheduleOccurrence = nil
    }

    private static func reconcilePending(
        _ state: inout SessionState,
        pending: PendingScheduleOccurrence,
        command: SessionCommand,
        context: ScheduleReconciliationContext
    ) -> ScheduleMutation {
        var pending = pending
        let occurrence = pending.occurrence
        let terminalBoundary = min(
            occurrence.graceEndsAt,
            occurrence.scheduledEndAt
        )
        if command.issuedAt >= terminalBoundary {
            let reason = expiryReason(
                for: occurrence,
                state: state,
                presence: context.presence,
                pendingReason: pending.reason
            )
            if
                reason == .suppressedByProtection,
                let confidence = protectionConfidence(
                    for: pending.reason
                )
            {
                state.protectionSuppression =
                    ProtectionSuppressionRecord(
                        source: .schedule,
                        confidence: confidence,
                        suppressedAt: terminalBoundary
                    )
            }
            closePending(
                &state,
                at: terminalBoundary,
                reason: reason
            )
            return .applied(state)
        }
        guard case .running = state.automation else {
            closePending(
                &state,
                at: command.issuedAt,
                reason: suppressionReason(for: state.automation)
            )
            return .applied(state)
        }

        if state.activeIntent?.source == .manual {
            if pending.reason != .blockedByManual {
                state.pendingScheduleOccurrence = pending.updating(
                    reason: .blockedByManual,
                    eligibleAt: pending.eligibleAt
                )
            }
            return .applied(state)
        }
        if pending.reason == .blockedByManual {
            pending = pending.updating(
                reason: occurrence.startPolicy == .notify
                    ? .awaitingConfirmation
                    : .away,
                eligibleAt: max(
                    pending.eligibleAt,
                    command.issuedAt
                )
            )
            state.pendingScheduleOccurrence = pending
        }
        if context.presence == .away {
            if pending.reason != .away {
                state.pendingScheduleOccurrence = pending.updating(
                    reason: .away,
                    eligibleAt: pending.eligibleAt
                )
            }
            return .applied(state)
        }
        if occurrence.startPolicy == .notify {
            if pending.reason == .away {
                state.pendingScheduleOccurrence = pending.updating(
                    reason: .awaitingConfirmation,
                    eligibleAt: pending.eligibleAt
                )
            }
            return .applied(state)
        }

        if
            pending.totalSnoozedDuration > 0,
            command.issuedAt < pending.eligibleAt
        {
            return .applied(state)
        }

        if occurrence.kind == .rest {
            switch context.protection {
            case .clear:
                break
            case .blocked:
                if
                    pending.reason == .protectionBlocked,
                    command.issuedAt < pending.eligibleAt
                {
                    return .applied(state)
                }
                let remainingProtection = max(
                    0,
                    30 * 60
                        - pending.totalProtectionDeferredDuration
                )
                let duration = min(
                    5 * 60,
                    remainingProtection,
                    terminalBoundary.timeIntervalSince(
                        command.issuedAt
                    )
                )
                guard duration > 0 else {
                    state.protectionSuppression =
                        ProtectionSuppressionRecord(
                            source: .schedule,
                            confidence: .blocked,
                            suppressedAt: command.issuedAt
                        )
                    closePending(
                        &state,
                        at: command.issuedAt,
                        reason: .suppressedByProtection
                    )
                    return .applied(state)
                }
                state.pendingScheduleOccurrence =
                    pending.deferredByProtection(
                        from: command.issuedAt,
                        by: duration,
                        reason: .protectionBlocked
                    )
                return .applied(state)
            case .unknown:
                if
                    pending.reason != .protectionUnknown
                        || command.issuedAt >= pending.eligibleAt
                {
                    let duration = min(
                        30,
                        terminalBoundary.timeIntervalSince(
                            command.issuedAt
                        )
                    )
                    state.pendingScheduleOccurrence =
                        pending.reevaluatingProtection(
                            at: command.issuedAt,
                            after: duration,
                            reason: .protectionUnknown
                        )
                }
                return .applied(state)
            }
        }

        if state.activeIntent?.source == .routine {
            RoutineSessionReducer.closeActiveIntent(
                &state,
                at: command.clock,
                reason: .supersededBySchedule
            )
        }
        RoutineSessionReducer.closePending(
            &state,
            at: command.issuedAt,
            reason: .supersededBySchedule
        )
        state.pendingScheduleOccurrence = nil
        guard
            start(
                &state,
                occurrence: occurrence,
                at: command.clock,
                intentID: context.nextIntentID,
                totalSnoozedDuration:
                    pending.totalSnoozedDuration
            )
        else {
            return .rejected(.duplicateIntentID)
        }
        return .applied(state)
    }

    private static func protectionConfidence(
        for reason: SchedulePendingReason
    ) -> RoutineProtectionConfidence? {
        switch reason {
        case .protectionBlocked:
            .blocked
        case .protectionUnknown:
            .unknown
        case .awaitingConfirmation, .away, .blockedByManual:
            nil
        }
    }

    private static func protectedPendingOccurrence(
        _ occurrence: ScheduleOccurrence,
        at date: Date,
        protection: RoutineProtectionConfidence
    ) -> PendingScheduleOccurrence? {
        let terminalBoundary = min(
            occurrence.graceEndsAt,
            occurrence.scheduledEndAt
        )
        switch protection {
        case .clear:
            return nil
        case .blocked:
            let duration = min(
                5 * 60,
                terminalBoundary.timeIntervalSince(date)
            )
            return PendingScheduleOccurrence(
                occurrence: occurrence,
                reason: .protectionBlocked,
                eligibleAt: date.addingTimeInterval(duration),
                totalProtectionDeferredDuration: duration
            )
        case .unknown:
            return PendingScheduleOccurrence(
                occurrence: occurrence,
                reason: .protectionUnknown,
                eligibleAt: min(
                    date.addingTimeInterval(30),
                    terminalBoundary
                )
            )
        }
    }

    private static func start(
        _ state: inout SessionState,
        occurrence: ScheduleOccurrence,
        at reading: ClockReading,
        intentID: UUID,
        totalSnoozedDuration: TimeInterval = 0
    ) -> Bool {
        let remaining = occurrence.scheduledEndAt.timeIntervalSince(
            reading.wallTime
        )
        guard
            state.activeIntent == nil,
            state.activeScheduleOccurrence == nil,
            remaining > 0,
            !state.completedScheduleOccurrences.contains(where: {
                $0.occurrence.id.logicalSlot
                    == occurrence.id.logicalSlot
            }),
            !containsIntent(intentID, in: state)
        else {
            return false
        }
        state.activeIntent = Intent(
            id: intentID,
            kind: occurrence.kind.intentKind,
            source: .schedule,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: reading.wallTime,
                continuousStartedAt: reading.continuousTime,
                plannedDuration: remaining
            ),
            workdayInstanceID: state.currentWorkdayInstanceID,
            routineOccurrenceID: nil,
            scheduleOccurrenceID: occurrence.id
        )
        state.activeScheduleOccurrence = occurrence.recordingSnooze(
            totalSnoozedDuration
        )
        return true
    }

    private static func complete(
        _ state: inout SessionState,
        occurrence: ScheduleOccurrence,
        endedAt: Date,
        reason: TerminalReason
    ) {
        guard
            !state.completedScheduleOccurrences.contains(where: {
                $0.occurrence.id.logicalSlot
                    == occurrence.id.logicalSlot
            })
        else {
            return
        }
        state.completedScheduleOccurrences.append(
            CompletedScheduleOccurrence(
                occurrence: occurrence,
                endedAt: endedAt,
                reason: reason
            )
        )
    }

    private static func expiryReason(
        for occurrence: ScheduleOccurrence,
        state: SessionState,
        presence: IntentDeadlinePresence,
        pendingReason: SchedulePendingReason?
    ) -> TerminalReason {
        if state.activeIntent?.source == .manual {
            return .blockedByManual
        }
        guard case .running = state.automation else {
            return suppressionReason(for: state.automation)
        }
        if
            occurrence.kind == .rest,
            pendingReason == .away || presence == .away
        {
            return .suppressedWhileAway
        }
        if
            pendingReason == .protectionBlocked
                || pendingReason == .protectionUnknown
        {
            return .suppressedByProtection
        }
        return .missed
    }

    private static func suppressionReason(
        for automation: AutomationState
    ) -> TerminalReason {
        switch automation {
        case .stoppedForLogicalWorkday:
            .stoppedForToday
        case .running:
            .missed
        case .paused:
            .suppressedWhilePaused
        case .suspendedForAccess:
            .accessRestricted
        }
    }

    private static func validOccurrences(
        _ context: ScheduleReconciliationContext
    ) -> [ScheduleOccurrence] {
        var ids = Set<ScheduleOccurrenceID>()
        return context.occurrences.filter { occurrence in
            guard
                occurrence.id.ruleRevision >= 0,
                !occurrence.id.logicalLocalDate.isEmpty,
                occurrence.scheduledStartAt
                    .timeIntervalSinceReferenceDate.isFinite,
                occurrence.scheduledEndAt
                    .timeIntervalSinceReferenceDate.isFinite,
                occurrence.graceEndsAt
                    .timeIntervalSinceReferenceDate.isFinite,
                occurrence.scheduledStartAt
                    < occurrence.scheduledEndAt,
                occurrence.graceEndsAt
                    >= occurrence.scheduledStartAt,
                occurrence.graceEndsAt.timeIntervalSince(
                    occurrence.scheduledStartAt
                ) <= 30 * 60,
                TimeZone(identifier: occurrence.timeZoneIdentifier) != nil
            else {
                return false
            }
            return ids.insert(occurrence.id).inserted
        }
    }

    private static func contains(
        _ id: ScheduleOccurrenceID,
        in state: SessionState
    ) -> Bool {
        state.pendingScheduleOccurrence.map {
            $0.occurrence.id.logicalSlot == id.logicalSlot
        } == true
            || state.activeScheduleOccurrence.map {
                $0.id.logicalSlot == id.logicalSlot
            } == true
            || state.completedScheduleOccurrences.contains {
                $0.occurrence.id.logicalSlot == id.logicalSlot
            }
    }

    private static func containsIntent(
        _ id: UUID,
        in state: SessionState
    ) -> Bool {
        state.activeIntent?.id == id
            || state.completedIntents.contains { $0.intent.id == id }
    }
}
