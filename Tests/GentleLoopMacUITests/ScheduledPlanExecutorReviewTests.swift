#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Second-precise boundaries of the planner app's executor: pausing, resuming,
/// re-segmenting a changed plan, policy switching and closing failures.
@MainActor
@Suite("Planner app executor boundaries", .serialized)
struct ScheduledPlanExecutorReviewTests {
    private func focus(_ start: Int, _ end: Int, id: UUID = UUID(), policy: SelectedDayPlanStartPolicy? = nil) -> SelectedDayPlanBlock {
        .init(id: id, kind: .focus, startMinute: start, endMinute: end, note: "", startPolicyOverride: policy)
    }
    private func rest(_ start: Int, _ end: Int, id: UUID = UUID(), policy: SelectedDayPlanStartPolicy? = nil) -> SelectedDayPlanBlock {
        .init(id: id, kind: .rest, startMinute: start, endMinute: end, note: "", startPolicyOverride: policy)
    }

    // MARK: Pause and resume (finding 5)

    @Test("Pause hands off exactly at the block's end; resume skips the rest of the block and the next block starts on time by its own policy",
          arguments: [false, true])
    func pauseAndResumeAtExactBoundaries(nextAsks: Bool) async throws {
        let h = try ExecutorHarness()
        let paused = UUID(), skipped = UUID(), next = UUID()
        let following = nextAsks ? focus(660, 700, id: next, policy: .askFirst) : rest(660, 670, id: next)
        try await h.setUp([focus(540, 600, id: paused), rest(600, 615), focus(615, 660, id: skipped), following],
                          mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()

        // The paused block still runs one second before its end.
        await h.advance(to: try h.instant(600).addingTimeInterval(-1))
        #expect(h.runner.leaseForTesting != nil, "the run closed before the block's end")
        try await h.advance(toMinute: 600)
        #expect(h.runner.phaseForTesting == .paused)
        let closed = try h.latest()
        #expect(closed.status == .cleanExit)
        let pausedActual = closed.snapshot.actualIntervals.first { $0.plannedOccurrenceID == paused }
        #expect(pausedActual?.endedAt == (try h.instant(600)), "paused Focus ended at \(String(describing: pausedActual?.endedAt))")
        #expect(!closed.snapshot.actualIntervals.contains { $0.kind == .rest })
        #expect(h.windows.opened.isEmpty)

        // Resumed inside the next Focus: the run opens at once, the rest of
        // that block is Idle, and nothing is asked or started for it.
        try await h.advance(toMinute: 620)
        h.store.remindersPause.resumeToday()
        #expect(h.runner.phaseForTesting == .running)
        let resumed = try h.runSnapshot()
        let idle = M3NativeAskEpisode.current(resumed)
        let resumedAt = try h.instant(620)
        #expect(idle?.kind == .idle && idle?.plannedOccurrenceID == nil && idle?.startedAt == resumedAt)
        await h.advance(to: try h.instant(660).addingTimeInterval(-1))
        #expect(h.presenter.visible == nil, "the skipped block was asked")
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .idle)
        #expect(h.windows.opened.isEmpty)
        try await h.advance(toMinute: 660)
        #expect(h.runner.phaseForTesting == .running)
        let run = try h.runSnapshot()
        #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == skipped },
                "the skipped block was recorded: \(run.actualIntervals.filter { $0.plannedOccurrenceID == skipped })")
        if nextAsks {
            // Its own Ask First, on time.
            #expect(h.presenter.visible?.kind == .askToStart)
            #expect(h.runner.pending?.occurrenceID == next)
            #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == next })
            await h.presenter.click(start: true)
            #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == next)
        } else {
            // Auto Start, on time, with its rest screen.
            let started = run.actualIntervals.first { $0.plannedOccurrenceID == next }
            #expect(started?.startedAt == (try h.instant(660)))
            #expect(h.windows.opened.count == 1)
        }
        await h.close()
    }

    // MARK: Per-block policy after an unanswered Ask (finding 2)

    @Test("An unanswered Ask expires normally and the next Auto Start block starts on time with no Ask",
          arguments: [false, true])
    func unansweredAskDoesNotLeakIntoAutoBlock(gap: Bool) async throws {
        let h = try ExecutorHarness()
        let asked = UUID(), auto = UUID()
        let next = gap ? rest(580, 590, id: auto, policy: .automatic) : focus(570, 600, id: auto, policy: .automatic)
        try await h.setUp([focus(540, 570, id: asked), next], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        #expect(h.presenter.visible?.kind == .askToStart)
        #expect(h.runner.pending?.occurrenceID == asked)
        // Never answered, including the 5-minute re-delivery.
        try await h.advance(toMinute: 569)
        #expect(h.runner.pending?.occurrenceID == asked)

        let startsAt = try h.instant(gap ? 580 : 570)
        await h.advance(to: startsAt)
        let run = try h.runSnapshot()
        // The earlier Ask expired normally at its block's end.
        let outcomes = try M3AskFirstOutcomeEvent.all(in: run.actionEvents).map(\.1)
        #expect(outcomes.contains { $0.occurrenceID == asked && $0.kind == .expiredNoResponse },
                "outcomes: \(outcomes.map { ($0.occurrenceID == asked, $0.kind) })")
        #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == asked })
        // The next block runs by its own Auto Start: on time, never asked.
        let started = run.actualIntervals.first { $0.plannedOccurrenceID == auto }
        #expect(started?.startedAt == startsAt, "next block actual: \(String(describing: started))")
        let pendings = run.actionEvents.filter { $0.kind == M3PendingPayload.eventKind }
            .compactMap { $0.payload.flatMap { try? M3NativeWire.decode(M3PendingPayload.self, $0) } }
        #expect(!pendings.contains { $0.occurrenceID == auto }, "the Auto Start block was asked")
        #expect(Set(h.presenter.asks.map(\.id)).count == 1, "asks: \(Set(h.presenter.asks.map(\.id)))")
        #expect(h.runner.pending == nil)
        #expect(h.presenter.visible?.kind != .askToStart)
        if gap { #expect(h.windows.opened.count == 1) }
        await h.close()
    }

    // MARK: Re-segmenting at a Rest's end (finding 1)

    enum RestEndEdit: String, CaseIterable, Sendable { case moved, askAtEnd, restAtEnd }

    @Test("A plan edit during a Rest switches plans at the Rest's exact end: the old plan's next block leaves no actual, claim or rest screen",
          arguments: RestEndEdit.allCases)
    func editDuringRestSwitchesAtRestEnd(edit: RestEndEdit) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        let old = edit == .restAtEnd ? rest(615, 625, id: next) : focus(615, 660, id: next)
        try await h.setUp([focus(540, 600), rest(600, 615, id: restA), old, focus(700, 730)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 605)
        #expect(h.windows.opened.count == 1)
        try h.editPlan { blocks in blocks.map { block in
            guard block.id == next else { return block }
            switch edit {
            case .moved: return self.focus(625, 660, id: next)
            case .askAtEnd: return self.focus(615, 650, id: next, policy: .askFirst)
            case .restAtEnd: return self.rest(615, 630, id: next)
            }
        } }
        try await h.advance(toMinute: 606)
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)

        try await h.advance(toMinute: 615)
        #expect(!h.runner.resegmentPending)
        #expect(h.runner.leaseForTesting?.generation == 1)
        let source = try #require(h.store.scheduledExecutionRepository)
        let first = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                               day: h.day.storageKey, generation: 0)
        #expect(first.status == .cleanExit)
        let endedRest = first.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }
        #expect(endedRest?.endedAt == (try h.instant(615)), "Rest ended at \(String(describing: endedRest?.endedAt))")
        // The old plan's next block left nothing in the old run.
        #expect(!first.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next },
                "old run recorded \(first.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == next })")
        #expect(try !M3NativeAskEpisode.claims(first.snapshot).contains { $0.occurrenceID == next })
        let oldPendings = first.snapshot.actionEvents.filter { $0.kind == M3PendingPayload.eventKind }
            .compactMap { $0.payload.flatMap { try? M3NativeWire.decode(M3PendingPayload.self, $0) } }
        #expect(!oldPendings.contains { $0.occurrenceID == next })

        // The new plan runs from the old Rest's end, by its own policy.
        let run = try h.runSnapshot()
        switch edit {
        case .moved:
            #expect(M3NativeAskEpisode.current(run)?.kind == .idle)
            #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
            try await h.advance(toMinute: 625)
            let started = try h.runSnapshot().actualIntervals.first { $0.plannedOccurrenceID == next }
            #expect(started?.startedAt == (try h.instant(625)))
        case .askAtEnd:
            #expect(h.presenter.visible?.kind == .askToStart)
            #expect(h.runner.pending?.occurrenceID == next)
            #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == next })
            #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        case .restAtEnd:
            let started = run.actualIntervals.first { $0.plannedOccurrenceID == next }
            let restStart = try h.instant(615)
            #expect(started?.kind == .rest && started?.startedAt == restStart)
            #expect(h.windows.opened.count == 2, "rest screens: \(h.windows.opened.count)")
        }
        await h.close()
    }

    // MARK: Heads-up across a re-segment (finding 4)

    @Test("A re-segment keeps an unchanged block's shown heads-up as the only one, and later first-time heads-ups still show")
    func headsUpSurvivesResegment() async throws {
        let h = try ExecutorHarness()
        let soon = UUID(), later = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(620, 660, id: soon), focus(700, 730, id: later)],
                          mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 615)
        let headsUp = try #require(h.presenter.visible)
        #expect(headsUp.kind == .headsUp && h.presenter.headsUps.count == 1)

        // An edit to a later block re-segments at once (the run is Idle).
        try h.editPlan { $0.map { $0.id == later ? self.focus(710, 730, id: later) : $0 } }
        try await h.advance(toMinute: 617)
        #expect(h.runner.leaseForTesting?.generation == 1)
        #expect(h.presenter.headsUps.count == 1, "heads-ups shown: \(h.presenter.headsUps.map(\.id))")
        #expect(h.presenter.visible?.id == headsUp.id, "visible: \(String(describing: h.presenter.visible?.id))")
        #expect(!h.presenter.dismissed.contains(headsUp.id))
        try await h.advance(toMinute: 619)
        #expect(h.presenter.headsUps.count == 1)
        try await h.advance(toMinute: 620)
        #expect(h.presenter.visible == nil)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == soon)

        // The moved block's first heads-up still shows, once.
        try await h.advance(toMinute: 706)
        #expect(h.presenter.headsUps.count == 2)
        #expect(h.presenter.visible?.kind == .headsUp)
        #expect(Set(h.presenter.headsUps.map(\.id)).count == 2)
        await h.close()
    }

    // MARK: A failed store close (finding 6)

    @Test("A store close that fails once stays retryable: no second writer opens until it closes, then the same process continues")
    func failedCloseStaysRetryable() async throws {
        let h = try ExecutorHarness()
        let later = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(700, 730, id: later)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 545)
        let first = try #require(h.runner.leaseForTesting)
        #expect(first.generation == 0)
        first.shutdownFailuresForTesting = 1

        // A future edit re-segments at once: the run exits cleanly, then its store fails to detach.
        try h.editPlan { $0.map { $0.id == later ? self.focus(710, 730, id: later) : $0 } }
        try await h.advance(toMinute: 546)
        #expect(h.runner.leaseForTesting == nil)
        // A retryable state: the status offers Try Again.
        #expect(h.runner.statusSource.status?.recoveryAction == .retry,
                "status after the failed close: \(String(describing: h.runner.statusSource.status))")
        // The old run is still the only writer: its store stays attached and
        // nothing else can open the calendar.
        #expect((try? first.repository.loadSnapshot()) != nil, "the failed run's store was detached")
        let source = try #require(h.store.scheduledExecutionRepository)
        if let reservation = try? h.admission.reserveIsolatedCalendar(source: source) {
            h.admission.releaseCalendar(reservation)
            Issue.record("a second writer could open the calendar while the first had not closed")
        }

        // Retry: the same process closes the old store first, then opens the next run.
        h.runner.statusSource.performRecovery?(.retry)
        #expect(h.runner.phaseForTesting == .running, "phase: \(h.runner.phaseForTesting)")
        let second = try #require(h.runner.leaseForTesting)
        #expect(second !== first && second.generation == 1)
        #expect((try? first.repository.loadSnapshot()) == nil, "the first run's store is still attached")
        try await h.advance(toMinute: 601)
        #expect(h.windows.opened.count == 1)
        await h.close()
    }

    // MARK: Upgrade from the two-process build (finding 3)

    @Test("An earlier build's queued legacy Auto Rest never starts or delivers after the upgrade, even once the screen unlocks")
    func legacyQueuedRestStaysRetired() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .automatic)
        // The earlier build ran its own recurring schedule: an automatic Rest at 11:00.
        let rule = ScheduleRule(id: UUID(), revision: 0, kind: .rest, weekdays: [.thursday],
            localStartTime: LocalTime(hour: 11, minute: 0), duration: 15 * 60, enabled: true,
            startPolicy: .autoStart, gracePeriod: 10 * 60, timeZoneMode: .floatingLocal)
        let old = h.store.configuration
        try await h.store.updateConfiguration(GentleLoopConfiguration(revision: old.revision + 1,
            workdayRules: old.workdayRules, routineCadence: old.routineCadence, scheduleRules: [rule],
            interruptionProtection: old.interruptionProtection, breakExperience: old.breakExperience,
            protectedApplications: old.protectedApplications, workdayCalendar: old.workdayCalendar,
            appearance: old.appearance, iconPalette: old.iconPalette, executionPolicy: old.executionPolicy))
        await h.store.prepareForOrderlyShutdown()

        // The earlier build, with no executor: the screen is locked at 11:00,
        // so its Auto Rest is queued, and it then quits cleanly.
        let presence = LegacyPresenceBox(.away)
        try await h.openStore(presence: presence)
        try await h.advance(toMinute: 661)
        await h.store.synchronizeRuntime()
        let queued = try #require(h.store.sessionState.pendingScheduleOccurrence)
        #expect(queued.occurrence.kind == .rest)
        await h.store.prepareForOrderlyShutdown()

        // The upgraded build: the planner app's executor owns reminders, and
        // the screen is unlocked inside the queued Rest's grace period.
        presence.value = .active
        let notifications = RecordingScheduleNotifications()
        try await h.openStore(presence: presence, notifications: notifications)
        h.makeRunner()
        h.runner.start()
        for minute in [662, 664, 668] {
            try await h.advance(toMinute: minute)
            await h.store.synchronizeRuntime()
            #expect(h.store.sessionState.activeIntent == nil,
                    "legacy engine started \(String(describing: h.store.sessionState.activeIntent))")
            #expect(h.store.sessionState.pendingScheduleOccurrence == nil)
        }
        #expect(!h.store.status().controls.contains(.beginScheduled))
        // Opening the store refreshes legacy notifications once before the
        // executor takes reminders over; that refresh may list a later week's
        // occurrence and is cleared at once. Nothing for today is delivered.
        let batches = notifications.requests, endOfToday = try h.instant(1439)
        #expect(batches.last?.isEmpty ?? true, "legacy notifications left: \(batches)")
        #expect(!batches.joined().contains { $0.deliveryDate <= endOfToday }, "legacy notifications: \(batches)")
        #expect(h.windows.opened.isEmpty)
        await h.close()
    }

    enum OldDayResume: String, CaseIterable, Sendable { case immediate, deferredByLock, failedOpen }

    @Test("A day the two-process build started resumes from its own journal; its selection and request are removed only once that day reopens",
          arguments: OldDayResume.allCases)
    func oldTwoProcessDayMigrates(resume: OldDayResume) async throws {
        let h = try ExecutorHarness()
        // The two-process build had no Settings start policy.
        let restID = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615, id: restID), focus(615, 660)], mode: nil)
        try await h.advance(toMinute: 530)
        await h.store.prepareForOrderlyShutdown()

        // Its scheduled-breaks process, as IsolatedScheduledRestHost (68710a2^)
        // opened and ran a day, then quit in order.
        try await h.advance(toMinute: 545)
        let clock = h.clock
        let joined = try #require(try StorageRootAdmission.join(at: h.root, role: .application))
        let source = try M3DataBootstrap.open(dataRootURL: h.root, now: clock.read().wallTime,
            fallbackTimeZone: h.zone, makeID: UUID.init, admission: joined).repository
        let day = try M3IsolatedLegacyHandover.open(executor: h.admission, source: source,
            at: clock.read(), readClock: { clock.read() })
        _ = try day.owner.beginScheduledCalendar()
        _ = try day.owner.makeScheduledLifecycleSource(reasons: [], interactivity: .confirmed)
        _ = try day.owner.receiveScheduledCalendarBaseline()
        let host = try M3NativeAskProducer.makeScheduledCalendar(repository: day.repository, owner: day.owner,
            clock: { clock.read() }, scheduler: h.scheduler,
            recorder: { .init(claimID: $0.claimID, notification: .permissionNotRequested, companion: .unavailable) })
        try day.owner.prepareExecutionPolicy()
        try ScheduledPlanExecutor.save(.automatic, in: host)
        host.reconcile()
        let journal = try day.repository.loadSnapshot()
        let lineage = try #require(try M3NativeReceiptAuthority.audit(journal)).origin.lineageID
        #expect(M3NativeAskEpisode.current(journal)?.kind == .focus)
        _ = try day.owner.cleanClose()
        host.stop()
        try day.shutdown()
        try source.shutdown()
        try joined.close()
        // Its selection bookmark and the planner's request, written as that build wrote them.
        let selection = h.scope.scheduledRestSelectionURL
        let request = selection.deletingLastPathComponent().appending(path: "scheduled-rest-request.json")
        try JSONEncoder().encode(SelectedDayPlanStartPolicy.automatic).write(to: selection, options: .atomic)
        try JSONEncoder().encode(SelectedDayPlanStartPolicy.automatic).write(to: request, options: .atomic)
        func filesKept() -> Bool {
            FileManager.default.fileExists(atPath: selection.path) && FileManager.default.fileExists(atPath: request.path)
        }

        // The upgraded build. Nothing in Settings was chosen yet, so the
        // resumed day follows the Settings fallback, Ask First.
        try await h.advance(toMinute: 550)
        try await h.openStore()
        let lock = LockableDisplay(locked: false)
        h.makeRunner(display: lock)
        if resume == .deferredByLock {
            lock.lockNow()
            await lock.monitor?.waitForPendingPresenceBoundaries()
        }
        var held: UUID?
        if resume == .failedOpen {
            held = try h.admission.reserveIsolatedCalendar(source: try #require(h.store.scheduledExecutionRepository))
        }
        h.runner.start()
        switch resume {
        case .immediate:
            break
        case .deferredByLock:
            guard case .deferred = h.runner.phaseForTesting else {
                Issue.record("phase \(h.runner.phaseForTesting)"); await h.close(); return
            }
            #expect(filesKept(), "removed while the resume was deferred")
            lock.unlock()
            await lock.monitor?.waitForPendingPresenceBoundaries()
        case .failedOpen:
            guard case .failed = h.runner.phaseForTesting else {
                Issue.record("phase \(h.runner.phaseForTesting)"); await h.close(); return
            }
            #expect(filesKept(), "removed after the resume failed")
            h.admission.releaseCalendar(try #require(held))
            h.runner.statusSource.performRecovery?(.retry)
        }
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.leaseForTesting?.generation == 0)
        let audit = try #require(try M3NativeReceiptAuthority.audit(h.runSnapshot()))
        #expect(audit.origin.lineageID == lineage)
        #expect(!FileManager.default.fileExists(atPath: selection.path))
        #expect(!FileManager.default.fileExists(atPath: request.path))
        try await h.advance(toMinute: 600)
        #expect(h.runner.leaseForTesting?.generation == 0)
        #expect(h.runner.pending?.occurrenceID == restID)
        #expect(h.presenter.visible?.kind == .askToStart)
        await h.close()
    }

    // MARK: A Rest-end handover the old run cannot cross (round 2, finding 1)

    enum HandoverRace: String, CaseIterable, Sendable { case ownerReadsPastEnd, presenceAtEnd, presencePastEnd }
    enum OldNextBlock: String, CaseIterable, Sendable { case focus, rest }

    /// The old run's own clock reads `ahead()` seconds later than the planner's.
    private func skewOwner(_ h: ExecutorHarness, by ahead: @escaping @MainActor () -> TimeInterval) throws {
        let clock = h.clock
        try #require(h.runner.leaseForTesting).owner.holdClockForTesting {
            .init(wallTime: clock.now.addingTimeInterval(ahead()),
                  continuousTime: .init(scopeID: clock.scope, seconds: clock.seconds + ahead()))
        }
    }
    private func skewOwner(_ h: ExecutorHarness, by ahead: TimeInterval) throws { try skewOwner(h, by: { ahead }) }
    @MainActor final class OwnerSkew { var ahead: TimeInterval = 0 }

    @Test("A Rest-end handover holds the old run's own commands, not only its wakes: a read past the end or a presence change there gives the old next block no actual, claim or rest screen",
          arguments: HandoverRace.allCases, OldNextBlock.allCases)
    func handoverHoldsOldRun(race: HandoverRace, kind: OldNextBlock) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        let oldNext = kind == .rest ? rest(615, 625, id: next) : focus(615, 660, id: next)
        try await h.setUp([focus(540, 600), rest(600, 615, id: restA), oldNext, focus(700, 730)], mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        let restEnd = try h.instant(615)
        // The planner's clock is still inside the Rest when the change is applied.
        let editAt = race == .ownerReadsPastEnd ? restEnd.addingTimeInterval(-2) : try h.instant(605)
        let skew = OwnerSkew()
        if race == .ownerReadsPastEnd {
            // The old run's own clock, which the proof it qualifies with also
            // reads, is held here: still in step with the planner's (so its own
            // wakes stay on time), and a reconcile re-qualifies the proof on it.
            await h.advance(to: restEnd.addingTimeInterval(-10))
            try skewOwner(h, by: { skew.ahead })
            h.runner.producer?.reconcile()
        }
        await h.advance(to: editAt)
        #expect(h.windows.opened.count == 1)
        // From the change on, the old run's reads (and its proof's) are past the Rest's end.
        if race == .ownerReadsPastEnd { skew.ahead = 3 }
        // The old plan's next block moves later: from 615 the changed plan is Idle until 630.
        try h.editPlan { $0.map { block in
            guard block.id == next else { return block }
            return kind == .rest ? self.rest(630, 640, id: next) : self.focus(630, 660, id: next)
        } }
        await h.advance(to: editAt.addingTimeInterval(1))
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)

        switch race {
        case .ownerReadsPastEnd:
            break
        case .presenceAtEnd:
            // The screen locks and unlocks exactly at the Rest's end, before the planner's wake there.
            await h.advance(to: restEnd.addingTimeInterval(-1))
            h.clock.seconds += 1
            h.clock.now = restEnd
        case .presencePastEnd:
            // Still inside the Rest for the planner, already past its end for the old run.
            await h.advance(to: restEnd.addingTimeInterval(-2))
            try skewOwner(h, by: 3)
        }
        if race != .ownerReadsPastEnd {
            display.lockNow()
            await display.monitor?.waitForPendingPresenceBoundaries()
            display.unlock()
            await display.monitor?.waitForPendingPresenceBoundaries()
        }
        try await h.advance(toMinute: 616)

        #expect(!h.runner.resegmentPending)
        #expect(h.runner.leaseForTesting?.generation == 1)
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        // The old run acted on nothing at or after the Rest's end.
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next },
                "old run recorded \(old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == next })")
        #expect(try !M3NativeAskEpisode.claims(old.snapshot).contains { $0.occurrenceID == next })
        let oldPendings = old.snapshot.actionEvents.filter { $0.kind == M3PendingPayload.eventKind }
            .compactMap { $0.payload.flatMap { try? M3NativeWire.decode(M3PendingPayload.self, $0) } }
        #expect(!oldPendings.contains { $0.occurrenceID == next })
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened,
                "rest screens: \(h.windows.opened.count)")
        if race == .presencePastEnd {
            // Presence reached the old run only past its end. Leaving is still
            // recorded (the Rest ends at the lock, then Away); the return is not,
            // so the run could not record a clean exit and was closed as stopped
            // when the next run opened.
            #expect(old.status == .abandoned, "old run: \(old.status)")
            let lockedAt = restEnd.addingTimeInterval(-2)
            #expect(old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt == lockedAt)
            #expect(old.snapshot.actualIntervals.contains { $0.kind == .away && $0.startedAt == lockedAt })
        } else {
            #expect(old.status == .cleanExit, "old run: \(old.status)")
            let endedRest = old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }
            #expect(endedRest?.endedAt == restEnd, "Rest ended at \(String(describing: endedRest?.endedAt))")
        }
        // The changed plan runs from the Rest's end: Idle, then the moved block on time.
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .idle)
        try await h.advance(toMinute: 630)
        let moved = try h.runSnapshot().actualIntervals.first { $0.plannedOccurrenceID == next }
        let movedStart = try h.instant(630)
        #expect(moved?.kind == (kind == .rest ? .rest : .focus) && moved?.startedAt == movedStart)
        #expect(h.windows.opened.count == (kind == .rest ? 2 : 1))
        await h.close()
    }

    // MARK: A skipped block across a lock (round 2, finding 2)

    @Test("A block skipped on resume stays skipped across a lock and unlock: Away is recorded, the block is never entered, replay agrees, and the next block starts by its own policy",
          arguments: [false, true])
    func skippedBlockSurvivesLock(skippedRest: Bool) async throws {
        let h = try ExecutorHarness()
        let skipped = UUID(), next = UUID()
        let blocks = skippedRest
            ? [focus(540, 600), rest(600, 640, id: skipped), focus(640, 700, id: next)]
            : [focus(540, 600), rest(600, 615), focus(615, 660, id: skipped), focus(660, 700, id: next, policy: .askFirst)]
        let resumeAt = skippedRest ? 610 : 620, end = skippedRest ? 640 : 660
        try await h.setUp(blocks, mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 600)
        #expect(h.runner.phaseForTesting == .paused)

        // Resumed inside the block: its remaining time is Idle.
        try await h.advance(toMinute: resumeAt)
        h.store.remindersPause.resumeToday()
        #expect(h.runner.phaseForTesting == .running)
        // Locked, then unlocked, before the skipped block ends.
        try await h.advance(toMinute: resumeAt + 5)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: resumeAt + 10)
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        await h.advance(to: try h.instant(end).addingTimeInterval(-1))

        var run = try h.runSnapshot()
        #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == skipped },
                "the skipped block was entered: \(run.actualIntervals.filter { $0.plannedOccurrenceID == skipped })")
        let current = M3NativeAskEpisode.current(run)
        let unlockedAt = try h.instant(resumeAt + 10)
        #expect(current?.kind == .idle && current?.plannedOccurrenceID == nil && current?.startedAt == unlockedAt,
                "current: \(String(describing: current))")
        let away = run.actualIntervals.filter { $0.kind == .away }
        let lockedAt = try h.instant(resumeAt + 5)
        #expect(away.count == 1 && away.first?.startedAt == lockedAt && away.first?.endedAt == unlockedAt,
                "away: \(away)")
        #expect(h.windows.opened.isEmpty)
        #expect(h.presenter.visible == nil)
        // Replaying the run's journal reaches the same records; its startup
        // commands mark the skip as holding for the run.
        #expect(try M3NativeReceiptAuthority.audit(run)?.context.startupSkippedOccurrenceID == skipped)

        // The next block starts on time by its own policy.
        try await h.advance(toMinute: end)
        run = try h.runSnapshot()
        #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == skipped })
        if skippedRest {
            let started = run.actualIntervals.first { $0.plannedOccurrenceID == next }
            let startsAt = try h.instant(640)
            #expect(started?.kind == .focus && started?.startedAt == startsAt)
        } else {
            #expect(h.presenter.visible?.kind == .askToStart)
            #expect(h.runner.pending?.occurrenceID == next)
            #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == next })
        }
        await h.close()
    }

    // MARK: A failed detach at a Rest-end handover (round 2, finding 3)

    @Test("A store that fails to detach at a Rest-end handover keeps the handover: Retry enters the next block, still within its window, by its own policy exactly once",
          arguments: [SelectedDayPlanStartPolicy.automatic, .askFirst])
    func failedDetachKeepsHandover(policy: SelectedDayPlanStartPolicy) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615, id: restA), focus(615, 660, id: next), focus(700, 730)],
                          mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 605)
        let first = try #require(h.runner.leaseForTesting)
        // The next block becomes an adjacent Rest with its own start policy.
        try h.editPlan { $0.map { $0.id == next ? self.rest(615, 630, id: next, policy: policy) : $0 } }
        try await h.advance(toMinute: 606)
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting === first)
        first.shutdownFailuresForTesting = 1

        // The old run records its clean exit at the Rest's end; its store does not detach.
        try await h.advance(toMinute: 615)
        #expect(h.runner.leaseForTesting == nil)
        #expect(h.runner.statusSource.status?.recoveryAction == .retry,
                "status: \(String(describing: h.runner.statusSource.status))")
        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit)
        #expect(old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }?.endedAt == (try h.instant(615)))

        // Retry inside the next Rest's window: it is entered by its own policy.
        try await h.advance(toMinute: 617)
        h.runner.statusSource.performRecovery?(.retry)
        #expect(h.runner.phaseForTesting == .running, "phase: \(h.runner.phaseForTesting)")
        #expect(h.runner.leaseForTesting?.generation == 1)
        var run = try h.runSnapshot()
        if policy == .automatic {
            let entered = run.actualIntervals.filter { $0.plannedOccurrenceID == next }
            #expect(entered.count == 1 && entered.first?.kind == .rest, "next: \(entered)")
            #expect(h.windows.opened.count == 2, "rest screens: \(h.windows.opened.count)")
        } else {
            #expect(h.presenter.visible?.kind == .askToStart)
            #expect(h.runner.pending?.occurrenceID == next)
            #expect(!run.actualIntervals.contains { $0.plannedOccurrenceID == next })
            #expect(h.windows.opened.count == 1)
        }
        // Exactly once: nothing enters it again before its end.
        try await h.advance(toMinute: 629)
        run = try h.runSnapshot()
        if policy == .automatic {
            #expect(run.actualIntervals.filter { $0.plannedOccurrenceID == next }.count == 1)
            #expect(h.windows.opened.count == 2)
        } else {
            #expect(Set(h.presenter.asks.map(\.id)).count == 1, "asks: \(Set(h.presenter.asks.map(\.id)))")
            #expect(h.windows.opened.count == 1)
        }
        await h.close()
    }

    // MARK: Try Again during store maintenance (round 2, finding 4)

    @Test("While Clear History holds the calendar, Try Again only retries the failed detach; no run opens until maintenance ends")
    func retryDuringMaintenanceOpensNothing() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 545)
        let first = try #require(h.runner.leaseForTesting)
        first.shutdownFailuresForTesting = 2

        // Clear History suspends the executor: the run closes, but its store does not detach.
        h.runner.suspendForStoreMaintenance()
        #expect(h.runner.leaseForTesting == nil)
        #expect(h.runner.closingLeaseForTesting === first)
        #expect(h.runner.statusSource.status?.recoveryAction == .retry,
                "status: \(String(describing: h.runner.statusSource.status))")

        // Try Again while maintenance is still under way: the detach succeeds, nothing opens.
        h.runner.statusSource.performRecovery?(.retry)
        #expect(h.runner.closingLeaseForTesting == nil)
        #expect(h.runner.leaseForTesting == nil, "a run opened during maintenance")
        #expect(h.runner.phaseForTesting == .suspended, "phase: \(h.runner.phaseForTesting)")
        h.runner.calendarMayHaveChanged()
        try await h.advance(toMinute: 550)
        #expect(h.runner.leaseForTesting == nil, "a run opened during maintenance")
        // Maintenance holds the calendar alone.
        let source = try #require(h.store.scheduledExecutionRepository)
        let reservation = try h.admission.reserveIsolatedCalendar(source: source)
        h.admission.releaseCalendar(reservation)

        // Maintenance finished: the day's run opens again.
        h.runner.resumeAfterStoreMaintenance()
        #expect(h.runner.phaseForTesting == .running, "phase: \(h.runner.phaseForTesting)")
        #expect(h.runner.leaseForTesting != nil)
        await h.close()
    }

    // MARK: Cross-day migration (round 2, finding 5)

    @Test("Once the previous workday has ended, the two-process build's selection and request stay until today's run opens, also while the screen is locked")
    func crossDayMigrationWaitsForTodaysRun() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 1000)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 1021)
        for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
        #expect(h.runner.phaseForTesting == .waitingForNextDay)
        h.runner.shutdown()
        await h.store.prepareForOrderlyShutdown()
        // The selection bookmark and the planner's request, as the two-process build wrote them.
        let selection = h.scope.scheduledRestSelectionURL
        let request = selection.deletingLastPathComponent().appending(path: "scheduled-rest-request.json")
        try JSONEncoder().encode(SelectedDayPlanStartPolicy.automatic).write(to: selection, options: .atomic)
        try JSONEncoder().encode(SelectedDayPlanStartPolicy.automatic).write(to: request, options: .atomic)
        func filesKept() -> Bool {
            FileManager.default.fileExists(atPath: selection.path) && FileManager.default.fileExists(atPath: request.path)
        }

        // The next morning, inside its workday, the app opens while the screen is locked.
        try await h.advance(toMinute: 550, on: h.nextDay)
        try await h.openStore()
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        h.runner.start()
        #expect(h.runner.leaseForTesting == nil)
        #expect(h.runner.phaseForTesting == .waitingForNextDay, "phase: \(h.runner.phaseForTesting)")
        #expect(filesKept(), "removed before today's run opened")

        // Unlocked: today's run takes over, then the files go.
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        for _ in 0..<50 where h.runner.phaseForTesting != .running { await Task.yield() }
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.leaseForTesting?.day == h.nextDay.storageKey)
        #expect(!FileManager.default.fileExists(atPath: selection.path))
        #expect(!FileManager.default.fileExists(atPath: request.path))
        await h.close()
    }

    // MARK: A pause at a Rest-end handover (round 3)

    enum PauseRace: String, CaseIterable, Sendable { case atEnd, ownerPastEnd }

    @Test("A pause that begins at a handed-off Rest's end closes the old run exactly there: the Rest ends at its end, the run exits cleanly, and the old next block is never entered",
          arguments: PauseRace.allCases)
    func pauseAtHandoverEnd(race: PauseRace) async throws {
        let h = try ExecutorHarness()
        let restA = UUID(), next = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615, id: restA), focus(615, 660, id: next), focus(700, 730)],
                          mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        let restEnd = try h.instant(615)
        try await h.advance(toMinute: 605)
        #expect(h.windows.opened.count == 1)
        // The old plan's next block moves later: the run is handed off at the Rest's end.
        try h.editPlan { $0.map { $0.id == next ? self.focus(630, 660, id: next) : $0 } }
        await h.advance(to: try h.instant(605).addingTimeInterval(1))
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)

        switch race {
        case .atEnd:
            // Reminders pause exactly at the Rest's end, before the planner's wake there.
            await h.advance(to: restEnd.addingTimeInterval(-1))
            h.clock.seconds += 1
            h.clock.now = restEnd
        case .ownerPastEnd:
            // The old run's own clock, and its proof's, read past the end while
            // the planner's is still inside the Rest.
            await h.advance(to: restEnd.addingTimeInterval(-10))
            let skew = OwnerSkew()
            try skewOwner(h, by: { skew.ahead })
            h.runner.producer?.reconcile()
            await h.advance(to: restEnd.addingTimeInterval(-2))
            skew.ahead = 3
        }
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 616)
        #expect(h.runner.phaseForTesting == .paused)
        #expect(h.runner.leaseForTesting == nil)

        let source = try #require(h.store.scheduledExecutionRepository)
        let old = try M3IsolatedLegacyHandover.runForTesting(executor: h.admission, source: source,
                                                             day: h.day.storageKey, generation: 0)
        #expect(old.status == .cleanExit, "old run: \(old.status)")
        let endedRest = old.snapshot.actualIntervals.first { $0.plannedOccurrenceID == restA }
        #expect(endedRest?.endedAt == restEnd, "Rest ended at \(String(describing: endedRest?.endedAt))")
        #expect(!old.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == next },
                "old run recorded \(old.snapshot.actualIntervals.filter { $0.plannedOccurrenceID == next })")
        #expect(try !M3NativeAskEpisode.claims(old.snapshot).contains { $0.occurrenceID == next })
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened,
                "rest screens: \(h.windows.opened.count)")
        await h.close()
    }
}

final class LegacyPresenceBox: @unchecked Sendable {
    var value: IntentDeadlinePresence
    init(_ value: IntentDeadlinePresence) { self.value = value }
}

final class RecordingScheduleNotifications: ScheduleNotificationScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[ScheduleNotificationRequest]] = []
    var requests: [[ScheduleNotificationRequest]] { lock.withLock { recorded } }
    func replacePending(with requests: [ScheduleNotificationRequest], now: Date) async throws {
        lock.withLock { recorded.append(requests) }
    }
}

/// A display whose lock the test controls, through the monitor's own notifications.
@MainActor final class LockableDisplay {
    let workspace = NotificationCenter(), distributed = NotificationCenter(), system = NotificationCenter()
    private final class State: @unchecked Sendable { var locked: Bool; init(_ locked: Bool) { self.locked = locked } }
    private let state: State
    var monitor: SystemDeadlinePresenceMonitor?
    init(locked: Bool) { state = State(locked) }
    var query: () -> Bool? { { [state] in state.locked } }
    func lockNow() { state.locked = true; distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil) }
    func unlock() { state.locked = false; distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil) }
}

extension ExecutorHarness {
    /// Opens the store as a build that delivered its own reminders saw it.
    func openStore(presence: LegacyPresenceBox, notifications: (any ScheduleNotificationScheduling)? = nil) async throws {
        let clock = self.clock
        store = try AppBootstrap.make(configuration: .live, liveClock: { clock.read() },
            liveTimeZone: zone, liveDataStoreURL: root,
            liveDeadlinePresence: { presence.value },
            liveScheduleNotificationScheduler: notifications,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(),
            liveIconPreference: .volatile(),
            liveRemindersPause: .volatile(now: { clock.read().wallTime }),
            makeID: UUID.init).store
        await store.synchronizeRuntime()
    }

    func makeRunner(display: LockableDisplay) {
        let monitor = SystemDeadlinePresenceMonitor(workspaceCenter: display.workspace,
            distributedCenter: display.distributed, systemCenter: display.system,
            queryScreenLockState: display.query, readClock: { [clock] in clock.read() })
        display.monitor = monitor
        let windows = self.windows
        runner = ScheduledPlanExecutor(store: store, scope: scope, executor: admission, clock: { [clock] in clock.read() },
            presence: monitor, scheduler: scheduler, presenter: presenter,
            makeScreen: { M3ScheduledRestScreen(producer: $0, timeZone: $1, displaySelection: $2, windows: windows) })
    }
}
#endif
