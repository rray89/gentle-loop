#if DEBUG
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

/// The Focus in progress may end later, up to the next
/// block's start (or the workday's end), or earlier, but not before now.
/// Nothing else about a started block changes, and later blocks are never
/// pushed.
@MainActor
@Suite("The Focus in progress can end later or earlier", .serialized)
struct ExtendFocusInProgressTests {
    private func focus(_ start: Int, _ end: Int, id: UUID = UUID(), note: String = "") -> SelectedDayPlanBlock {
        .init(id: id, kind: .focus, startMinute: start, endMinute: end, note: note, startPolicyOverride: nil)
    }
    private func rest(_ start: Int, _ end: Int, id: UUID = UUID()) -> SelectedDayPlanBlock {
        .init(id: id, kind: .rest, startMinute: start, endMinute: end, note: "", startPolicyOverride: nil)
    }
    private func setEnd(_ id: UUID, _ end: Int) -> ([SelectedDayPlanBlock]) -> [SelectedDayPlanBlock] {
        { blocks in blocks.map { b in
            b.id == id ? .init(id: b.id, kind: b.kind, startMinute: b.startMinute, endMinute: end, note: b.note,
                               startPolicyOverride: b.startPolicyOverride, askFirstGraceOverride: b.askFirstGraceOverride) : b
        } }
    }

    @Test("Auto Start: the Focus runs on to its new end, and the Rest after the gap still starts on time")
    func autoStartExtends() async throws {
        let h = try ExecutorHarness()
        let id = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(630, 645)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 570)
        #expect(h.store.status().phase == .focus)

        try h.editPlan(setEnd(id, 620))
        try await h.advance(toMinute: 571)
        var status = h.store.status()
        #expect(status.phase == .focus)
        #expect(status.remainingMinutes == 49)

        // Past the old end it is still Focus, with no Ask.
        try await h.advance(toMinute: 605)
        status = h.store.status()
        #expect(status.phase == .focus && status.remainingMinutes == 15)
        #expect(h.presenter.asks.isEmpty)

        try await h.advance(toMinute: 621)
        #expect(h.store.status().phase == .ready)
        try await h.advance(toMinute: 631)
        #expect(h.store.status().phase == .rest)

        // History: Focus is recorded for the whole stretch, 9:00 to 10:20.
        // History: Focus for the whole stretch, 9:00 to 10:20. The edit splits
        // it into two adjacent records (one per run), as any plan edit during
        // a Focus already does; the total is unchanged and nothing is missing.
        let source = try #require(h.store.scheduledExecutionRepository)
        let reader = M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(source.rootAdmission?.stamp), historyCutoff: { nil },
            executingRun: { h.runner.executingRun })
        let today = try #require(reader.day(h.day.storageKey, observedAt: h.clock.now))
        let focusRecords = today.intervals.filter { $0.kind == .focus }
        #expect(today.duration(of: .focus) == 80 * 60 && !today.isIncomplete,
                "\(today.duration(of: .focus)) s of Focus, incomplete \(today.isIncomplete)")
        let (from, to) = (try h.instant(540), try h.instant(620))
        #expect(focusRecords.first?.start == from && focusRecords.last?.end == to)
        await h.close()
    }

    @Test("Ask First: extending the started Focus does not ask again")
    func askFirstExtends() async throws {
        let h = try ExecutorHarness()
        let id = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(630, 645)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 570)
        let asksBefore = h.presenter.asks.count

        try h.editPlan(setEnd(id, 620))
        try await h.advance(toMinute: 571)
        #expect(h.store.status().phase == .focus)
        try await h.advance(toMinute: 610)
        #expect(h.store.status().phase == .focus)
        #expect(h.presenter.asks.count == asksBefore, "the Focus in progress was asked about again")
        await h.close()
    }

    @Test("Ending early: the Focus ends at its new end, then Ready until the next block, which starts on time")
    func endsEarly() async throws {
        let h = try ExecutorHarness()
        let id = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 570)
        try h.editPlan(setEnd(id, 580))
        try await h.advance(toMinute: 571)
        #expect(h.store.status().phase == .focus && h.store.status().remainingMinutes == 9)
        try await h.advance(toMinute: 585)
        #expect(h.store.status().phase == .ready)
        try await h.advance(toMinute: 601)
        #expect(h.store.status().phase == .rest)
        await h.close()
    }

    @Test("Up to the next block's start or the workday's end, never past them")
    func ruleC() async throws {
        let h = try ExecutorHarness()
        let id = UUID(), late = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(630, 645), focus(960, 1000, id: late)], mode: .automatic)
        try await h.advance(toMinute: 540)
        let plans = try #require(h.store.planCommandService)
        func save(_ change: ([SelectedDayPlanBlock]) -> [SelectedDayPlanBlock]) throws {
            let plan = try plans.load(for: h.day)
            _ = try plans.save(blocks: change(plan.blocks), for: h.day, expectedRevision: plan.revision,
                               within: plans.workday(for: h.day))
        }
        // At the exact planned start the Focus is in progress.
        try save(setEnd(id, 605))
        try await h.advance(toMinute: 570)
        // Into the Rest: refused; later blocks are not pushed.
        #expect(throws: (any Error).self) { try save(self.setEnd(id, 640)) }
        // Exactly to the Rest's start: accepted.
        try save(setEnd(id, 630))
        #expect(try plans.load(for: h.day).blocks.first { $0.id == id }?.endMinute == 630)
        // The workday ends at 17:00 (1020): the last Focus cannot go past it.
        try await h.advance(toMinute: 970)
        #expect(throws: (any Error).self) { try save(self.setEnd(late, 1030)) }
        try save(setEnd(late, 1020))
        await h.close()
    }

    @Test("Everything else about a started block stays read-only")
    func otherChangesRefused() async throws {
        let h = try ExecutorHarness()
        let id = UUID(), restID = UUID(), done = UUID()
        try await h.setUp([focus(540, 555, id: done), focus(560, 600, id: id), rest(600, 615, id: restID),
                           focus(700, 720)], mode: .automatic)
        let plans = try #require(h.store.planCommandService)
        func save(_ change: ([SelectedDayPlanBlock]) -> [SelectedDayPlanBlock]) throws {
            let plan = try plans.load(for: h.day)
            _ = try plans.save(blocks: change(plan.blocks), for: h.day, expectedRevision: plan.revision,
                               within: plans.workday(for: h.day))
        }
        func replace(_ id: UUID, with block: SelectedDayPlanBlock) -> ([SelectedDayPlanBlock]) -> [SelectedDayPlanBlock] {
            { $0.map { $0.id == id ? block : $0 } }
        }
        try await h.advance(toMinute: 570)
        // Ending earlier is allowed, but not at or before now.
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) { try save(self.setEnd(id, 570)) }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) { try save(self.setEnd(id, 565)) }
        // Making room by moving the next block in the same save: refused.
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try save { blocks in self.setEnd(id, 610)(blocks).map { $0.id == restID ? self.rest(610, 625, id: restID) : $0 } }
        }
        // Kind and start policy of the Focus in progress stay locked.
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try save(replace(id, with: .init(id: id, kind: .rest, startMinute: 560, endMinute: 600, note: "")))
        }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try save(replace(id, with: .init(id: id, kind: .focus, startMinute: 560, endMinute: 610, note: "",
                                             startPolicyOverride: .askFirst)))
        }
        // Moving the start, or changing the note, of the Focus in progress.
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) { try save(replace(id, with: self.focus(565, 610, id: id))) }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try save(replace(id, with: self.focus(560, 600, id: id, note: "x")))
        }
        try save(self.setEnd(id, 580))
        // A Focus that has already ended.
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) { try save(self.setEnd(done, 558)) }
        // A Rest in progress keeps its own +1/+5 extension instead.
        try await h.advance(toMinute: 605)
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) { try save(self.setEnd(restID, 630)) }
        await h.close()
    }
    @Test("Schedule editor: the Focus in progress opens with only its end editable")
    func scheduleEditorEndOnly() async throws {
        let h = try ExecutorHarness()
        let done = UUID(), id = UUID(), restID = UUID()
        try await h.setUp([focus(540, 550, id: done), focus(555, 600, id: id), rest(630, 645, id: restID)], mode: .automatic)
        try await h.advance(toMinute: 570)
        let service = try #require(h.store.planCommandService)
        func editor(_ blockID: UUID, at minute: Int) throws -> ScheduleBlockInspector? {
            let now = try h.instant(minute)
            let week = try CurrentWeekScheduleState.load(service: service, now: now, timeZone: h.zone)
            let day = try #require(week.days.first { $0.id == h.day })
            let block = try #require(day.plan.blocks.first { $0.id == blockID })
            return ScheduleBlockInspector.edit(service: service, day: day, block: block, timeZone: h.zone, now: now)
        }
        let inspector = try #require(try editor(id, at: 570))
        #expect(inspector.endOnly && !inspector.canDelete && !inspector.isReadOnly)
        inspector.draft.end = .init(minute: 640)
        #expect(inspector.validationMessage?.hasPrefix("Overlaps") == true)
        inspector.draft.end = .init(minute: 565)
        #expect(inspector.validationMessage == "End must be later than now.")
        inspector.draft.end = .init(minute: 620)
        inspector.draft.title = "renamed"
        #expect(inspector.validationMessage == nil)
        #expect(inspector.save())
        let saved = try #require(try service.load(for: h.day).blocks.first { $0.id == id })
        #expect(saved == focus(555, 620, id: id), "only the end changes: \(saved)")
        // A Focus that has ended, and a block not started, open as before.
        #expect(try editor(done, at: 570) == nil)
        #expect(try editor(restID, at: 570)?.endOnly == false)
        // A Rest in progress does not open: it has its own +1/+5 extension.
        #expect(try editor(restID, at: 635) == nil)
        // Once the Focus ends, the open editor turns read-only.
        let late = try #require(try editor(id, at: 600))
        late.refresh(at: try h.instant(621))
        #expect(late.isReadOnly && !late.canSave)
        await h.close()
    }
    @Test("Ask First: extending a Focus whose Ask went unanswered or was skipped asks again, and never starts it silently")
    func askFirstNotStartedAsksAgain() async throws {
        for skip in [false, true] {
            let h = try ExecutorHarness()
            let id = UUID()
            try await h.setUp([focus(540, 600, id: id), rest(620, 635)], mode: .askFirst)
            try await h.advance(toMinute: 530)
            h.makeRunner()
            h.runner.start()
            try await h.advance(toMinute: 540)
            if skip { await h.presenter.click(start: false) }
            try await h.advance(toMinute: 560)
            let asksBefore = h.presenter.asks.count
            try h.editPlan(setEnd(id, 615))
            // Unanswered, the Ask is followed to its end (the old 10:00); the
            // changed plan then asks about the same Focus again.
            try await h.advance(toMinute: 602)
            #expect(h.store.status().phase != .focus, "skip \(skip): \(h.store.status().phase)")
            #expect(h.presenter.asks.count > asksBefore, "skip \(skip): no second Ask")
            #expect(h.presenter.visible?.kind == .askToStart && h.presenter.visible?.blockKind == .focus,
                    "skip \(skip): \(String(describing: h.presenter.visible))")
            // Start on it: the Focus runs to its new end, and the Rest asks on time.
            await h.presenter.click(start: true)
            try await h.advance(toMinute: 605)
            #expect(h.store.status().phase == .focus, "skip \(skip): \(h.store.status().phase)")
            try await h.advance(toMinute: 616)
            #expect(h.store.status().phase != .focus)
            try await h.advance(toMinute: 620)
            #expect(h.presenter.visible?.blockKind == .rest, "skip \(skip)")
            await h.close()
        }
    }

    @Test("Ask First: an asked-again Focus left unanswered records no Focus")
    func askFirstAskedAgainUnanswered() async throws {
        let h = try ExecutorHarness()
        let id = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(640, 655)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: false)
        try await h.advance(toMinute: 560)
        try h.editPlan(setEnd(id, 620))
        for minute in [561, 590, 610, 625] {
            try await h.advance(toMinute: minute)
            #expect(h.store.status().phase != .focus, "at \(minute): \(h.store.status().phase)")
        }
        let source = try #require(h.store.scheduledExecutionRepository)
        let reader = M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(source.rootAdmission?.stamp), historyCutoff: { nil },
            executingRun: { h.runner.executingRun })
        let today = try #require(reader.day(h.day.storageKey, observedAt: h.clock.now))
        #expect(today.duration(of: .focus) == 0 && !today.isIncomplete,
                "\(today.duration(of: .focus)) s of Focus, incomplete \(today.isIncomplete)")
        try await h.advance(toMinute: 640)
        #expect(h.presenter.visible?.blockKind == .rest)
        await h.close()
    }
    @Test("Ask First: a skipped Focus extended while the screen is locked asks again after unlock, never starts silently")
    func skippedFocusExtendedWhileLocked() async throws {
        let h = try ExecutorHarness()
        let id = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(640, 655)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: false)
        try await h.advance(toMinute: 545)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 550)
        try h.editPlan(setEnd(id, 620))
        try await h.advance(toMinute: 560)
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 561)
        let run = try h.runSnapshot()
        #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == id && $0.kind == .focus },
                "the skipped Focus was started: \(run.actualIntervals.filter { $0.plannedOccurrenceID == id })")
        #expect(h.store.status().phase != .focus, "\(h.store.status().phase)")
        #expect(h.presenter.visible?.kind == .askToStart && h.presenter.visible?.blockKind == .focus,
                "no Ask after unlock: \(String(describing: h.presenter.visible))")
        await h.close()
    }

    @Test("Ask First: a started Focus extended while the screen is locked continues after unlock without a second Ask")
    func startedFocusExtendedWhileLocked() async throws {
        let h = try ExecutorHarness()
        let id = UUID()
        try await h.setUp([focus(540, 600, id: id), rest(640, 655)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 555)
        let asksBefore = h.presenter.asks.count
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 560)
        try h.editPlan(setEnd(id, 620))
        try await h.advance(toMinute: 570)
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 571)
        #expect(h.presenter.asks.count == asksBefore, "asked again after unlock")
        #expect(h.store.status().phase == .focus, "\(h.store.status().phase)")
        try await h.advance(toMinute: 610)
        #expect(h.store.status().phase == .focus, "ended at the old end: \(h.store.status().phase)")
        await h.close()
    }

    @Test("A Focus skipped by Resume today stays skipped when its end changes")
    func resumeSkippedFocusStaysSkipped() async throws {
        for mode in [SelectedDayPlanStartPolicy.automatic, .askFirst] {
            let h = try ExecutorHarness()
            let skipped = UUID()
            try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660, id: skipped), rest(700, 710)], mode: mode)
            try await h.advance(toMinute: 530)
            h.makeRunner()
            h.runner.start()
            try await h.advance(toMinute: 550)
            h.store.remindersPause.pauseToday()
            try await h.advance(toMinute: 600)
            try await h.advance(toMinute: 620)
            h.store.remindersPause.resumeToday()
            try await h.advance(toMinute: 630)
            let asksBefore = h.presenter.asks.count
            try h.editPlan(setEnd(skipped, 670))
            for minute in [631, 650, 665] {
                try await h.advance(toMinute: minute)
                #expect(h.store.status().phase != .focus, "\(mode) at \(minute): \(h.store.status().phase)")
            }
            #expect(h.presenter.asks.count == asksBefore, "\(mode): the skipped Focus was asked again")
            #expect(!(try h.runSnapshot()).actualIntervals.contains { $0.plannedOccurrenceID == skipped }, "\(mode)")
            // The changed plan takes over at the new end; the next block starts on time.
            try await h.advance(toMinute: 700)
            #expect(h.runner.phaseForTesting == .running, "\(mode): \(h.runner.phaseForTesting)")
            #expect(mode == .askFirst ? h.presenter.visible?.kind == .askToStart : h.store.status().phase == .rest,
                    "\(mode): \(h.store.status().phase)")
            await h.close()
        }
    }
}
#endif
