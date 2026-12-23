import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Selected-day plan transition reminders")
struct SelectedDayPlanReminderTests {
    @Test("A heads-up becomes the action prompt and only one unanswered final reminder follows Grace")
    func headsUpGraceAndFinalReminderAreBounded() throws {
        let source = block(1, .focus, 9 * 60, 10 * 60, "Write")
        let next = block(2, .rest, 10 * 60, 10 * 60 + 15, "Rest")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, next]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id
        )

        #expect(runtime.advance(to: 9 * 60 + 55) == [.headsUp])
        #expect(runtime.presentation == .headsUp)
        #expect(runtime.advance(to: 10 * 60).isEmpty)
        #expect(runtime.presentation == .actionPrompt)
        #expect(runtime.transitionStatus == .pending)
        #expect(runtime.advance(to: 10 * 60 + 4).isEmpty)
        #expect(runtime.advance(to: 10 * 60 + 5) == [.finalReminder])
        #expect(runtime.presentation == .finalActionPrompt)
        #expect(runtime.advance(to: 10 * 60 + 30).isEmpty)
        #expect(runtime.transitionStatus == .pendingAfterFinalReminder)
        #expect(runtime.plan == plan)
    }

    @Test("A pending Focus covers a blank then shortens only the immediately following Rest")
    func pendingContinuationUsesBlankThenRestWithoutChangingPlan() throws {
        let source = block(1, .focus, 9 * 60, 10 * 60, "Write")
        let rest = block(2, .rest, 10 * 60 + 15, 10 * 60 + 30, "Rest")
        let laterFocus = block(3, .focus, 10 * 60 + 30, 11 * 60, "Anchor")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, rest, laterFocus]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id
        )

        _ = runtime.advance(to: 10 * 60 + 20)

        #expect(runtime.dailyExecutionSchedule.coveredBlank == [
            SelectedDayPlanExecutionInterval(
                startMinute: 10 * 60,
                endMinute: 10 * 60 + 15
            ),
        ])
        #expect(runtime.dailyExecutionSchedule.restAdjustment == .shortened(
            blockID: rest.id,
            startMinute: 10 * 60 + 20,
            endMinute: 10 * 60 + 30
        ))
        #expect(runtime.dailyExecutionSchedule.unabsorbedDelayMinutes == 0)
        #expect(runtime.plan.blocks == [source, rest, laterFocus])
    }

    @Test("A continuing Focus marks a fully consumed immediate Rest only in daily execution")
    func continuationCanTemporarilySkipImmediateRest() throws {
        let source = block(1, .focus, 9 * 60, 10 * 60, "Write")
        let rest = block(2, .rest, 10 * 60, 10 * 60 + 10, "Rest")
        let laterFocus = block(3, .focus, 10 * 60 + 10, 11 * 60, "Anchor")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, rest, laterFocus]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id
        )

        _ = runtime.advance(to: 10 * 60 + 12)

        #expect(runtime.dailyExecutionSchedule.restAdjustment == .skippedForDailyExecution(rest.id))
        #expect(runtime.dailyExecutionSchedule.unabsorbedDelayMinutes == 2)
        #expect(runtime.plan.blocks == [source, rest, laterFocus])
    }

    @Test("Continue ends this transition's reminder sequence and retains temporary compensation")
    func explicitContinueDoesNotCreateFinalReminder() throws {
        let source = block(1, .focus, 9 * 60, 10 * 60, "Write")
        let rest = block(2, .rest, 10 * 60 + 10, 10 * 60 + 30, "Rest")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, rest]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id
        )

        _ = runtime.advance(to: 10 * 60 + 10)
        runtime.respond(.continueCurrent)

        #expect(runtime.advance(to: 10 * 60 + 30).isEmpty)
        #expect(runtime.transitionStatus == .continuedByUser)
        #expect(runtime.dailyExecutionSchedule.restAdjustment == .skippedForDailyExecution(rest.id))
        #expect(runtime.plan == plan)
    }

    @Test("Explicit Start and Skip resolve without rewriting the local plan")
    func explicitActionsRemainRuntimeOnly() throws {
        let source = block(1, .rest, 9 * 60, 10 * 60, "Rest")
        let next = block(2, .focus, 10 * 60, 11 * 60, "Focus")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, next]
        )
        var started = try SelectedDayPlanReminderRuntime(plan: plan, currentBlockID: source.id)
        _ = started.advance(to: 10 * 60)
        started.respond(.startNext)
        #expect(started.currentBlockID == next.id)
        #expect(started.transitionStatus == .startedNext)
        #expect(started.plan == plan)

        var skipped = try SelectedDayPlanReminderRuntime(plan: plan, currentBlockID: source.id)
        _ = skipped.advance(to: 10 * 60)
        skipped.respond(.skipNext)
        #expect(skipped.transitionStatus == .skippedNext)
        #expect(skipped.currentBlockID == source.id)
        #expect(skipped.plan == plan)
    }

    @Test("Grace is adjustable and a day boundary is inert")
    func adjustableGraceAndDayBoundaryDoNotAddBehavior() throws {
        let source = block(1, .focus, 9 * 60, 10 * 60, "Write")
        let next = block(2, .rest, 10 * 60, 11 * 60, "Rest")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, next]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id,
            reminderGraceMinutes: 7
        )

        _ = runtime.advance(to: 10 * 60)
        #expect(runtime.advance(to: 10 * 60 + 6).isEmpty)
        #expect(runtime.advance(to: 10 * 60 + 7) == [.finalReminder])
        #expect(runtime.advance(to: 24 * 60).isEmpty)
        #expect(runtime.plan == plan)
    }

    @Test("Only the immediately following opposite-type block is eligible and actions wait for transition")
    func eligibilityRequiresImmediateOppositeBlockAndActionPrompt() throws {
        let firstFocus = block(1, .focus, 9 * 60, 10 * 60, "First")
        let secondFocus = block(2, .focus, 10 * 60, 11 * 60, "Still Focus")
        let rest = block(3, .rest, 11 * 60, 11 * 60 + 15, "Rest")
        let sameTypePlan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [firstFocus, secondFocus, rest]
        )
        var ineligible = try SelectedDayPlanReminderRuntime(
            plan: sameTypePlan,
            currentBlockID: firstFocus.id
        )

        #expect(ineligible.nextBlock == nil)
        #expect(ineligible.advance(to: 10 * 60 + 55).isEmpty)

        let immediateRest = block(4, .rest, 10 * 60, 10 * 60 + 15, "Immediate Rest")
        let plan = SelectedDayPlan(
            date: sameTypePlan.date,
            revision: 1,
            blocks: [firstFocus, immediateRest]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: firstFocus.id
        )
        _ = runtime.advance(to: 9 * 60 + 55)
        runtime.respond(.startNext)

        #expect(runtime.transitionStatus == .headsUpDelivered)
        #expect(runtime.currentBlockID == firstFocus.id)
        _ = runtime.advance(to: 10 * 60)
        runtime.respond(.startNext)
        #expect(runtime.transitionStatus == .startedNext)
        #expect(runtime.currentBlockID == immediateRest.id)
    }

    @Test("A delivered pending occurrence restores final Grace without replaying a new heads-up")
    func occurrenceRestoresPendingTransitionAcrossRelaunch() throws {
        let source = block(1, .focus, 13 * 60, 14 * 60, "Write")
        let rest = block(2, .rest, 14 * 60, 14 * 60 + 15, "Rest")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, rest]
        )
        var firstProcess = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id
        )
        _ = firstProcess.advance(to: 13 * 60 + 55)
        _ = firstProcess.advance(to: 14 * 60)
        let occurrence = try #require(firstProcess.occurrence)
        var restored = try SelectedDayPlanReminderRuntime(
            plan: plan,
            occurrence: occurrence
        )

        #expect(restored.presentation == .actionPrompt)
        #expect(restored.advance(to: 14 * 60 + 5) == [.finalReminder])
        #expect(restored.transitionStatus == .pendingAfterFinalReminder)
        #expect(restored.plan == plan)
    }

    @Test("A reminder occurrence cannot restore after its authored plan changes")
    func occurrenceRejectsEditedPlanRevision() throws {
        let source = block(1, .focus, 13 * 60, 14 * 60, "Write")
        let rest = block(2, .rest, 14 * 60, 14 * 60 + 15, "Rest")
        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 2026, month: 8, day: 12),
            revision: 1,
            blocks: [source, rest]
        )
        var runtime = try SelectedDayPlanReminderRuntime(
            plan: plan,
            currentBlockID: source.id
        )
        _ = runtime.advance(to: 13 * 60 + 55)
        let occurrence = try #require(runtime.occurrence)
        let immediateFocus = block(3, .focus, 14 * 60, 14 * 60 + 10, "Inserted")
        let edited = SelectedDayPlan(
            date: plan.date,
            revision: 2,
            blocks: [source, immediateFocus, rest]
        )

        #expect(throws: SelectedDayPlanReminderRuntimeError.invalidOccurrence) {
            try SelectedDayPlanReminderRuntime(plan: edited, occurrence: occurrence)
        }
    }

    private func block(
        _ number: Int,
        _ kind: SelectedDayPlanBlockKind,
        _ start: Int,
        _ end: Int,
        _ note: String
    ) -> SelectedDayPlanBlock {
        SelectedDayPlanBlock(
            id: UUID(uuidString: String(
                format: "00000000-0000-0000-0000-%012d", number
            ))!,
            kind: kind,
            startMinute: start,
            endMinute: end,
            note: note
        )
    }
}
