import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Recurring schedule reducer")
struct ScheduleReducerTests {
    private let scopeID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000710"
    )!
    private let ruleID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000711"
    )!
    private let secondaryRuleID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000724"
    )!
    private let scheduledIntentID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000712"
    )!

    @Test("An auto-start focus retains the original absolute end")
    func autoStartRetainsOriginalEnd() {
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )
        let reading = clock(wall: 10_300, continuous: 300)

        let result = reconcile(
            emptyState(),
            at: reading,
            occurrences: [occurrence],
            presence: .active
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent?.id == scheduledIntentID)
        #expect(result.state.activeIntent?.source == .schedule)
        #expect(result.state.activeIntent?.kind == .focus)
        #expect(
            result.state.activeIntent?.scheduleOccurrenceID
                == occurrence.id
        )
        #expect(
            result.state.activeIntent?.plannedEnd
                == Date(timeIntervalSince1970: 11_800)
        )
        #expect(result.state.activeScheduleOccurrence == occurrence)
        #expect(result.state.pendingScheduleOccurrence == nil)
    }

    @Test(
        "Grace is start-inclusive and its configured end is exclusive"
    )
    func graceIntervalBoundaries() {
        let zeroGrace = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 0
        )
        let maximumGrace = occurrence(
            ruleID: secondaryRuleID,
            kind: .focus,
            policy: .notify,
            start: 20_000,
            duration: 3_600,
            grace: 1_800
        )

        let zeroAtStart = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [zeroGrace],
            presence: .active
        )
        let beforeMaximumEnd = reconcile(
            emptyState(),
            at: clock(wall: 21_799, continuous: 11_899),
            occurrences: [maximumGrace],
            presence: .active
        )
        let atMaximumEnd = reconcile(
            emptyState(),
            at: clock(wall: 21_800, continuous: 11_900),
            occurrences: [maximumGrace],
            presence: .active
        )

        #expect(zeroAtStart.state.activeIntent == nil)
        #expect(
            zeroAtStart.state.completedScheduleOccurrences
                .last?.reason == .missed
        )
        #expect(
            beforeMaximumEnd.state.pendingScheduleOccurrence?
                .occurrence.id == maximumGrace.id
        )
        #expect(atMaximumEnd.state.pendingScheduleOccurrence == nil)
        #expect(
            atMaximumEnd.state.completedScheduleOccurrences
                .last?.reason == .missed
        )
        #expect(
            atMaximumEnd.state.completedScheduleOccurrences
                .last?.endedAt
                == maximumGrace.graceEndsAt
        )
    }

    @Test("Blocked protection defers an automatic scheduled rest")
    func blockedProtectionDefersAutomaticRest() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 3_600,
            grace: 1_800
        )

        let result = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active,
            protection: .blocked
        )

        #expect(result.state.activeIntent == nil)
        #expect(
            result.state.pendingScheduleOccurrence?.reason
                == .protectionBlocked
        )
        #expect(
            result.state.pendingScheduleOccurrence?.eligibleAt
                == Date(timeIntervalSince1970: 10_300)
        )
        #expect(
            result.state.pendingScheduleOccurrence?
                .totalProtectionDeferredDuration == 300
        )
    }

    @Test("Unknown protection never performs an automatic takeover")
    func unknownProtectionWaitsAndReevaluates() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active,
            protection: .unknown
        ).state

        let reevaluated = reconcile(
            pending,
            at: clock(wall: 10_030, continuous: 130),
            occurrences: [occurrence],
            presence: .active,
            protection: .unknown
        )

        #expect(reevaluated.state.activeIntent == nil)
        #expect(
            reevaluated.state.pendingScheduleOccurrence?.reason
                == .protectionUnknown
        )
        #expect(
            reevaluated.state.pendingScheduleOccurrence?.eligibleAt
                == Date(timeIntervalSince1970: 10_060)
        )
    }

    @Test("A clear reevaluation starts the same scheduled rest")
    func clearReevaluationStartsAutomaticRest() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active,
            protection: .unknown
        ).state

        let result = reconcile(
            pending,
            at: clock(wall: 10_010, continuous: 110),
            occurrences: [occurrence],
            presence: .active,
            protection: .clear
        )

        #expect(result.state.pendingScheduleOccurrence == nil)
        #expect(
            result.state.activeScheduleOccurrence?.id
                == occurrence.id
        )
        #expect(result.state.activeIntent?.kind == .timedRest)
    }

    @Test("A user can immediately begin a protected scheduled rest")
    func userOverridesProtectedScheduleImmediately() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active,
            protection: .blocked
        ).state

        let result = reduce(
            pending,
            at: clock(wall: 10_001, continuous: 101),
            action: .beginPendingScheduleOccurrence(
                presence: .active,
                nextIntentID: scheduledIntentID
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.pendingScheduleOccurrence == nil)
        #expect(result.state.activeIntent?.kind == .timedRest)
    }

    @Test("Blocked protection suppresses after thirty minutes")
    func blockedProtectionSuppressesAfterCap() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 3_600,
            grace: 1_800
        )
        var state = emptyState()
        for offset in stride(from: 0, through: 1_800, by: 300) {
            state = reconcile(
                state,
                at: clock(
                    wall: 10_000 + TimeInterval(offset),
                    continuous: 100 + TimeInterval(offset)
                ),
                occurrences: [occurrence],
                presence: .active,
                protection: .blocked
            ).state
        }

        #expect(state.pendingScheduleOccurrence == nil)
        #expect(state.activeIntent == nil)
        #expect(
            state.completedScheduleOccurrences.last?.reason
                == .suppressedByProtection
        )
        #expect(state.protectionSuppression?.source == .schedule)
        #expect(state.protectionSuppression?.confidence == .blocked)
    }

    @Test("Notify schedules remain user-controlled under protection")
    func notifyScheduleIgnoresAutomaticProtection() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800
        )

        let result = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active,
            protection: .blocked
        )

        #expect(
            result.state.pendingScheduleOccurrence?.reason
                == .awaitingConfirmation
        )
    }

    @Test("A schedule supersedes routine without restoring partial focus")
    func scheduleSupersedesRoutine() {
        let routineIntent = intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000713"
            )!,
            kind: .focus,
            source: .routine,
            start: 9_000,
            duration: 3_000
        )
        var state = emptyState()
        state.activeIntent = routineIntent
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 600
        )

        let result = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 1_000),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(
            result.state.completedIntents.first?.reason
                == .supersededBySchedule
        )
        #expect(result.state.activeIntent?.source == .schedule)
        #expect(result.state.activeIntent?.kind == .timedRest)
        #expect(result.state.routineCompletedFocusCount == 0)
    }

    @Test("A manual intent is offered the schedule without displacement")
    func manualIntentBlocksSchedule() {
        let manual = intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000714"
            )!,
            kind: .focus,
            source: .manual,
            start: 9_900,
            duration: 1_800
        )
        var state = emptyState()
        state.activeIntent = manual
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 600
        )

        let result = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(result.state.activeIntent == manual)
        #expect(
            result.state.pendingScheduleOccurrence?.occurrence
                == occurrence
        )
        #expect(
            result.state.pendingScheduleOccurrence?.reason
                == .blockedByManual
        )
    }

    @Test("Starting manual work keeps an offered occurrence through grace")
    func manualStartKeepsPendingOffer() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let offered = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state
        let manualID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000717"
        )!

        let result = reduce(
            offered,
            at: clock(wall: 10_120, continuous: 220),
            action: .startManualIntent(
                id: manualID,
                kind: .focus,
                duration: 900
            )
        )

        #expect(result.state.activeIntent?.id == manualID)
        #expect(
            result.state.pendingScheduleOccurrence?.occurrence.id
                == occurrence.id
        )
        #expect(
            result.state.pendingScheduleOccurrence?.reason
                == .blockedByManual
        )
        #expect(result.state.completedScheduleOccurrences.isEmpty)
    }

    @Test("A manual block expires once at the grace boundary")
    func manualBlockExpiresOnce() {
        let manual = intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000715"
            )!,
            kind: .focus,
            source: .manual,
            start: 9_900,
            duration: 1_800
        )
        var state = emptyState()
        state.activeIntent = manual
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let offered = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let expired = reconcile(
            offered,
            at: clock(wall: 10_600, continuous: 700),
            occurrences: [occurrence],
            presence: .active
        )
        let repeated = reconcile(
            expired.state,
            at: clock(wall: 10_601, continuous: 701),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(expired.state.activeIntent == manual)
        #expect(expired.state.pendingScheduleOccurrence == nil)
        #expect(
            expired.state.completedScheduleOccurrences.last?.reason
                == .blockedByManual
        )
        #expect(
            expired.state.completedScheduleOccurrences.last?.endedAt
                == Date(timeIntervalSince1970: 10_600)
        )
        #expect(
            repeated.state.completedScheduleOccurrences.count == 1
        )
    }

    @Test("Editing a pending rule cannot offer its local slot twice")
    func ruleEditDuringGracePreservesOneLogicalOccurrence() {
        let original = occurrence(
            ruleRevision: 1,
            kind: .focus,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let edited = occurrence(
            ruleRevision: 2,
            kind: .focus,
            policy: .notify,
            start: 10_800,
            duration: 1_800,
            grace: 900
        )
        let offered = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [original],
            presence: .active
        ).state
        let retainedAfterEdit = reconcile(
            offered,
            at: clock(wall: 10_300, continuous: 400),
            occurrences: [edited],
            presence: .active
        ).state
        let expiredOriginal = reconcile(
            retainedAfterEdit,
            at: clock(wall: 10_600, continuous: 700),
            occurrences: [edited],
            presence: .active
        ).state
        let repeated = reconcile(
            expiredOriginal,
            at: clock(wall: 10_800, continuous: 900),
            occurrences: [edited],
            presence: .active
        ).state

        #expect(
            retainedAfterEdit.pendingScheduleOccurrence?.occurrence.id
                == original.id
        )
        #expect(
            repeated.completedScheduleOccurrences.map(\.occurrence.id)
                == [original.id]
        )
        #expect(repeated.pendingScheduleOccurrence == nil)
        #expect(repeated.activeScheduleOccurrence == nil)
    }

    @Test("Returning from away starts only the original remaining interval")
    func awayReturnStartsRemainingInterval() {
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .away
        ).state

        let returned = reconcile(
            pending,
            at: clock(wall: 10_300, continuous: 400),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(
            pending.pendingScheduleOccurrence?.reason == .away
        )
        #expect(returned.state.pendingScheduleOccurrence == nil)
        #expect(returned.state.activeIntent?.source == .schedule)
        #expect(
            returned.state.activeIntent?.clockAnchor.plannedDuration
                == 1_500
        )
        #expect(
            returned.state.activeIntent?.plannedEnd
                == occurrence.scheduledEndAt
        )
    }

    @Test("Expired focus and rest use distinct away outcomes")
    func awayExpiryUsesKindSpecificReason() {
        let focus = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let rest = occurrence(
            ruleID: secondaryRuleID,
            kind: .rest,
            policy: .autoStart,
            start: 12_000,
            duration: 600,
            grace: 300
        )

        let missedFocus = reconcile(
            emptyState(),
            at: clock(wall: 10_601, continuous: 601),
            occurrences: [focus],
            presence: .away
        ).state
        let suppressedRest = reconcile(
            missedFocus,
            at: clock(wall: 12_301, continuous: 2_301),
            occurrences: [rest],
            presence: .away
        ).state

        #expect(
            suppressedRest.completedScheduleOccurrences.map(\.reason)
                == [.missed, .suppressedWhileAway]
        )
    }

    @Test("An away rest keeps its suppression outcome at return boundary")
    func awayRestExpiryUsesStickyPendingReason() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .away
        ).state

        let expired = reconcile(
            pending,
            at: clock(wall: 10_600, continuous: 700),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(
            expired.state.completedScheduleOccurrences.last?.reason
                == .suppressedWhileAway
        )
    }

    @Test("Paused automation suppresses a due occurrence")
    func pausedAutomationSuppressesOccurrence() {
        var state = emptyState()
        state.automation = .paused(until: .indefinitely)
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )

        let result = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(result.state.activeIntent == nil)
        #expect(
            result.state.completedScheduleOccurrences.last?.reason
                == .suppressedWhilePaused
        )
    }

    @Test("An elapsed timed pause resumes before schedule evaluation")
    func elapsedPauseResumesBeforeSchedule() {
        var state = emptyState()
        state.automation = .paused(
            until: .date(Date(timeIntervalSince1970: 9_999))
        )
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )

        let result = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(result.state.automation == .running)
        #expect(result.state.activeIntent?.source == .schedule)
        #expect(result.state.completedScheduleOccurrences.isEmpty)
    }

    @Test("A notify policy remains pending until explicitly begun")
    func notifyWaitsForAcceptance() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let begun = reduce(
            pending,
            at: clock(wall: 10_120, continuous: 220),
            action: .beginPendingScheduleOccurrence(
                presence: .active,
                nextIntentID: scheduledIntentID
            )
        )

        #expect(
            pending.pendingScheduleOccurrence?.reason
                == .awaitingConfirmation
        )
        #expect(begun.result == .applied)
        #expect(begun.state.pendingScheduleOccurrence == nil)
        #expect(begun.state.activeIntent?.source == .schedule)
        #expect(begun.state.activeIntent?.plannedEnd == occurrence.scheduledEndAt)
    }

    @Test("Routine does not start behind a pending schedule offer")
    func pendingScheduleSuspendsRoutineStart() {
        let reading = clock(wall: 10_120, continuous: 220)
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800
        )
        var state = emptyState()
        state.pendingScheduleOccurrence = PendingScheduleOccurrence(
            occurrence: occurrence,
            reason: .awaitingConfirmation,
            eligibleAt: Date(timeIntervalSince1970: 10_000)
        )
        state.lastScheduleEvaluationAt = reading.wallTime
        let workdayRuleID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000718"
        )!

        let result = reduce(
            state,
            at: reading,
            action: .reconcileRoutine(
                RoutineReconciliationContext(
                    workWindow: WorkWindowMatch(
                        ruleID: workdayRuleID,
                        ruleRevision: 0,
                        localDayKey: "2026-07-27",
                        startAt: Date(timeIntervalSince1970: 9_000),
                        endAt: Date(timeIntervalSince1970: 20_000),
                        timeZoneIdentifier: "America/Vancouver",
                        utcOffsetAtStart: -25_200
                    ),
                    cadence: RoutineCadence(
                        focusDuration: 1_800,
                        shortRestDuration: 300,
                        longRestDuration: 900,
                        longRestAfterFocusCount: 3,
                        headsUpDuration: 60
                    ),
                    presence: .active,
                    protection: .clear,
                    ids: RoutineCommandIDs(
                        workdayInstanceID: UUID(),
                        logicalWorkdayID: UUID(),
                        nextIntentID: UUID(),
                        nextOccurrenceID: UUID()
                    )
                )
            )
        )

        #expect(result.result == .applied)
        #expect(result.state.activeIntent == nil)
        #expect(
            result.state.pendingScheduleOccurrence?.occurrence.id
                == occurrence.id
        )
    }

    @Test("A scheduled deadline records one occurrence outcome")
    func deadlineClosesOccurrence() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .autoStart,
            start: 10_000,
            duration: 600
        )
        let active = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let completed = reduce(
            active,
            at: clock(wall: 10_600, continuous: 700),
            action: .reconcileDeadline(presence: .active)
        )

        #expect(completed.state.activeIntent == nil)
        #expect(completed.state.activeScheduleOccurrence == nil)
        #expect(
            completed.state.completedScheduleOccurrences
                == [
                    CompletedScheduleOccurrence(
                        occurrence: occurrence,
                        endedAt: occurrence.scheduledEndAt,
                        reason: .completed
                    ),
                ]
        )
    }

    @Test("Starting manual focus terminates an active schedule")
    func manualStartTerminatesSchedule() {
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )
        let active = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state
        let manualID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000716"
        )!

        let result = reduce(
            active,
            at: clock(wall: 10_300, continuous: 400),
            action: .startManualIntent(
                id: manualID,
                kind: .focus,
                duration: 900
            )
        )

        #expect(result.state.activeIntent?.id == manualID)
        #expect(result.state.activeScheduleOccurrence == nil)
        #expect(
            result.state.completedScheduleOccurrences.last?.reason
                == .replacedByManual
        )
    }

    @Test("Snooze revises availability without changing occurrence identity")
    func snoozePreservesIdentity() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let snoozed = reduce(
            pending,
            at: clock(wall: 10_001, continuous: 101),
            action: .snoozePendingScheduleOccurrence(by: 300)
        )
        let tooFar = reduce(
            snoozed.state,
            at: clock(wall: 10_002, continuous: 102),
            action: .snoozePendingScheduleOccurrence(by: 600)
        )
        let skipped = reduce(
            snoozed.state,
            at: clock(wall: 10_002, continuous: 102),
            action: .skipPendingScheduleOccurrence
        )

        #expect(
            snoozed.state.pendingScheduleOccurrence?.occurrence.id
                == occurrence.id
        )
        #expect(
            snoozed.state.pendingScheduleOccurrence?.eligibleAt
                == Date(timeIntervalSince1970: 10_300)
        )
        #expect(
            snoozed.state.pendingScheduleOccurrence?.totalSnoozedDuration
                == 300
        )
        #expect(
            skipped.state.completedScheduleOccurrences.last?
                .occurrence.totalSnoozedDuration == 300
        )
        #expect(tooFar.result == .rejected(.scheduleLimitExceeded))
    }

    @Test("Dismissing a scheduled focus records cancellation")
    func dismissingFocusRecordsCancellation() {
        let occurrence = occurrence(
            kind: .focus,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let dismissed = reduce(
            pending,
            at: clock(wall: 10_001, continuous: 101),
            action: .skipPendingScheduleOccurrence
        )

        #expect(
            dismissed.state.completedScheduleOccurrences.last?.reason
                == .cancelledByUser
        )
    }

    @Test("Snoozing a manual-blocked offer preserves its blocking reason")
    func snoozePreservesManualBlock() {
        let manual = intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000719"
            )!,
            kind: .focus,
            source: .manual,
            start: 9_900,
            duration: 1_800
        )
        var state = emptyState()
        state.activeIntent = manual
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let blocked = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let snoozed = reduce(
            blocked,
            at: clock(wall: 10_001, continuous: 101),
            action: .snoozePendingScheduleOccurrence(by: 300)
        )

        #expect(
            snoozed.state.pendingScheduleOccurrence?.reason
                == .blockedByManual
        )
        #expect(
            snoozed.state.pendingScheduleOccurrence?.eligibleAt
                == Date(timeIntervalSince1970: 10_300)
        )
    }

    @Test("Returning from away exposes a notify-only occurrence")
    func awayReturnExposesNotifyOccurrence() {
        let occurrence = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        let away = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .away
        ).state

        let returned = reconcile(
            away,
            at: clock(wall: 10_120, continuous: 220),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(returned.state.activeIntent == nil)
        #expect(
            returned.state.pendingScheduleOccurrence?.reason
                == .awaitingConfirmation
        )
    }

    @Test("A later occurrence is reconciled after an expired pending offer")
    func pendingOfferDoesNotHideLaterOccurrence() {
        let first = occurrence(
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 600,
            grace: 600
        )
        let second = occurrence(
            ruleID: secondaryRuleID,
            kind: .focus,
            policy: .autoStart,
            start: 11_000,
            duration: 1_800,
            grace: 600
        )
        let pending = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [first],
            presence: .active
        ).state

        let wake = reconcile(
            pending,
            at: clock(wall: 11_300, continuous: 1_400),
            occurrences: [first, second],
            presence: .active
        )
        let followUp = reconcile(
            wake.state,
            at: clock(wall: 11_330, continuous: 1_430),
            occurrences: [first, second],
            presence: .active
        )

        #expect(
            wake.state.completedScheduleOccurrences.map(\.occurrence.id)
                == [first.id]
        )
        #expect(
            followUp.state.activeScheduleOccurrence?.id == second.id
        )
        #expect(
            followUp.state.completedScheduleOccurrences.map(
                \.occurrence.id
            ) == [first.id]
        )
    }

    @Test("A backwards clock correction permits the corrected schedule")
    func clockRollbackRebasesEvaluation() {
        var state = emptyState()
        state.lastScheduleEvaluationAt = Date(
            timeIntervalSince1970: 20_000
        )
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_100,
            duration: 600
        )

        let corrected = reduce(
            state,
            at: clock(wall: 10_050, continuous: 2_050),
            action: .reconcileClockDiscontinuity(
                lastTrustedObservation:
                    clock(wall: 20_000, continuous: 2_000)
            )
        )
        let result = reconcile(
            corrected.state,
            at: clock(wall: 10_100, continuous: 2_100),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(
            corrected.state.lastScheduleEvaluationAt
                == Date(timeIntervalSince1970: 10_050)
        )
        #expect(result.state.activeIntent?.source == .schedule)
        #expect(
            result.state.activeScheduleOccurrence?.id == occurrence.id
        )
        #expect(result.state.completedScheduleOccurrences.isEmpty)
        #expect(
            result.state.lastScheduleEvaluationAt
                == Date(timeIntervalSince1970: 10_100)
        )
    }

    @Test("A work-window end closes an active scheduled occurrence")
    func workWindowEndClosesSchedule() {
        let instanceID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000720"
        )!
        let logicalID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000721"
        )!
        let windowRuleID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000722"
        )!
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: instanceID,
                logicalWorkdayID: logicalID,
                ruleID: windowRuleID,
                ruleRevision: 0,
                lineageSegment: 0,
                localDayKey: "2026-07-27",
                startAt: Date(timeIntervalSince1970: 9_000),
                endAt: Date(timeIntervalSince1970: 10_500),
                timeZoneIdentifier: "America/Vancouver",
                utcOffsetAtStart: -25_200
            ),
        ]
        state.currentWorkdayInstanceID = instanceID
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )
        let active = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        ).state

        let ended = reduce(
            active,
            at: clock(wall: 10_500, continuous: 600),
            action: .reconcileRoutine(
                RoutineReconciliationContext(
                    workWindow: nil,
                    cadence: .recommended,
                    presence: .active,
                    protection: .clear,
                    ids: RoutineCommandIDs(
                        workdayInstanceID: UUID(),
                        logicalWorkdayID: UUID(),
                        nextIntentID: UUID(),
                        nextOccurrenceID: UUID()
                    )
                )
            )
        )

        #expect(ended.state.activeIntent == nil)
        #expect(ended.state.activeScheduleOccurrence == nil)
        #expect(
            ended.state.completedScheduleOccurrences.last?.reason
                == .workWindowEnded
        )
    }

    @Test("An already-completed occurrence cannot start again")
    func completedOccurrenceCannotRestart() {
        let occurrence = occurrence(
            ruleRevision: 2,
            kind: .rest,
            policy: .notify,
            start: 10_000,
            duration: 1_800,
            grace: 600
        )
        var state = emptyState()
        state.pendingScheduleOccurrence = PendingScheduleOccurrence(
            occurrence: occurrence,
            reason: .awaitingConfirmation,
            eligibleAt: occurrence.scheduledStartAt
        )
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: self.occurrence(
                    ruleRevision: 1,
                    kind: .rest,
                    policy: .notify,
                    start: 10_000,
                    duration: 1_800,
                    grace: 600
                ),
                endedAt: occurrence.scheduledStartAt,
                reason: .skipped
            ),
        ]

        let result = reduce(
            state,
            at: clock(wall: 10_001, continuous: 101),
            action: .beginPendingScheduleOccurrence(
                presence: .active,
                nextIntentID: scheduledIntentID
            )
        )

        #expect(result.result == .rejected(.duplicateOccurrenceID))
        #expect(result.state.activeIntent == nil)
    }

    @Test("Access suspension records access restriction")
    func accessSuspensionUsesAccessReason() {
        var state = emptyState()
        state.automation = .suspendedForAccess
        let occurrence = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )

        let result = reconcile(
            state,
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [occurrence],
            presence: .active
        )

        #expect(
            result.state.completedScheduleOccurrences.last?.reason
                == .accessRestricted
        )
    }

    @Test("A malformed occurrence does not stall valid reconciliation")
    func malformedOccurrenceIsIsolated() {
        let valid = occurrence(
            kind: .focus,
            policy: .autoStart,
            start: 10_000,
            duration: 1_800
        )
        let malformedStart = Date(timeIntervalSince1970: 9_000)
        let malformed = ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000723"
                )!,
                ruleRevision: 0,
                logicalLocalDate: "2026-07-27"
            ),
            kind: .rest,
            startPolicy: .notify,
            scheduledStartAt: malformedStart,
            scheduledEndAt: malformedStart,
            graceEndsAt: malformedStart,
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )

        let result = reconcile(
            emptyState(),
            at: clock(wall: 10_000, continuous: 100),
            occurrences: [malformed, valid],
            presence: .active
        )

        #expect(result.result == .applied)
        #expect(result.state.activeScheduleOccurrence?.id == valid.id)
    }

    private func occurrence(
        ruleID occurrenceRuleID: UUID? = nil,
        ruleRevision: Int = 1,
        kind: ScheduleKind,
        policy: ScheduleStartPolicy,
        start: TimeInterval,
        duration: TimeInterval,
        grace: TimeInterval = 600
    ) -> ScheduleOccurrence {
        let startAt = Date(timeIntervalSince1970: start)
        return ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: occurrenceRuleID ?? ruleID,
                ruleRevision: ruleRevision,
                logicalLocalDate: "2026-07-27"
            ),
            kind: kind,
            startPolicy: policy,
            scheduledStartAt: startAt,
            scheduledEndAt: startAt.addingTimeInterval(duration),
            graceEndsAt: startAt.addingTimeInterval(grace),
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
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

    private func intent(
        id: UUID,
        kind: IntentKind,
        source: IntentSource,
        start: TimeInterval,
        duration: TimeInterval
    ) -> Intent {
        Intent(
            id: id,
            kind: kind,
            source: source,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: start),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 0
                ),
                plannedDuration: duration
            )
        )
    }

    private func reconcile(
        _ state: SessionState,
        at reading: ClockReading,
        occurrences: [ScheduleOccurrence],
        presence: IntentDeadlinePresence,
        protection: RoutineProtectionConfidence = .clear
    ) -> SessionReduction {
        reduce(
            state,
            at: reading,
            action: .reconcileSchedule(
                ScheduleReconciliationContext(
                    occurrences: occurrences,
                    presence: presence,
                    protection: protection,
                    nextIntentID: scheduledIntentID
                )
            )
        )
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
