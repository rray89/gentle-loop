#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@MainActor
@Suite("A scheduled boundary changes the screen first and records after", .serialized)
struct ScheduledBoundaryTimingTests {
    typealias Stage = ScheduledBoundaryTiming.Stage

    @MainActor final class Screens { var latest: M3ScheduledRestScreen? }

    private func focus(_ start: Int, _ end: Int, id: UUID = UUID()) -> SelectedDayPlanBlock {
        .init(id: id, kind: .focus, startMinute: start, endMinute: end, note: "")
    }
    private func rest(_ start: Int, _ end: Int, id: UUID = UUID()) -> SelectedDayPlanBlock {
        .init(id: id, kind: .rest, startMinute: start, endMinute: end, note: "")
    }

    /// A day running from 08:50 (Auto Start unless said otherwise), with its Rest screen kept for the test.
    private func run(_ h: ExecutorHarness, _ blocks: [SelectedDayPlanBlock],
                     mode: SelectedDayPlanStartPolicy = .automatic,
                     fullScreen: any FullScreenAppDetecting = FixedFullScreenAppDetector.never,
                     tomorrow: [SelectedDayPlanBlock] = [], todayEnds: Int? = nil) async throws -> Screens {
        try await h.setUp(blocks, mode: mode)
        if let todayEnds { try await moveWorkdayEnd(h, to: todayEnds) }
        if !tomorrow.isEmpty {
            let plans = try #require(h.store.planCommandService)
            _ = try plans.save(blocks: tomorrow, for: h.nextDay, expectedRevision: 0, within: plans.workday(for: h.nextDay))
        }
        try await h.advance(toMinute: 530)
        let screens = Screens()
        let monitor = SystemDeadlinePresenceMonitor(workspaceCenter: NotificationCenter(), distributedCenter: NotificationCenter(),
            systemCenter: NotificationCenter(), queryScreenLockState: { false }, readClock: { [clock = h.clock] in clock.read() })
        let windows = h.windows
        h.runner = ScheduledPlanExecutor(store: h.store, scope: h.scope, executor: h.admission,
            clock: { [clock = h.clock] in clock.read() }, presence: monitor, scheduler: h.scheduler, presenter: h.presenter,
            makeScreen: {
                let screen = M3ScheduledRestScreen(producer: $0, timeZone: $1, displaySelection: $2, windows: windows,
                                                   fullScreen: fullScreen)
                screens.latest = screen
                return screen
            })
        h.runner.start()
        return screens
    }

    /// Moves to `minute`, collecting the stages noted on the way.
    private func stages(_ h: ExecutorHarness, toMinute minute: Int) async throws -> ScheduledBoundaryTiming.Recorder {
        let recorder = ScheduledBoundaryTiming.Recorder()
        try await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            try await h.advance(toMinute: minute)
        }
        return recorder
    }

    private func inOrder(_ stages: [Stage], _ expected: [Stage]) -> Bool {
        var from = stages.startIndex
        for stage in expected {
            guard let found = stages[from...].firstIndex(of: stage) else { return false }
            from = stages.index(after: found)
        }
        return true
    }

    @Test("A stage line carries the planned instant, how late the stage is, and identifiers only")
    func line() {
        let planned = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let id = UUID()
        let event = ScheduledBoundaryTiming.Event(stage: .screenShown, planned: planned,
            at: planned.addingTimeInterval(0.0421), details: [ScheduledBoundaryTiming.id("execution", id)].compactMap { $0 })
        #expect(event.line == "stage=screen-shown planned=\(ScheduledBoundaryTiming.clockTime(planned)) late=+0.042s execution=\(id.uuidString)")
        #expect(ScheduledBoundaryTiming.Event(stage: .promptShown, planned: nil, at: planned, details: ["kind=heads-up"]).line
                == "stage=prompt-shown kind=heads-up")
        #expect(ScheduledBoundaryTiming.Event(stage: .fired, planned: planned, at: planned.addingTimeInterval(-0.5), details: []).late == -0.5)
    }

    @Test("An Auto Start Rest is on screen before its record is written, and the record is the planned instant")
    func restShownBeforeRecord() async throws {
        let h = try ExecutorHarness()
        let restID = UUID()
        let screens = try await run(h, [focus(540, 565), rest(565, 570, id: restID), focus(570, 600)])
        try await h.advance(toMinute: 564)
        let repository = try #require(h.runner.leaseForTesting).repository
        let screen = try #require(screens.latest)
        #expect(h.windows.opened.isEmpty)

        // What the journal and the windows say at the moment the cover is pushed to the window server.
        var atFlush: [(recorded: M3ActualKind?, opened: Int)] = []
        screen.setFlushPresentationForTesting {
            atFlush.append(((try? repository.loadSnapshot()).flatMap { M3NativeAskEpisode.current($0) }?.kind, h.windows.opened.count))
        }
        let recorder = try await stages(h, toMinute: 565)
        let start = try h.instant(565)

        #expect(atFlush.count == 1)
        #expect(atFlush.first?.recorded == .focus && atFlush.first?.opened == 1,
                "at the flush: \(String(describing: atFlush.first))")
        #expect(inOrder(recorder.stages, [.fired, .decided, .screenShown, .persisted, .publicationReady, .passDone]), "\(recorder.stages)")
        #expect(!recorder.stages.contains(.screenWithdrawn))
        #expect(recorder.stages.filter { $0 == .screenShown }.count == 1)
        let shown = try #require(recorder.events.first { $0.stage == .screenShown })
        #expect(shown.planned == start && shown.details.contains("ahead-of-record=true"))
        let decided = try #require(recorder.events.first { $0.stage == .decided })
        #expect(decided.details.contains("from=focus") && decided.details.contains("to=rest"))
        #expect(decided.details.contains("record=\(ScheduledBoundaryTiming.clockTime(start))"))

        // The record describes the same instant, and the screen is the committed Rest's.
        let current = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(current.kind == .rest && current.startedAt == start)
        #expect(shown.details.contains("execution=\(current.executionID.uuidString)"))
        #expect(h.windows.opened == [current.executionID] && h.windows.closed.isEmpty)
        #expect(screen.presentedPhaseID == current.executionID)
        #expect(screen.earlyEndsAt == nil && screen.controls != nil)
        #expect(h.runner.statusSource.status == .running)
        await h.close()
    }

    @Test("The timing log separates the durable write from the publication that follows it")
    func persistedAndPublicationReadyAreSeparateStages() async throws {
        let h = try ExecutorHarness()
        _ = try await run(h, [focus(540, 565), rest(565, 570), focus(570, 600)])
        try await h.advance(toMinute: 564)
        // How many audits the pass has made by each stage.
        let probe = M3NativeReceiptAuthority.AuditProbe()
        var auditsAt: [String: Int] = [:]
        let recorder = ScheduledBoundaryTiming.Recorder { event in
            if auditsAt[event.stage.rawValue] == nil { auditsAt[event.stage.rawValue] = probe.calls + probe.replays }
        }
        try await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            try await M3NativeReceiptAuthority.$auditProbeForTesting.withValue(probe) {
                try await h.advance(toMinute: 565)
            }
        }
        let names = recorder.events.map(\.stage.rawValue)
        // The write is noted before the audit that follows it; the publication after.
        let atPersisted = try #require(auditsAt["persisted"]), atPublication = try #require(auditsAt["publication-ready"])
        #expect(atPublication > atPersisted, "audits by persisted: \(atPersisted), by publication-ready: \(atPublication)")

        func firstIndex(_ name: String) -> Int { names.firstIndex(of: name) ?? -1 }
        #expect(firstIndex("persisted") > firstIndex("screen-shown"), "\(names)")
        #expect(firstIndex("publication-ready") > firstIndex("persisted") && firstIndex("persisted") >= 0, "\(names)")
        #expect(firstIndex("pass-done") > firstIndex("publication-ready"), "\(names)")
        #expect(!names.contains("committed"), "one stage still covers the write and the audit after it: \(names)")
        // Both name the same commit: the Rest's opening.
        let commits = recorder.events.filter { ["persisted", "publication-ready"].contains($0.stage.rawValue) }
            .map { $0.details.first { $0.hasPrefix("commit=") } }
        #expect(commits.count == 2 && commits.first == commits.last && commits.first != nil, "\(commits)")
        await h.close()
    }

    @Test("A Rest leaves the screen at its end before the end is recorded, and the record is the planned end")
    func restDismissedBeforeRecord() async throws {
        let h = try ExecutorHarness()
        let restID = UUID()
        _ = try await run(h, [focus(540, 565), rest(565, 570, id: restID), focus(570, 600)])
        try await h.advance(toMinute: 569)
        let repository = try #require(h.runner.leaseForTesting).repository
        let producer = try #require(h.runner.producer)
        let shownRest = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(shownRest.kind == .rest && h.windows.opened == [shownRest.executionID])

        // The run-loop turn between the dismissal and the pass that records the end.
        var atTurn: [(open: Bool, closed: Int)] = []
        producer.setPresentationTurnForTesting {
            let current = (try? repository.loadSnapshot()).flatMap { M3NativeAskEpisode.current($0) }
            atTurn.append((current?.executionID == shownRest.executionID && current?.endedAt == nil, h.windows.closed.count))
        }
        let recorder = try await stages(h, toMinute: 570)
        let end = try h.instant(570)

        #expect(atTurn.count == 1)
        #expect(atTurn.first?.open == true && atTurn.first?.closed == 1, "at the turn: \(String(describing: atTurn.first))")
        #expect(inOrder(recorder.stages, [.fired, .screenDismissed, .decided, .persisted, .publicationReady, .passDone]), "\(recorder.stages)")
        #expect(!recorder.stages.contains(.screenRestored))
        let dismissed = try #require(recorder.events.first { $0.stage == .screenDismissed })
        #expect(dismissed.planned == end && dismissed.details.contains("ahead-of-record=true"))

        let snapshot = try h.runSnapshot()
        #expect(snapshot.actualIntervals.first { $0.executionID == shownRest.executionID }?.endedAt == end)
        #expect(M3NativeAskEpisode.current(snapshot)?.kind == .focus)
        #expect(h.windows.opened == [shownRest.executionID] && h.windows.closed == [shownRest.executionID])
        await h.close()
    }

    @Test("A Rest whose record fails after its screen showed is taken back at once and reported with Retry")
    func failedRecordTakesTheScreenBack() async throws {
        let h = try ExecutorHarness()
        _ = try await run(h, [focus(540, 565), rest(565, 570), focus(570, 600)])
        try await h.advance(toMinute: 564)
        let repository = try #require(h.runner.leaseForTesting).repository
        let before = try h.runSnapshot()

        repository.failNativeSessionForTesting(.beforeSave)
        let recorder = try await stages(h, toMinute: 565)

        #expect(inOrder(recorder.stages, [.fired, .decided, .screenShown, .failed, .screenWithdrawn, .passDone]),
                "\(recorder.stages)")
        #expect(!recorder.stages.contains(.persisted) && !recorder.stages.contains(.publicationReady))
        // Nothing was recorded, and no Rest is left on screen.
        #expect(try h.runSnapshot() == before)
        #expect(h.windows.presentedPhaseID == nil)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        #expect(h.runner.producer?.state == .blocked)
        guard case .blocked = h.runner.statusSource.status else {
            Issue.record("status is \(h.runner.statusSource.status)")
            await h.close()
            return
        }

        // Retry is the existing recovery, unchanged: here it replays the same
        // command, so the Rest is recorded at its original instant. (A replayed
        // command does not ask for the screen; that rule is not this suite's subject.)
        h.runner.statusSource.performRecovery?(.retry)
        let current = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        let start = try h.instant(565)
        #expect(current.kind == .rest && current.startedAt == start)
        #expect(h.runner.statusSource.status == .running)
        await h.close()
    }

    @Test("An Ask First Rest whose Start fails to save is neither in the record nor on screen")
    func failedStartClickShowsNoRest() async throws {
        let h = try ExecutorHarness()
        let screens = try await run(h, [focus(540, 565), rest(565, 575), focus(575, 600)], mode: .askFirst)
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 565)
        let ask = try #require(h.presenter.visible)
        #expect(ask.kind == .askToStart && ask.blockKind == .rest)
        let repository = try #require(h.runner.leaseForTesting).repository
        let screen = try #require(screens.latest)
        let before = try h.runSnapshot()
        #expect(h.windows.opened.isEmpty)

        repository.failNativeSessionForTesting(.beforeSave)
        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) { await h.presenter.click(start: true) }

        // The save failed: no Rest in the record, and none on screen at any point.
        #expect(try h.runSnapshot() == before)
        #expect(!(try h.runSnapshot()).actualIntervals.contains { $0.kind == .rest })
        #expect(h.windows.presentedPhaseID == nil && screen.presentedPhaseID == nil,
                "cover: \(String(describing: h.windows.presentedPhaseID)) screen: \(String(describing: screen.presentedPhaseID))")
        #expect(h.windows.opened.isEmpty, "a click shows the Rest only after its record: \(h.windows.opened)")
        #expect(!recorder.stages.contains(.screenShown), "\(recorder.stages)")
        #expect(h.runner.restPresentation.restPresentationMode == nil)
        await h.close()
    }

    @Test("An Ask First Rest whose Start is saved shows after the record, with its controls")
    func startClickShowsRestAfterRecord() async throws {
        let h = try ExecutorHarness()
        let screens = try await run(h, [focus(540, 565), rest(565, 575), focus(575, 600)], mode: .askFirst)
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 565)
        let repository = try #require(h.runner.leaseForTesting).repository
        let screen = try #require(screens.latest)
        var atFlush = 0
        screen.setFlushPresentationForTesting { atFlush += 1 }
        _ = repository

        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) { await h.presenter.click(start: true) }

        let current = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(current.kind == .rest)
        #expect(h.windows.opened == [current.executionID] && screen.controls != nil && screen.earlyEndsAt == nil)
        // Not ahead of the record: no early flush, and no "ahead-of-record" stage.
        #expect(atFlush == 0)
        #expect(!recorder.events.contains { $0.details.contains("ahead-of-record=true") }, "\(recorder.events.map(\.line))")
        await h.close()
    }

    @Test("A Rest dismissed ahead of a close that does not follow is put back once the close is settled")
    func dismissedRestThatGoesOnIsRestored() async throws {
        let h = try ExecutorHarness()
        _ = try await run(h, [focus(540, 565), rest(565, 575), focus(575, 600)])
        try await h.advance(toMinute: 567)
        let producer = try #require(h.runner.producer)
        let shownRest = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(h.windows.presentedPhaseID == shownRest.executionID)

        var turns = 0
        producer.setPresentationTurnForTesting { turns += 1 }
        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            await producer.dismissBreakBeforeClose()
            #expect(h.windows.presentedPhaseID == nil && turns == 1)
            // A pass while the close is still due leaves the screen down.
            producer.reconcile()
            #expect(h.windows.presentedPhaseID == nil)
            // The close did not follow: the Rest is still in progress.
            producer.closeSettled()
        }
        #expect(inOrder(recorder.stages, [.screenDismissed, .screenRestored]), "\(recorder.stages)")
        #expect(h.windows.presentedPhaseID == shownRest.executionID)
        #expect(h.windows.opened == [shownRest.executionID, shownRest.executionID])
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.executionID == shownRest.executionID)

        // With no Rest on screen there is nothing to dismiss and no turn to wait.
        try await h.advance(toMinute: 580)
        await producer.dismissBreakBeforeClose()
        #expect(turns == 2, "the Rest's own end takes one turn; a later close takes none")
        await h.close()
    }

    @Test("A plan change during a Rest: at the Rest's end the screen goes first, then the old run closes at that end")
    func handoverDismissesBeforeTheSwitch() async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA), focus(615, 660, id: next), focus(700, 730)])
        try await h.advance(toMinute: 605)
        #expect(h.windows.opened.count == 1)
        try h.editPlan { $0.map { $0.id == next ? self.focus(630, 660, id: next) : $0 } }
        await h.advance(to: try h.instant(605).addingTimeInterval(1))
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)
        let producer = try #require(h.runner.producer)
        let repository = try #require(h.runner.leaseForTesting).repository

        var atTurn: [(open: Bool, closed: Int, generation: Int?)] = []
        producer.setPresentationTurnForTesting {
            let rest = (try? repository.loadSnapshot())?.actualIntervals.first { $0.plannedOccurrenceID == restA }
            atTurn.append((rest != nil && rest?.endedAt == nil, h.windows.closed.count, h.runner.leaseForTesting?.generation))
        }
        let recorder = try await stages(h, toMinute: 615)
        let end = try h.instant(615)

        #expect(atTurn.count == 1)
        #expect(atTurn.first?.open == true && atTurn.first?.closed == 1 && atTurn.first?.generation == 0,
                "at the turn: \(String(describing: atTurn.first))")
        #expect(recorder.stages.contains(.screenDismissed) && !recorder.stages.contains(.screenRestored))
        #expect(!h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 1)
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        #expect(old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt == end)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        await h.close()
    }

    @Test("A due close at a moved workday end completes there even when the run reconciles while the screen is leaving")
    func dueWorkdayEndCloseSurvivesReconcile() async throws {
        let h = try ExecutorHarness()
        let restA = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA)])
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        // The Rest is extended by five minutes: it now ends at 10:20.
        let controls = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: controls.token, seconds: 300))
        let extendedEnd = try h.instant(620)
        #expect(try #require(M3NativeReceiptAuthority.audit(try h.runSnapshot())).context.active(try h.runSnapshot())?.effectiveEndAt == extendedEnd)
        // Today's end moves to 10:17, inside the extended Rest.
        let calendar = try #require(h.store.futureWorkdayService)
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 617), replacing: calendar.load(for: h.day))
        _ = h.store.refreshPlanAuthority()
        try await h.store.reloadConfigurationFromPersistence()
        h.runner.calendarMayHaveChanged()
        await h.advance(to: try h.instant(610).addingTimeInterval(1))
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)
        #expect(h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        #expect(h.windows.opened.count == 1 && h.windows.closed.isEmpty)

        // While the Rest's screen is leaving at 10:17, the same run reconciles.
        var turns = 0
        producer.setPresentationTurnForTesting {
            turns += 1
            producer.reconcile()
        }
        let recorder = try await stages(h, toMinute: 617)
        let end = try h.instant(617)

        #expect(turns == 1)
        #expect(!h.runner.resegmentPending, "the close was re-planned instead of completing")
        #expect(!h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        #expect(old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt == end,
                "Rest ended at \(String(describing: old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt))")
        // The screen left once, at 10:17, and did not come back while the close was due.
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        #expect(!recorder.stages.contains(.screenRestored), "\(recorder.stages)")

        // Nothing of the old run reaches 10:20.
        try await h.advance(toMinute: 621)
        let later = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(later.snapshot == old.snapshot)
        #expect(!later.snapshot.actualIntervals.contains { ($0.endedAt ?? .distantFuture) > end })
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        await h.close()
    }

    /// A Rest from 10:00, extended at 10:10 to end at 10:20, with today's end
    /// then moved to 10:17: the run closes there, at 10:17, inside the Rest.
    private func extendedRestPastAMovedWorkdayEnd(_ h: ExecutorHarness, rest restA: UUID) async throws -> M3NativeAskProducer {
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        let controls = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: controls.token, seconds: 300))
        let calendar = try #require(h.store.futureWorkdayService)
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 617), replacing: calendar.load(for: h.day))
        _ = h.store.refreshPlanAuthority()
        try await h.store.reloadConfigurationFromPersistence()
        h.runner.calendarMayHaveChanged()
        await h.advance(to: try h.instant(610).addingTimeInterval(1))
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)
        #expect(h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        #expect(h.windows.opened.count == 1 && h.windows.closed.isEmpty)
        return producer
    }

    enum EarlierArrival: String, CaseIterable, Sendable { case reconcile, calendarChange }

    @Test("A due close at a moved workday end is not moved to the Rest's extended end by a reconcile or calendar change that arrives before its wake runs",
          arguments: EarlierArrival.allCases, [0.0, 2.0])
    func dueWorkdayEndCloseIsNotMovedByAnEarlierArrival(arrival: EarlierArrival, lateBy: TimeInterval) async throws {
        let h = try ExecutorHarness()
        let restA = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA)])
        let producer = try await extendedRestPastAMovedWorkdayEnd(h, rest: restA)
        let end = try h.instant(617), extendedEnd = try h.instant(620)

        // The 10:17 wake is queued and has not started when the clock reaches
        // (or has just passed) 10:17 and something else runs first.
        await h.advance(to: end.addingTimeInterval(-1))
        h.clock.seconds += 1 + lateBy
        h.clock.now = end.addingTimeInterval(lateBy)
        let observed = h.clock.now
        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            switch arrival {
            case .reconcile:
                producer.reconcile()
            case .calendarChange:
                h.runner.calendarMayHaveChanged()
                let change = h.scheduler.handles.last!
                change.fired = true
                await change.action()
            }
            // Handed off at once at the workday end that has come, never at the Rest's end.
            #expect(h.runner.handoverAt == end, "handed off at \(String(describing: h.runner.handoverAt))")
            await h.advance(to: observed)
        }

        #expect(!h.runner.resegmentPending, "the close was moved instead of completing")
        #expect(!h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        let ended = old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt
        // Closed when it was observed due: at 10:17, or as late as the observation was; never at 10:20.
        #expect(ended == observed, "Rest ended at \(String(describing: ended))")
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        // The screen left before the close was recorded, and did not come back.
        #expect(recorder.events.contains { $0.stage == .screenDismissed && $0.details.contains("ahead-of-record=true") },
                "\(recorder.stages)")
        #expect(!recorder.stages.contains(.screenRestored), "\(recorder.stages)")

        // Nothing of the old run reaches 10:20.
        await h.advance(to: extendedEnd.addingTimeInterval(60))
        let later = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(later.snapshot == old.snapshot)
        #expect(!later.snapshot.actualIntervals.contains { ($0.endedAt ?? .distantFuture) > observed })
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        await h.close()
    }

    @Test("A pause that begins while a due close's screen is leaving ends with the run it paused: the next run's status, Ask and History are its own",
          arguments: [true, false])
    func pauseWhileADueCloseLeavesEndsWithItsRun(resumesToday: Bool) async throws {
        let h = try ExecutorHarness()
        let restA = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA)],
                          tomorrow: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "",
                                           startPolicyOverride: .askFirst)])
        let producer = try await extendedRestPastAMovedWorkdayEnd(h, rest: restA)
        let end = try h.instant(617)

        // Pause today is clicked during the turn after the 10:17 dismissal.
        var turns = 0
        producer.setPresentationTurnForTesting {
            turns += 1
            h.store.remindersPause.pauseToday()
        }
        try await h.advance(toMinute: 617)
        #expect(turns == 1)

        // The old run closed once, at 10:17, and the pause it was given went with it.
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        #expect(old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt == end)
        #expect(h.runner.leaseForTesting == nil && h.runner.phaseForTesting == .paused, "\(h.runner.phaseForTesting)")
        #expect(h.runner.pauseClosesAt == nil, "pause still closes at \(String(describing: h.runner.pauseClosesAt))")
        #expect(h.runner.pendingWakeNamesForTesting.isDisjoint(with: ["pause", "safePoint"]), "\(h.runner.pendingWakeNamesForTesting)")
        #expect(h.runner.statusSource.status == .remindersPausedToday)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)

        if resumesToday {
            try await h.advance(toMinute: 618)
            h.store.remindersPause.resumeToday()
            #expect(h.runner.pauseClosesAt == nil)
            #expect(h.runner.statusSource.status != .remindersPausedToday, "\(String(describing: h.runner.statusSource.status))")
        }
        // Nothing of the old run reaches 10:20, where its pause would have closed it.
        try await h.advance(toMinute: 621)
        let later = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(later.snapshot == old.snapshot)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)

        // The next day's run: running, asking, and counted up to now.
        try await h.advance(toMinute: 541, on: h.nextDay)
        #expect(!h.store.remindersPause.isPausedToday)
        // (A run resumed today after the workday ended waits for tomorrow and follows into it.)
        let lease = try #require(h.runner.leaseForTesting)
        #expect(h.runner.phaseForTesting == .running)
        #expect(lease.day == (resumesToday ? h.day : h.nextDay).storageKey && lease.generation == (resumesToday ? 1 : 0),
                "\(lease.day) generation \(lease.generation)")
        #expect(h.runner.pauseClosesAt == nil, "pause still closes at \(String(describing: h.runner.pauseClosesAt))")
        #expect(h.runner.statusSource.status == .running, "\(String(describing: h.runner.statusSource.status))")
        #expect(h.presenter.visible?.kind == .askToStart, "\(String(describing: h.presenter.visible?.kind))")
        let executing = h.runner.executingRun
        #expect(executing == .init(run: .init(key: lease.day, generation: lease.generation), endsBy: nil),
                "\(String(describing: executing))")
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 550, on: h.nextDay)
        let reader = M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(source.rootAdmission?.stamp), historyCutoff: { nil },
            executingRun: { h.runner.executingRun })
        let today = try #require(reader.day(h.nextDay.storageKey, observedAt: h.clock.now))
        #expect(today.duration(of: .focus) == 9 * 60 && today.intervals.last?.isOpen == true && !today.isIncomplete,
                "\(today.duration(of: .focus)) s of Focus, \(today.intervals.count) intervals, incomplete \(today.isIncomplete)")
        let yesterday = try #require(reader.day(h.day.storageKey, observedAt: h.clock.now))
        #expect(yesterday.intervals.last?.end == end && !yesterday.isIncomplete,
                "\(String(describing: yesterday.intervals.last?.end))")
        await h.close()
    }

    /// What runs first when the main thread is free again at 10:20.
    enum AfterTheStall: String, CaseIterable, Sendable {
        /// The calendar change, applied for the first time; then the old run's own Rest-end wake.
        case changeFirstApplied
        /// The same, with the Settings default also changed from Auto Start to Ask First:
        /// applying the change saves the run's policy, and the kernel reconciles the old plan before it.
        case changeFirstAppliedWithANewDefault
        /// The calendar change again (it was applied before the stall, with the 10:17 close queued).
        case changeAppliedAgain
        /// No calendar change: the queued wakes, latest first, so the old run's own comes before the 10:17 close.
        case ownWakeFirst
        /// No calendar change: the old run reconciles (a presence change, a click), then the queued wakes.
        case ownReconcileFirst
        /// No calendar change: Pause today is clicked, then the queued wakes.
        case pauseFirst
    }

    @Test("A block deleted from the plan is never entered by the old run when the main thread stalls past a shortened workday end to the Rest's end, whatever runs first after the stall",
          arguments: AfterTheStall.allCases)
    func deletedSuccessorIsNotEnteredAfterAStall(first: AfterTheStall) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA), focus(620, 660, id: next)])
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        // The Rest is extended to 10:20, where the old plan's next block starts by Auto Start.
        let controls = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: controls.token, seconds: 300))
        let workdayEnd = try h.instant(617), restEnd = try h.instant(620)
        #expect(try #require(M3NativeReceiptAuthority.audit(try h.runSnapshot())).context.active(try h.runSnapshot())?.effectiveEndAt == restEnd)
        // That block is deleted and today's end moves to 10:17.
        let plans = try #require(h.store.planCommandService)
        let plan = try plans.load(for: h.day)
        _ = try plans.save(blocks: plan.blocks.filter { $0.id != next }, for: h.day, expectedRevision: plan.revision,
                           within: plans.workday(for: h.day))
        let calendar = try #require(h.store.futureWorkdayService)
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 617), replacing: calendar.load(for: h.day))
        _ = h.store.refreshPlanAuthority()
        try await h.store.reloadConfigurationFromPersistence()
        let firstApplication = first == .changeFirstApplied || first == .changeFirstAppliedWithANewDefault
        if first == .changeFirstAppliedWithANewDefault {
            var draft = GentleLoopConfigurationDraft(h.store.configuration)
            draft.defaultStartPolicy = .askFirst
            try await h.store.updateConfiguration(draft.configuration())
        }
        if !firstApplication {
            h.runner.calendarMayHaveChanged()
            await h.advance(to: try h.instant(610).addingTimeInterval(1))
            #expect(h.runner.resegmentPending && h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        }
        #expect(h.runner.leaseForTesting?.generation == 0 && h.windows.opened.count == 1 && h.windows.closed.isEmpty)

        // The main thread is busy until 10:20. Everything due by then is queued and nothing has run.
        h.clock.seconds += restEnd.timeIntervalSince(h.clock.now)
        h.clock.now = restEnd
        let due = h.scheduler.handles.filter { !$0.cancelled && !$0.fired && $0.due <= restEnd }.sorted { ($0.due, $0.order) < ($1.due, $1.order) }
        let queued = first == .ownWakeFirst ? Array(due.reversed()) : due
        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            if first == .ownReconcileFirst {
                producer.reconcile()
            } else if first == .pauseFirst {
                // A pause at or after a due close closes the run at once, in place.
                h.store.remindersPause.pauseToday()
                #expect(h.runner.phaseForTesting == .paused && h.runner.leaseForTesting == nil, "\(h.runner.phaseForTesting)")
            } else if first != .ownWakeFirst {
                h.runner.calendarMayHaveChanged()
                let change = h.scheduler.handles.last!
                change.fired = true
                await change.action()
                // The close is due: the old run is handed off at the workday
                // end at once, still open, its close queued and not yet run.
                #expect(h.runner.handoverAt == workdayEnd, "handed off at \(String(describing: h.runner.handoverAt))")
                #expect(h.runner.leaseForTesting?.generation == 0 && h.runner.resegmentPending
                        && h.runner.pendingWakeNamesForTesting.contains("safePoint"))
            }
            // Then everything that was queued, the old run's Rest-end wake
            // included, as callbacks the main thread had already taken: a
            // cancelled one still runs and has to find out it is stale.
            for handle in queued where !handle.fired {
                handle.fired = true
                await handle.action()
            }
        }
        let openRun = h.runner.leaseForTesting?.generation, closedBeforeTheClose = h.windows.closed
        let coverLeftBeforeTheClose = openRun == 0 && closedBeforeTheClose == h.windows.opened
        // Then the close.
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) { await h.advance(to: restEnd) }

        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        // The old journal: no transition into the deleted block, kept or not
        // (one entered and closed at the same instant leaves no interval).
        let entered = old.snapshot.actionReceipts
            .compactMap { try? M3NativeWire.decode(M3ActualTransitionResult.self, $0.resultData) }.compactMap(\.activeExecutionID)
        #expect(entered.count == 2 && Set(entered) == Set(old.snapshot.actualIntervals.map(\.executionID)),
                "the old journal has \(entered.count) entered blocks for \(old.snapshot.actualIntervals.count) recorded: \(old.snapshot.actualIntervals.map { "\($0.kind)" })")
        #expect(!recorder.events.contains { $0.stage == .decided && $0.details.contains("occurrence=\(next.uuidString)") },
                "the old run decided to enter the deleted block: \(recorder.events.filter { $0.stage == .decided }.map(\.line))")
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next })
        #expect(try !M3NativeAskEpisode.claims(old.snapshot).contains { $0.occurrenceID == next })
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        // The Rest is closed once, at the instant the close was observed (here its own end).
        let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
        #expect(rests.count == 1 && rests.first?.endedAt == restEnd, "\(rests.map { String(describing: $0.endedAt) })")
        #expect(!h.runner.resegmentPending && h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        #expect(!h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        // The cover left once, before the close was recorded: with the run
        // still open, or dismissed by the close's wake ahead of its record.
        // (A pause closes the run in place, the cover going with it, as at
        // any handed-off end.)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        let dismissals = recorder.events.filter { $0.stage == .screenDismissed }.map { $0.details.contains("ahead-of-record=true") }
        let expectedDismissals: [Bool] = coverLeftBeforeTheClose || first == .pauseFirst ? [] : [true]
        #expect(dismissals == expectedDismissals, "\(dismissals) in \(recorder.stages)")
        #expect(!recorder.stages.contains(.screenRestored) && !recorder.stages.contains(.screenShown), "\(recorder.stages)")
        #expect(h.presenter.visible == nil)

        // No run of today holds the deleted block afterwards.
        try await h.advance(toMinute: 625)
        let later = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(later.snapshot == old.snapshot)
        if let following = try? M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                                        day: h.day.storageKey, generation: 1) {
            #expect(!following.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next })
            #expect(!following.snapshot.plannedOccurrences.contains { $0.occurrenceID == next })
        }
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        await h.close()
    }

    /// A click on the Rest's cover while today's end, shortened twice, waits to close the run.
    enum CoverClick: String, CaseIterable, Sendable {
        /// Start Focus at 10:18: the 10:17 close is due and has not run.
        case startFocusAfterTheEnd
        /// Extend at 10:18, the same.
        case extendAfterTheEnd
        /// Extend at 10:16, before the end: still the person's to give.
        case extendBeforeTheEnd
    }

    @Test("A workday end shortened a second time inside a Rest moves the old run's refusal point with its close: a cover click past that end is refused and the deleted block is never entered",
          arguments: CoverClick.allCases)
    func secondShorteningMovesTheRefusalPoint(click: CoverClick) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA), focus(618, 660, id: next)])
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        // The Rest is extended to 10:20, over the old plan's 10:18 Focus.
        let shown = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: shown.token, seconds: 300))
        let workdayEnd = try h.instant(617), restEnd = try h.instant(620)
        #expect(try #require(M3NativeReceiptAuthority.audit(try h.runSnapshot())).context.active(try h.runSnapshot())?.effectiveEndAt == restEnd)
        // That Focus is deleted, and today's end moves to 10:19, then to 10:17.
        let plans = try #require(h.store.planCommandService)
        let plan = try plans.load(for: h.day)
        _ = try plans.save(blocks: plan.blocks.filter { $0.id != next }, for: h.day, expectedRevision: plan.revision,
                           within: plans.workday(for: h.day))
        let calendar = try #require(h.store.futureWorkdayService)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        for (step, minute) in [619, 617].enumerated() {
            try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: minute), replacing: calendar.load(for: h.day))
            _ = h.store.refreshPlanAuthority()
            try await h.store.reloadConfigurationFromPersistence()
            h.runner.calendarMayHaveChanged()
            await h.advance(to: try h.instant(610).addingTimeInterval(TimeInterval(step + 1)))
            let end = try h.instant(minute)
            #expect(h.runner.resegmentPending && h.runner.pendingWakeNamesForTesting.contains("safePoint") && h.runner.handoverAt == nil)
            // The close, the run's held wakes and its owner's refusal point all follow the end.
            #expect(producer.wakeCutoff == end, "wakes held from \(String(describing: producer.wakeCutoff))")
            #expect(owner.handoffAt == end, "the owner refuses from \(String(describing: owner.handoffAt)), the close is at \(end)")
        }
        #expect(h.runner.leaseForTesting?.generation == 0 && h.windows.opened.count == 1 && h.windows.closed.isEmpty)
        let controls = try #require(try producer.askRestControls())
        let source = try #require(h.store.scheduledExecutionRepository)
        func oldRun() throws -> M3IsolatedLegacyHandover.PriorDay {
            try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source, day: h.day.storageKey, generation: 0)
        }
        func entered(_ snapshot: M3DataSnapshot) -> [UUID] {
            snapshot.actionReceipts.compactMap { try? M3NativeWire.decode(M3ActualTransitionResult.self, $0.resultData) }
                .compactMap(\.activeExecutionID)
        }

        if click == .extendBeforeTheEnd {
            // Before the end the Rest is still the person's: Extend is taken, and the run still closes at 10:17.
            try await h.advance(toMinute: 616)
            let seconds = try #require(controls.availableSeconds.min())
            try producer.restAction(.extend(token: controls.token, seconds: seconds))
            let extended = try #require(M3NativeReceiptAuthority.audit(try h.runSnapshot())).context.active(try h.runSnapshot())?.effectiveEndAt
            #expect(extended == restEnd.addingTimeInterval(TimeInterval(seconds)), "\(String(describing: extended))")
            #expect(owner.handoffAt == workdayEnd && h.runner.handoverAt == nil)
            try await h.advance(toMinute: 625)
            let old = try oldRun()
            #expect(old.status == .cleanExit, "old run: \(old.status)")
            let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
            #expect(rests.count == 1 && rests.first?.endedAt == workdayEnd, "\(rests.map { String(describing: $0.endedAt) })")
            #expect(entered(old.snapshot).count == 2)
            #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
            await h.close()
            return
        }

        // The main thread is busy until 10:18: the 10:17 close is queued and has not run.
        let clickAt = try h.instant(618)
        h.clock.seconds += clickAt.timeIntervalSince(h.clock.now)
        h.clock.now = clickAt
        let recorder = ScheduledBoundaryTiming.Recorder()
        var refusal: (any Error)?
        ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            do {
                switch click {
                case .startFocusAfterTheEnd: try producer.restAction(.focusNow(token: controls.token))
                default: try producer.restAction(.extend(token: controls.token, seconds: 60))
                }
            } catch { refusal = error }
        }
        #expect(refusal as? M3NativeSessionError == .handoffReached, "the click was answered with \(String(describing: refusal))")
        let before = try oldRun().snapshot
        #expect(entered(before).count == 2, "the old journal has \(entered(before).count) entered blocks")
        #expect(!before.actualIntervals.contains { $0.plannedOccurrenceID == next })
        let stillEnds = try M3NativeReceiptAuthority.audit(before)?.context.active(before)?.effectiveEndAt
        #expect(stillEnds == restEnd, "the Rest now ends at \(String(describing: stillEnds))")
        #expect(h.runner.leaseForTesting?.generation == 0)
        // Then the close.
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) { await h.advance(to: clickAt) }

        let old = try oldRun()
        #expect(entered(old.snapshot).count == 2 && Set(entered(old.snapshot)) == Set(old.snapshot.actualIntervals.map(\.executionID)),
                "the old journal has \(entered(old.snapshot).count) entered blocks for \(old.snapshot.actualIntervals.count) recorded: \(old.snapshot.actualIntervals.map { "\($0.kind)" })")
        #expect(!recorder.events.contains { $0.stage == .decided && $0.details.contains("occurrence=\(next.uuidString)") },
                "the old run decided to enter the deleted block: \(recorder.events.filter { $0.stage == .decided }.map(\.line))")
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next })
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        // The Rest is closed once, when the close was observed.
        let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
        #expect(rests.count == 1 && rests.first?.endedAt == clickAt, "\(rests.map { String(describing: $0.endedAt) })")
        #expect(!h.runner.resegmentPending && h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        #expect(!recorder.stages.contains(.screenRestored) && !recorder.stages.contains(.screenShown), "\(recorder.stages)")
        try await h.advance(toMinute: 625)
        #expect(try oldRun().snapshot == old.snapshot)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        await h.close()
    }

    @Test("A policy save that the clock carries onto a queued workday-end close is refused or saved, and the old run still closes its Rest there",
          arguments: [1, 2])
    func policySaveReachingTheCloseKeepsTheCleanExit(reachedOnOwnerRead: Int) async throws {
        let h = try ExecutorHarness()
        let restA = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA)])
        _ = try await extendedRestPastAMovedWorkdayEnd(h, rest: restA)
        let end = try h.instant(617)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        #expect(owner.handoffAt == end && h.runner.handoverAt == nil)
        // One second before the close, the Settings default changes from Auto
        // Start to Ask First: the run's policy is saved. The owner reads its
        // clock as it goes, and one of those readings is already 10:17.
        await h.advance(to: end.addingTimeInterval(-1))
        var draft = GentleLoopConfigurationDraft(h.store.configuration)
        draft.defaultStartPolicy = .askFirst
        try await h.store.updateConfiguration(draft.configuration())
        var reads = 0
        owner.holdClockForTesting { [clock = h.clock] in
            reads += 1
            if reads == reachedOnOwnerRead, clock.now < end {
                clock.seconds += end.timeIntervalSince(clock.now)
                clock.now = end
            }
            return clock.read()
        }
        h.runner.calendarMayHaveChanged()
        let change = h.scheduler.handles.last!
        change.fired = true
        await change.action()
        #expect(reads >= 1, "the policy save never read the owner's clock")
        #expect(h.runner.leaseForTesting?.generation == 0 && h.runner.resegmentPending)
        owner.holdClockForTesting { [clock = h.clock] in clock.read() }
        // Then the close, at 10:17.
        await h.advance(to: end)

        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
        #expect(rests.count == 1 && rests.first?.endedAt == end, "the Rest ended at \(rests.map { String(describing: $0.endedAt) })")
        #expect(!h.runner.resegmentPending && h.runner.handoverAt == nil && !h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        try await h.advance(toMinute: 625)
        let later = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(later.snapshot == old.snapshot)
        await h.close()
    }

    private func moveWorkdayEnd(_ h: ExecutorHarness, to minute: Int) async throws {
        let calendar = try #require(h.store.futureWorkdayService)
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: minute), replacing: calendar.load(for: h.day))
        _ = h.store.refreshPlanAuthority()
        try await h.store.reloadConfigurationFromPersistence()
    }

    /// Wakes still to fire that are due at exactly `instant`.
    private func liveWakes(_ h: ExecutorHarness, at instant: Date) -> Int {
        h.scheduler.handles.filter { !$0.cancelled && !$0.fired && $0.due == instant }.count
    }

    /// How the close at the shortened workday end is observed.
    enum CloseCallback: String, CaseIterable, Sendable {
        /// Its wake runs at 10:17.
        case onTime
        /// The main thread is busy until 10:18, where Start Focus is clicked on the cover first.
        case lateAfterStartFocus
        /// The same, with Extend.
        case lateAfterExtend
    }

    @Test("A workday end shortened into a Rest that is already handed off at its own end moves the close, the held wakes and the owner's refusal point there",
          arguments: CloseCallback.allCases)
    func shorteningAfterARestEndHandoverMovesTheClose(callback: CloseCallback) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA), focus(618, 660, id: next)])
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        let shown = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: shown.token, seconds: 300))
        let workdayEnd = try h.instant(617), restEnd = try h.instant(620)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        // The old plan's next block is deleted: the run is handed off at the Rest's own end, 10:20.
        let plans = try #require(h.store.planCommandService)
        let plan = try plans.load(for: h.day)
        _ = try plans.save(blocks: plan.blocks.filter { $0.id != next }, for: h.day, expectedRevision: plan.revision,
                           within: plans.workday(for: h.day))
        _ = h.store.refreshPlanAuthority()
        h.runner.calendarMayHaveChanged()
        await h.advance(to: try h.instant(610).addingTimeInterval(1))
        #expect(h.runner.resegmentPending && h.runner.handoverAt == restEnd && owner.handoffAt == restEnd && producer.wakeCutoff == restEnd)
        // Then today's end moves to 10:17, inside the Rest: everything moves there.
        try await moveWorkdayEnd(h, to: 617)
        h.runner.calendarMayHaveChanged()
        await h.advance(to: try h.instant(610).addingTimeInterval(2))
        #expect(h.runner.resegmentPending && h.runner.pendingWakeNamesForTesting.contains("safePoint"))
        #expect(liveWakes(h, at: workdayEnd) == 1 && liveWakes(h, at: restEnd) == 0,
                "\(liveWakes(h, at: workdayEnd)) wakes at the workday end, \(liveWakes(h, at: restEnd)) at the Rest's")
        #expect(producer.wakeCutoff == workdayEnd, "wakes held from \(String(describing: producer.wakeCutoff))")
        #expect(owner.handoffAt == workdayEnd, "the owner refuses from \(String(describing: owner.handoffAt))")
        #expect(h.runner.leaseForTesting?.generation == 0 && h.windows.opened.count == 1 && h.windows.closed.isEmpty)
        let controls = try #require(try producer.askRestControls())
        let source = try #require(h.store.scheduledExecutionRepository)
        func oldRun() throws -> M3IsolatedLegacyHandover.PriorDay {
            try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source, day: h.day.storageKey, generation: 0)
        }
        func entered(_ snapshot: M3DataSnapshot) -> [UUID] {
            snapshot.actionReceipts.compactMap { try? M3NativeWire.decode(M3ActualTransitionResult.self, $0.resultData) }
                .compactMap(\.activeExecutionID)
        }

        let observed = callback == .onTime ? workdayEnd : try h.instant(618)
        let recorder = ScheduledBoundaryTiming.Recorder()
        if callback != .onTime {
            h.clock.seconds += observed.timeIntervalSince(h.clock.now)
            h.clock.now = observed
            var refusal: (any Error)?
            ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
                do {
                    switch callback {
                    case .lateAfterStartFocus: try producer.restAction(.focusNow(token: controls.token))
                    default: try producer.restAction(.extend(token: controls.token, seconds: 60))
                    }
                } catch { refusal = error }
            }
            #expect(refusal as? M3NativeSessionError == .handoffReached, "the click was answered with \(String(describing: refusal))")
            let before = try oldRun().snapshot
            #expect(entered(before).count == 2, "the old journal has \(entered(before).count) entered blocks")
            let stillEnds = try M3NativeReceiptAuthority.audit(before)?.context.active(before)?.effectiveEndAt
            #expect(stillEnds == restEnd, "the Rest now ends at \(String(describing: stillEnds))")
            #expect(h.runner.leaseForTesting?.generation == 0)
        }
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) { await h.advance(to: observed) }

        let old = try oldRun()
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        #expect(entered(old.snapshot).count == 2 && Set(entered(old.snapshot)) == Set(old.snapshot.actualIntervals.map(\.executionID)),
                "the old journal has \(entered(old.snapshot).count) entered blocks for \(old.snapshot.actualIntervals.count) recorded")
        #expect(!recorder.events.contains { $0.stage == .decided && $0.details.contains("occurrence=\(next.uuidString)") })
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next })
        let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
        #expect(rests.count == 1 && rests.first?.endedAt == observed, "the Rest ended at \(rests.map { String(describing: $0.endedAt) })")
        #expect(!h.runner.resegmentPending && h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        // The cover left exactly once and did not come back.
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        #expect(!recorder.stages.contains(.screenRestored) && !recorder.stages.contains(.screenShown), "\(recorder.stages)")
        if callback == .onTime {
            let dismissals = recorder.events.filter { $0.stage == .screenDismissed }.map { $0.details.contains("ahead-of-record=true") }
            #expect(dismissals == [true], "\(dismissals) in \(recorder.stages)")
        }
        try await h.advance(toMinute: 625)
        #expect(try oldRun().snapshot == old.snapshot)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        await h.close()
    }

    /// Today's end changes again while a Rest (10:00, extended to 10:20) waits to be closed.
    enum MovedAgain: String, CaseIterable, Sendable {
        /// A close planned at 10:17 moves back to 10:19.
        case movedBack
        /// The same after Pause today was clicked at 10:16.
        case movedBackWhilePausePending
        /// The same, and Resume is clicked before either end: the run goes on to 10:19.
        case movedBackWhilePausePendingThenResumed
        /// After Pause today, the end planned at 10:17 moves past the Rest, to 10:30.
        case movedPastTheRestWhilePausePending
        /// Pause today is clicked first; then the end moves into the Rest, to 10:17.
        case shortenedWhilePausePending
        /// The same, the change first applied at 10:18.
        case shortenedLateWhilePausePending
        /// The old plan's next block was deleted first (a hand-over at the Rest's own end);
        /// then Pause today, then the end moves into the Rest, to 10:17.
        case shortenedWhilePausePendingAfterAHandover
    }

    @Test("A close waiting inside a Rest follows today's end when it is moved again, with Pause today clicked or not",
          arguments: MovedAgain.allCases)
    func workdayEndMovedAgainMovesTheClose(change: MovedAgain) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        let afterAHandover = change == .shortenedWhilePausePendingAfterAHandover
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA)] + (afterAHandover ? [focus(620, 660, id: next)] : []))
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        let shown = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: shown.token, seconds: 300))
        let restEnd = try h.instant(620), firstEnd = try h.instant(617)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        func apply(at instant: Date) async {
            h.runner.calendarMayHaveChanged()
            await h.advance(to: instant)
        }
        let resumed = change == .movedBackWhilePausePendingThenResumed
        let paused = change != .movedBack && !resumed
        let expected: Date
        switch change {
        case .movedBack, .movedBackWhilePausePending, .movedBackWhilePausePendingThenResumed, .movedPastTheRestWhilePausePending:
            try await moveWorkdayEnd(h, to: 617)
            await apply(at: try h.instant(610).addingTimeInterval(1))
            #expect(h.runner.resegmentPending && owner.handoffAt == firstEnd && liveWakes(h, at: firstEnd) == 1)
            try await h.advance(toMinute: 616)
            if paused || resumed {
                h.store.remindersPause.pauseToday()
                #expect(h.runner.pauseClosesAt == restEnd && h.runner.leaseForTesting?.generation == 0)
            }
            let minute = change == .movedPastTheRestWhilePausePending ? 630 : 619
            try await moveWorkdayEnd(h, to: minute)
            await apply(at: try h.instant(616).addingTimeInterval(1))
            expected = min(try h.instant(minute), restEnd)
            // The old 10:17 close is gone; the close and the owner's refusal point are at the new end.
            #expect(liveWakes(h, at: firstEnd) == 0, "\(liveWakes(h, at: firstEnd)) wakes left at 10:17")
            #expect(liveWakes(h, at: expected) == 1, "\(liveWakes(h, at: expected)) wakes at \(expected)")
            #expect(owner.handoffAt == expected, "the owner refuses from \(String(describing: owner.handoffAt))")
            if resumed {
                h.store.remindersPause.resumeToday()
                #expect(h.runner.pauseClosesAt == nil && h.runner.leaseForTesting?.generation == 0 && h.runner.phaseForTesting == .running)
                #expect(liveWakes(h, at: firstEnd) == 0 && liveWakes(h, at: expected) == 1 && owner.handoffAt == expected)
            }
            if !paused { #expect(producer.wakeCutoff == expected, "wakes held from \(String(describing: producer.wakeCutoff))") }
        case .shortenedWhilePausePending, .shortenedWhilePausePendingAfterAHandover:
            if afterAHandover {
                let plans = try #require(h.store.planCommandService)
                let plan = try plans.load(for: h.day)
                _ = try plans.save(blocks: plan.blocks.filter { $0.id != next }, for: h.day, expectedRevision: plan.revision,
                                   within: plans.workday(for: h.day))
                _ = h.store.refreshPlanAuthority()
                await apply(at: try h.instant(611))
                #expect(h.runner.handoverAt == restEnd && owner.handoffAt == restEnd && liveWakes(h, at: restEnd) == 1)
            }
            try await h.advance(toMinute: 612)
            h.store.remindersPause.pauseToday()
            #expect(h.runner.pauseClosesAt == restEnd && h.runner.leaseForTesting?.generation == 0)
            try await moveWorkdayEnd(h, to: 617)
            await apply(at: try h.instant(613))
            expected = firstEnd
            #expect(liveWakes(h, at: expected) == 1 && owner.handoffAt == expected,
                    "\(liveWakes(h, at: expected)) wakes at 10:17, the owner refuses from \(String(describing: owner.handoffAt))")
        case .shortenedLateWhilePausePending:
            try await h.advance(toMinute: 612)
            h.store.remindersPause.pauseToday()
            #expect(h.runner.pauseClosesAt == restEnd && h.runner.leaseForTesting?.generation == 0)
            try await moveWorkdayEnd(h, to: 617)
            expected = try h.instant(618)
            h.clock.seconds += expected.timeIntervalSince(h.clock.now)
            h.clock.now = expected
            #expect(h.windows.opened.count == 1 && h.windows.closed.isEmpty && h.runner.leaseForTesting?.generation == 0)
            await apply(at: expected)
        }
        if change != .shortenedLateWhilePausePending {
            // Until that end the Rest goes on: still open, on screen, without an end.
            await h.advance(to: expected.addingTimeInterval(-1))
            #expect(h.runner.leaseForTesting?.generation == 0, "the run closed before \(expected)")
            let open = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: #require(h.store.scheduledExecutionRepository),
                                                                  day: h.day.storageKey, generation: 0).snapshot
            let endedEarly = open.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt
            #expect(endedEarly == nil, "the Rest already ended at \(String(describing: endedEarly))")
            #expect(h.windows.opened.count == 1 && h.windows.closed.isEmpty, "\(h.windows.closed.count) covers closed before \(expected)")
        }
        try await h.advance(toMinute: 625)

        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
        #expect(rests.count == 1 && rests.first?.endedAt == expected, "the Rest ended at \(rests.map { String(describing: $0.endedAt) }), expected \(expected)")
        #expect(!h.runner.resegmentPending && h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        #expect(!h.runner.pendingWakeNamesForTesting.contains("safePoint") && !h.runner.pendingWakeNamesForTesting.contains("pause"))
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        #expect((h.runner.phaseForTesting == .paused) == paused, "\(h.runner.phaseForTesting)")
        await h.close()
    }

    /// Resume today, against a close at today's shortened end (10:17) inside a Rest that runs to 10:20.
    enum ResumeAtTheClose: String, CaseIterable, Sendable {
        /// Pause today first, then the end moves to 10:17; Resume during the turn after the 10:17 dismissal.
        case pausedThenShortened
        /// The end moves to 10:17 first, then Pause today; Resume during that turn.
        case shortenedThenPaused
        /// Pause today, then the end moves; the main thread is busy until 10:18, where Resume comes before the close's wake.
        case pausedThenShortenedResumedLate
        /// No pause before the close: Pause today and Resume are both clicked during the turn after the 10:17 dismissal.
        case pausedAndResumedDuringTheTurn
        /// The end moves to 10:17, Pause today, then the end moves past the Rest (10:30): the pause closes the run at
        /// the Rest's end, 10:20, where the changed plan takes over. Resume during the turn after that dismissal.
        case pausedToTheRestEndResumedDuringItsTurn
    }

    @Test("Resume today at or after a due workday-end close does not bring the old run back: it closes once, and the next day starts",
          arguments: ResumeAtTheClose.allCases)
    func resumeAtADueWorkdayEndCloseStillCloses(order: ResumeAtTheClose) async throws {
        let h = try ExecutorHarness()
        let restA = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA)],
                          tomorrow: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "",
                                           startPolicyOverride: .askFirst)])
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        let shown = try #require(try producer.askRestControls())
        try producer.restAction(.extend(token: shown.token, seconds: 300))
        let end = try h.instant(617), restEnd = try h.instant(620)
        let owner = try #require(h.runner.leaseForTesting?.owner)
        func shorten(appliedAt instant: Date) async throws {
            try await moveWorkdayEnd(h, to: 617)
            h.runner.calendarMayHaveChanged()
            await h.advance(to: instant)
            #expect(h.runner.resegmentPending && liveWakes(h, at: end) == 1 && owner.handoffAt == end)
        }
        func pause() {
            h.store.remindersPause.pauseToday()
            #expect(h.runner.pauseClosesAt == restEnd && h.runner.leaseForTesting?.generation == 0)
        }
        switch order {
        case .pausedThenShortened, .pausedThenShortenedResumedLate:
            try await h.advance(toMinute: 612)
            pause()
            try await shorten(appliedAt: try h.instant(613))
        case .shortenedThenPaused:
            try await shorten(appliedAt: try h.instant(611))
            try await h.advance(toMinute: 616)
            pause()
        case .pausedAndResumedDuringTheTurn:
            try await shorten(appliedAt: try h.instant(611))
        case .pausedToTheRestEndResumedDuringItsTurn:
            try await shorten(appliedAt: try h.instant(611))
            try await h.advance(toMinute: 616)
            pause()
            try await moveWorkdayEnd(h, to: 630)
            h.runner.calendarMayHaveChanged()
            await h.advance(to: try h.instant(616).addingTimeInterval(1))
            #expect(h.runner.resegmentPending && liveWakes(h, at: end) == 0 && owner.handoffAt == restEnd)
        }
        #expect(h.windows.opened.count == 1 && h.windows.closed.isEmpty)

        let observed = order == .pausedThenShortenedResumedLate ? try h.instant(618)
            : order == .pausedToTheRestEndResumedDuringItsTurn ? restEnd : end
        var turns = 0
        let recorder = ScheduledBoundaryTiming.Recorder()
        if order == .pausedThenShortenedResumedLate {
            // The close is due and its wake has not run: Resume comes first.
            h.clock.seconds += observed.timeIntervalSince(h.clock.now)
            h.clock.now = observed
            h.store.remindersPause.resumeToday()
            #expect(h.runner.pauseClosesAt == nil)
        } else {
            producer.setPresentationTurnForTesting {
                turns += 1
                if order == .pausedAndResumedDuringTheTurn { h.store.remindersPause.pauseToday() }
                h.store.remindersPause.resumeToday()
            }
        }
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) { await h.advance(to: observed) }
        if order != .pausedThenShortenedResumedLate { #expect(turns == 1, "\(turns) presentation turns") }

        // The old run closed once, at the close; it is not open, and nothing waits to close it.
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        let rests = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == restA }
        #expect(rests.count == 1 && rests.first?.endedAt == observed, "the Rest ended at \(rests.map { String(describing: $0.endedAt) })")
        let openRun = h.runner.leaseForTesting.map { "\($0.day) generation \($0.generation)" }
        #expect(h.runner.leaseForTesting?.generation != 0 || h.runner.leaseForTesting?.day != h.day.storageKey,
                "the old run is still open: \(String(describing: openRun))")
        #expect(!h.runner.resegmentPending && h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        #expect(h.runner.pendingWakeNamesForTesting.isDisjoint(with: ["pause", "safePoint"]), "\(h.runner.pendingWakeNamesForTesting)")
        #expect(!h.store.remindersPause.isPausedToday && h.runner.phaseForTesting != .paused, "\(h.runner.phaseForTesting)")
        #expect(h.runner.statusSource.status != .remindersPausedToday, "\(String(describing: h.runner.statusSource.status))")
        // The cover left once and did not come back.
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        #expect(!recorder.stages.contains(.screenRestored) && !recorder.stages.contains(.screenShown), "\(recorder.stages)")

        // Nothing of the old run reaches 10:20.
        try await h.advance(toMinute: 621)
        let later = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(later.snapshot == old.snapshot)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)

        // The next day's run: running, asking, and counted up to now.
        let reopenedInsideToday = order == .pausedToTheRestEndResumedDuringItsTurn
        if reopenedInsideToday {
            // Today now runs to 10:30: its next run ends there, which the producer reports asynchronously.
            try await h.advance(toMinute: 631)
            for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
            #expect(h.runner.phaseForTesting == .waitingForNextDay, "\(h.runner.phaseForTesting)")
        }
        try await h.advance(toMinute: 541, on: h.nextDay)
        for _ in 0..<50 where h.runner.phaseForTesting != .running { await Task.yield() }
        let lease = try #require(h.runner.leaseForTesting)
        #expect(h.runner.phaseForTesting == .running)
        // (A run opened today after the workday ended waits for tomorrow and follows into it.)
        #expect(lease.day == (reopenedInsideToday ? h.nextDay : h.day).storageKey && lease.generation == (reopenedInsideToday ? 0 : 1),
                "\(lease.day) generation \(lease.generation)")
        #expect(h.runner.pauseClosesAt == nil && h.runner.statusSource.status == .running, "\(String(describing: h.runner.statusSource.status))")
        #expect(h.presenter.visible?.kind == .askToStart, "\(String(describing: h.presenter.visible?.kind))")
        let executing = h.runner.executingRun
        #expect(executing == .init(run: .init(key: lease.day, generation: lease.generation), endsBy: nil),
                "\(String(describing: executing))")
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 550, on: h.nextDay)
        let reader = M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(source.rootAdmission?.stamp), historyCutoff: { nil },
            executingRun: { h.runner.executingRun })
        let today = try #require(reader.day(h.nextDay.storageKey, observedAt: h.clock.now))
        #expect(today.duration(of: .focus) == 9 * 60 && today.intervals.last?.isOpen == true && !today.isIncomplete,
                "\(today.duration(of: .focus)) s of Focus, \(today.intervals.count) intervals, incomplete \(today.isIncomplete)")
        let yesterday = try #require(reader.day(h.day.storageKey, observedAt: h.clock.now))
        // (Reopened inside today, the day goes on to its new end, 10:30.)
        let dayEnd = reopenedInsideToday ? try h.instant(630) : observed
        #expect(yesterday.intervals.contains { $0.end == observed } && yesterday.intervals.last?.end == dayEnd && !yesterday.isIncomplete,
                "\(yesterday.intervals.map { String(describing: $0.end) })")
        await h.close()
    }

    enum ClosingOrder: String, CaseIterable, Sendable { case handoverFirst, pauseFirst }

    @Test("Two closing wakes due at the same Rest end, one running during the other's turn, close the run once and never put the cover back",
          arguments: ClosingOrder.allCases)
    func overlappingClosingWakesKeepTheCoverDown(order: ClosingOrder) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA), focus(615, 660, id: next), focus(700, 730)])
        try await h.advance(toMinute: 605)
        // A plan change hands the run off at the Rest's end; a pause then closes it there too.
        try h.editPlan { $0.map { $0.id == next ? self.focus(630, 660, id: next) : $0 } }
        await h.advance(to: try h.instant(605).addingTimeInterval(1))
        try await h.advance(toMinute: 610)
        h.store.remindersPause.pauseToday()
        let end = try h.instant(615)
        #expect(h.runner.handoverAt == end && h.runner.pauseClosesAt == end)
        #expect(h.runner.pendingWakeNamesForTesting.isSuperset(of: ["safePoint", "pause"]))
        let due = h.scheduler.handles.filter { !$0.cancelled && !$0.fired && $0.due == end }.sorted { $0.order < $1.order }
        try #require(due.count == 2, "\(due.count) wakes due at the Rest's end")
        // The handover's wake was scheduled first. Whichever runs first, the
        // other runs during its turn, while the cover is leaving.
        let (first, second) = order == .handoverFirst ? (due[0], due[1]) : (due[1], due[0])
        let producer = try #require(h.runner.producer)
        var turns = 0
        producer.setPresentationTurnForTesting {
            turns += 1
            second.fired = true
            await second.action()
        }
        await h.advance(to: end.addingTimeInterval(-1))
        h.clock.seconds += 1
        h.clock.now = end
        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            first.fired = true
            await first.action()
            await h.advance(to: end)
        }

        #expect(turns == 1)
        #expect(h.runner.phaseForTesting == .paused && h.runner.leaseForTesting == nil, "\(h.runner.phaseForTesting)")
        #expect(h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        #expect(h.runner.pendingWakeNamesForTesting.isDisjoint(with: ["pause", "safePoint"]))
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        #expect(old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt == end)
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next })
        // The cover left once and was never shown again.
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened, "\(h.windows.opened.count) opened, \(h.windows.closed.count) closed")
        #expect(recorder.stages.filter { $0 == .screenDismissed }.count == 1 && !recorder.stages.contains(.screenRestored)
                && !recorder.stages.contains(.screenShown), "\(recorder.stages)")
        #expect(throws: (any Error).self) {
            _ = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                           day: h.day.storageKey, generation: 1)
        }
        await h.close()
    }

    @Test("A wake that closes the run at a Rest's end does not act when it is cancelled while the screen is leaving")
    func cancelledClosingWakeDoesNotAct() async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        _ = try await run(h, [focus(540, 600), rest(600, 615, id: restA), focus(615, 660, id: next), focus(700, 730)])
        try await h.advance(toMinute: 605)
        try h.editPlan { $0.map { $0.id == next ? self.focus(630, 660, id: next) : $0 } }
        await h.advance(to: try h.instant(605).addingTimeInterval(1))
        #expect(h.runner.resegmentPending)
        let producer = try #require(h.runner.producer)

        // The app quits during the turn between the dismissal and the switch.
        producer.setPresentationTurnForTesting { h.runner.shutdown() }
        try await h.advance(toMinute: 615)

        #expect(h.runner.phaseForTesting == .stopped)
        #expect(h.runner.pendingWakeNamesForTesting.isEmpty)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        let source = try #require(h.store.scheduledExecutionRepository)
        #expect(throws: (any Error).self) {
            _ = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                           day: h.day.storageKey, generation: 1)
        }
        await h.close()
    }

    /// A Rest that a lock interrupted and unlock resumed On-screen: no cover, the menu bar switch offered.
    private func resumeOnScreen(_ h: ExecutorHarness) async throws -> M3ActualInterval {
        try await h.setUp([focus(540, 600), rest(600, 640), focus(640, 700)], mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 605)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 610)
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        let resumed = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(resumed.kind == .rest)
        #expect(h.runner.restPresentation.restPresentationMode == .onScreen)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        return resumed
    }

    @Test("An On-screen Rest gives up the menu bar switch at its end before the end is recorded",
          arguments: [false, true])
    func onScreenRestLeavesBeforeRecord(switchedToCover: Bool) async throws {
        let h = try ExecutorHarness()
        let resumed = try await resumeOnScreen(h)
        let controller = h.runner.restPresentation
        if switchedToCover {
            controller.toggleRestPresentation()
            #expect(controller.restPresentationMode == .offScreen && h.windows.presentedPhaseID == resumed.executionID)
        }
        let repository = try #require(h.runner.leaseForTesting).repository
        let producer = try #require(h.runner.producer)

        var atTurn: [(open: Bool, mode: ScheduledRestPresentationMode?, cover: UUID?)] = []
        producer.setPresentationTurnForTesting {
            let current = (try? repository.loadSnapshot()).flatMap { M3NativeAskEpisode.current($0) }
            atTurn.append((current?.executionID == resumed.executionID && current?.endedAt == nil,
                           controller.restPresentationMode, h.windows.presentedPhaseID))
        }
        let recorder = try await stages(h, toMinute: 640)
        let end = try h.instant(640)

        // The switch is gone and any cover is closed while the Rest is still open in the record.
        #expect(atTurn.count == 1)
        #expect(atTurn.first?.open == true && atTurn.first?.mode == nil && atTurn.first?.cover == nil,
                "at the turn: \(String(describing: atTurn.first))")
        #expect(inOrder(recorder.stages, [.fired, .screenDismissed, .decided, .persisted, .publicationReady, .passDone]), "\(recorder.stages)")
        #expect(!recorder.stages.contains(.screenRestored))
        let snapshot = try h.runSnapshot()
        #expect(snapshot.actualIntervals.first { $0.executionID == resumed.executionID }?.endedAt == end)
        #expect(M3NativeAskEpisode.current(snapshot)?.kind == .focus)
        #expect(controller.restPresentationMode == nil)
        #expect(h.windows.presentedPhaseID == nil && h.windows.closed == h.windows.opened)
        #expect(h.windows.opened.count == (switchedToCover ? 2 : 1))
        await h.close()
    }

    @Test("An On-screen Rest dismissed ahead of a close that does not follow comes back On-screen, with its switch and no cover")
    func onScreenRestThatGoesOnIsRestoredOnScreen() async throws {
        let h = try ExecutorHarness()
        let resumed = try await resumeOnScreen(h)
        let controller = h.runner.restPresentation
        let producer = try #require(h.runner.producer)
        producer.setPresentationTurnForTesting {}
        let before = try h.runSnapshot()

        let recorder = ScheduledBoundaryTiming.Recorder()
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            await producer.dismissBreakBeforeClose()
            #expect(controller.restPresentationMode == nil)
            producer.reconcile()
            #expect(controller.restPresentationMode == nil)
            producer.closeSettled()
        }
        #expect(inOrder(recorder.stages, [.screenDismissed, .screenRestored]), "\(recorder.stages)")
        #expect(controller.restPresentationMode == .onScreen)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.executionID == resumed.executionID)

        // The switch still works both ways on the same execution, with no new record.
        let restored = try h.runSnapshot()
        #expect(restored.actualIntervals == before.actualIntervals)
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .offScreen && h.windows.presentedPhaseID == resumed.executionID)
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .onScreen && h.windows.presentedPhaseID == nil)
        #expect(try h.runSnapshot() == restored)
        await h.close()
    }

    @Test("A Rest dismissed ahead of a close that does not follow comes back in the mode the person chose, whatever is full screen now",
          arguments: [true, false])
    func restoredRestKeepsTheChosenMode(fullScreenApp: Bool) async throws {
        let h = try ExecutorHarness()
        let detector = ScriptedFullScreenDetector(fullScreenApp ? .detected(displayIDs: [2]) : .notDetected)
        _ = try await run(h, [focus(540, 565), rest(565, 575), focus(575, 600)], fullScreen: detector)
        try await h.advance(toMinute: 567)
        let controller = h.runner.restPresentation
        let producer = try #require(h.runner.producer)
        let rest = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        // A full-screen app starts the Rest On-screen; without one it starts under its cover.
        let started: ScheduledRestPresentationMode = fullScreenApp ? .onScreen : .offScreen
        let chosen: ScheduledRestPresentationMode = fullScreenApp ? .offScreen : .onScreen
        #expect(controller.restPresentationMode == started)
        // The person switches it the other way.
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == chosen)
        #expect(h.windows.presentedPhaseID == (chosen == .offScreen ? rest.executionID : nil))
        let asked = detector.observations, opened = h.windows.opened.count

        producer.setPresentationTurnForTesting {}
        await producer.dismissBreakBeforeClose()
        #expect(controller.restPresentationMode == nil && h.windows.presentedPhaseID == nil)
        producer.closeSettled()

        // Back as chosen, not as a fresh look at what is full screen would have it.
        #expect(controller.restPresentationMode == chosen)
        #expect(h.windows.presentedPhaseID == (chosen == .offScreen ? rest.executionID : nil))
        #expect(h.windows.opened.count == opened + (chosen == .offScreen ? 1 : 0))
        #expect(detector.observations == asked, "full screen was looked at again on restore")
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.executionID == rest.executionID)
        // The switch still works from there.
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == started)
        await h.close()
    }

    // MARK: Today's end moved earlier while a scheduled Focus runs

    /// A day whose workday ends at 11:00, with a Focus 10:00–10:30 (and,
    /// when given, a later Focus 10:40–11:00), Auto Start, at 10:20 inside
    /// that Focus. Tomorrow asks first at 09:00.
    private func insideAFocus(_ h: ExecutorHarness, focus focusID: UUID, later: UUID? = nil) async throws {
        _ = try await run(h, [focus(600, 630, id: focusID)] + (later.map { [focus(640, 660, id: $0)] } ?? []),
                          tomorrow: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "",
                                           startPolicyOverride: .askFirst)],
                          todayEnds: 660)
        try await h.advance(toMinute: 620)
        let current = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        let focusStart = try h.instant(600)
        #expect(current.kind == .focus && current.startedAt == focusStart && current.endedAt == nil)
        #expect(h.runner.leaseForTesting?.generation == 0)
    }

    /// The blocks a run's journal entered.
    private func enteredBlocks(_ snapshot: M3DataSnapshot) -> [UUID] {
        snapshot.actionReceipts.compactMap { try? M3NativeWire.decode(M3ActualTransitionResult.self, $0.resultData) }
            .compactMap(\.activeExecutionID)
    }

    /// The main thread is busy from now until `instant`: everything due by
    /// then is queued and runs afterwards, earliest first.
    private func stall(_ h: ExecutorHarness, until instant: Date, recorder: ScheduledBoundaryTiming.Recorder) async {
        h.clock.seconds += instant.timeIntervalSince(h.clock.now)
        h.clock.now = instant
        let due = h.scheduler.handles.filter { !$0.cancelled && !$0.fired && $0.due <= instant }
            .sorted { ($0.due, $0.order) < ($1.due, $1.order) }
        await ScheduledBoundaryTiming.$recorderForTesting.withValue(recorder) {
            for handle in due where !handle.fired {
                handle.fired = true
                await handle.action()
            }
            await h.advance(to: instant)
        }
    }

    /// Nothing is left to close today's runs, and nothing is overdue.
    private func noWakesLeft(_ h: ExecutorHarness) {
        #expect(!h.runner.resegmentPending && h.runner.pauseClosesAt == nil && h.runner.handoverAt == nil)
        #expect(h.runner.pendingWakeNamesForTesting.isDisjoint(with: ["safePoint", "change", "pause"]),
                "\(h.runner.pendingWakeNamesForTesting)")
        let overdue = h.scheduler.handles.filter { !$0.cancelled && !$0.fired && $0.due <= h.clock.now }
        #expect(overdue.isEmpty, "\(overdue.count) wakes overdue at \(h.clock.now)")
    }

    /// The next day's run at 09:01: running, asking, and counted up to 09:10;
    /// today's History ends at `todayEnd` with 30 minutes of Focus, complete.
    private func nextDayStarts(_ h: ExecutorHarness, run expected: (day: SelectedDayPlanDate, generation: Int),
                               todayEnd: Date) async throws {
        try await h.advance(toMinute: 541, on: h.nextDay)
        for _ in 0..<50 where h.runner.phaseForTesting != .running { await Task.yield() }
        let lease = try #require(h.runner.leaseForTesting)
        #expect(h.runner.phaseForTesting == .running)
        #expect(lease.day == expected.day.storageKey && lease.generation == expected.generation,
                "\(lease.day) generation \(lease.generation)")
        #expect(h.runner.statusSource.status == .running, "\(String(describing: h.runner.statusSource.status))")
        #expect(h.presenter.visible?.kind == .askToStart, "\(String(describing: h.presenter.visible?.kind))")
        #expect(h.runner.executingRun == .init(run: .init(key: lease.day, generation: lease.generation), endsBy: nil),
                "\(String(describing: h.runner.executingRun))")
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 550, on: h.nextDay)
        let source = try #require(h.store.scheduledExecutionRepository)
        let reader = M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(source.rootAdmission?.stamp), historyCutoff: { nil },
            executingRun: { h.runner.executingRun })
        let today = try #require(reader.day(h.nextDay.storageKey, observedAt: h.clock.now))
        #expect(today.duration(of: .focus) == 9 * 60 && today.intervals.last?.isOpen == true && !today.isIncomplete,
                "\(today.duration(of: .focus)) s of Focus, \(today.intervals.count) intervals, incomplete \(today.isIncomplete)")
        let yesterday = try #require(reader.day(h.day.storageKey, observedAt: h.clock.now))
        #expect(yesterday.intervals.last?.end == todayEnd && !yesterday.isIncomplete,
                "\(yesterday.intervals.map { String(describing: $0.end) }), incomplete \(yesterday.isIncomplete)")
        #expect(yesterday.duration(of: .focus) == 30 * 60, "\(yesterday.duration(of: .focus)) s of Focus yesterday")
    }

    /// Cases 1 and 2 as asked: at 10:20, inside the 10:00–10:30 Focus, today's
    /// end moved to 10:15 (already passed) or 10:25 (still ahead). Case 3's
    /// late application (saved at 10:20, applied at 10:27) is run here too.
    @Test("Today's end cannot be moved inside a scheduled Focus in progress: the save is refused, the Focus can't end in the past, and the run goes on unchanged",
          arguments: [615, 625])
    func endMovedInsideARunningFocusIsRefused(endMinute: Int) async throws {
        let h = try ExecutorHarness()
        let focusID = UUID()
        try await insideAFocus(h, focus: focusID)
        let calendar = try #require(h.store.futureWorkdayService)
        let plans = try #require(h.store.planCommandService)
        // (Loading the plan marks the started Focus immutable; the Workday editor's snapshot carries that.)
        let planBefore = try plans.load(for: h.day)
        #expect(planBefore.immutableBlockIDs.contains(focusID))
        let workdayBefore = try calendar.load(for: h.day)

        // The end: 10:15 has passed; 10:25 would leave the Focus outside today's workday.
        let refusal: FutureWorkdayError = endMinute <= 620 ? .endInPast : .conflicts([focusID])
        #expect(throws: refusal) {
            try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: endMinute), replacing: workdayBefore)
        }
        // Shortening the Focus in progress to an end that has already passed
        // (10:15, before now): refused. Its end may move only to a time still
        // to come (ExtendFocusInProgressTests).
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try plans.save(blocks: [focus(600, 615, id: focusID)], for: h.day, expectedRevision: planBefore.revision,
                           within: plans.workday(for: h.day))
        }
        #expect(try calendar.load(for: h.day) == workdayBefore)
        #expect(try plans.load(for: h.day) == planBefore)

        // A change notice, applied late at 10:27, finds nothing to apply.
        h.runner.calendarMayHaveChanged()
        let recorder = ScheduledBoundaryTiming.Recorder()
        await stall(h, until: try h.instant(627), recorder: recorder)
        #expect(!h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)
        let open = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(open.kind == .focus && open.endedAt == nil)

        // The Focus ends at its planned 10:30, in the same run; the day at 11:00.
        try await h.advance(toMinute: 661)
        for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
        #expect(h.runner.phaseForTesting == .waitingForNextDay, "\(h.runner.phaseForTesting)")
        let source = try #require(h.store.scheduledExecutionRepository)
        let only = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                              day: h.day.storageKey, generation: 0)
        #expect(only.status == .trackingEnded, "today's run: \(only.status)")
        let focuses = only.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == focusID }
        let plannedEnd = try h.instant(630)
        #expect(focuses.count == 1 && focuses.first?.endedAt == plannedEnd,
                "\(focuses.map { String(describing: $0.endedAt) })")
        #expect(Set(enteredBlocks(only.snapshot)) == Set(only.snapshot.actualIntervals.map(\.executionID)))
        #expect((try? M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 1)) == nil)
        #expect(h.windows.opened.isEmpty)
        noWakesLeft(h)
        try await nextDayStarts(h, run: (h.nextDay, 0), todayEnd: try h.instant(660))
        await h.close()
    }

    /// When the change that ends today at 10:30 is applied.
    enum ShortenedInsideAFocus: String, CaseIterable, Sendable {
        /// Saved and applied at 10:20.
        case appliedAtOnce
        /// Saved at 10:20; the main thread is busy until 10:27, before the new end.
        case appliedLateBeforeTheEnd
        /// Saved at 10:20; the main thread is busy until 10:42, past the new end
        /// and past the deleted block's 10:40 start.
        case appliedLateAfterTheEnd
    }

    /// The closest change the write path allows: the later block is deleted
    /// and today's end moves to 10:30, the in-progress Focus's own end.
    @Test("Today's end moved earlier to a running Focus's end closes the old run once at the observed instant, or at the Focus's own end if that came first, and nothing of the old plan acts after it",
          arguments: ShortenedInsideAFocus.allCases)
    func endMovedEarlierDuringAFocus(applied: ShortenedInsideAFocus) async throws {
        let h = try ExecutorHarness()
        let focusID = UUID(), later = UUID()
        try await insideAFocus(h, focus: focusID, later: later)
        let plans = try #require(h.store.planCommandService)
        let plan = try plans.load(for: h.day)
        _ = try plans.save(blocks: plan.blocks.filter { $0.id != later }, for: h.day, expectedRevision: plan.revision,
                           within: plans.workday(for: h.day))
        try await moveWorkdayEnd(h, to: 630)
        h.runner.calendarMayHaveChanged()
        let newEnd = try h.instant(630)
        let observed = try h.instant(applied == .appliedAtOnce ? 620 : applied == .appliedLateBeforeTheEnd ? 627 : 642)
        let recorder = ScheduledBoundaryTiming.Recorder()
        await stall(h, until: observed, recorder: recorder)

        // The old run closed once, cleanly. Its Focus ended where the close
        // was observed, unless its own end (here also the new workday end) came first.
        let focusEnd = min(observed, newEnd)
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        let focuses = old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == focusID }
        #expect(focuses.count == 1 && focuses.first?.endedAt == focusEnd,
                "the Focus ended at \(focuses.map { String(describing: $0.endedAt) })")
        // No entry beyond the idle morning and the Focus: the deleted block was never entered.
        let entered = enteredBlocks(old.snapshot)
        #expect(entered.count == 2 && Set(entered) == Set(old.snapshot.actualIntervals.map(\.executionID)),
                "the old journal has \(entered.count) entered blocks for \(old.snapshot.actualIntervals.map { "\($0.kind)" })")
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == later })
        #expect(!recorder.events.contains { $0.stage == .decided && $0.details.contains("occurrence=\(later.uuidString)") },
                "\(recorder.events.filter { $0.stage == .decided }.map(\.line))")
        #expect(old.snapshot.actualIntervals.allSatisfy { ($0.endedAt ?? .distantFuture) <= focusEnd })

        // The changed plan's run follows: inside the workday it continues the Focus from the close to 10:30.
        #expect(h.runner.leaseForTesting?.day == h.day.storageKey && h.runner.leaseForTesting?.generation == 1)
        let following = try h.runSnapshot()
        if observed < newEnd {
            let current = try #require(M3NativeAskEpisode.current(following))
            #expect(current.kind == .focus && current.startedAt == observed && current.endedAt == nil)
        } else {
            #expect(following.actualIntervals.isEmpty, "\(following.actualIntervals.map { "\($0.kind) \($0.startedAt)" })")
        }

        // Nothing starts after 10:30 today.
        try await h.advance(toMinute: 661)
        if observed < newEnd {
            for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
            #expect(h.runner.phaseForTesting == .waitingForNextDay, "\(h.runner.phaseForTesting)")
        }
        let today = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 1)
        #expect(today.snapshot.actualIntervals.allSatisfy { $0.startedAt >= observed && ($0.endedAt ?? .distantFuture) <= newEnd },
                "\(today.snapshot.actualIntervals.map { "\($0.kind) \($0.startedAt)-\(String(describing: $0.endedAt))" })")
        #expect(!today.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == later })
        #expect(try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                           day: h.day.storageKey, generation: 0).snapshot == old.snapshot)
        #expect(h.windows.opened.isEmpty && h.presenter.visible == nil)
        noWakesLeft(h)
        // (A run opened after today's workday ended waits for tomorrow and follows into it.)
        try await nextDayStarts(h, run: observed < newEnd ? (h.nextDay, 0) : (h.day, 1), todayEnd: newEnd)
        await h.close()
    }
}
#endif
