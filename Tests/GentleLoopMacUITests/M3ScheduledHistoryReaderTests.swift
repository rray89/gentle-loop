#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Temporary scheduled-breaks calendars only: every run is created by the
/// real handover in a fresh launch-check scope under /private/tmp.
@Suite("Scheduled-breaks history reader", .serialized) @MainActor
struct M3ScheduledHistoryReaderTests {
    // MARK: - Fixture helpers

    private func writeLegacy(_ f: NativeSessionFixture) throws {
        let clock = f.clock.read()
        let state = SessionState(activeIntent: nil, automation: .running, completedIntents: [],
            routineCompletedFocusCount: 0, commandResultsByID: [UUID(): .applied])
        let session = SessionSnapshot(state: state, lastDurableObservation: clock, greatestTrustedWallTime: clock.wallTime,
            processLifecycle: .orderlyShutdown, timeZoneIdentifier: f.zone.identifier)
        try M3SessionSnapshotStore(repository: f.repository).save(session)
        let config = try #require(try M3GentleLoopConfigurationStore(repository: f.repository).load())
        try M3OnboardingProgressStore(repository: f.repository).save(.completed(configuration: config, launchAtLoginEnabled: false))
    }

    private func open(_ f: NativeSessionFixture) throws -> M3IsolatedLegacyHandover {
        try .open(executor: f.admission, source: f.repository, at: f.clock.read(), readClock: { f.clock.read() })
    }

    private func advance(_ f: NativeSessionFixture, _ seconds: TimeInterval) {
        f.clock.now = f.clock.now.addingTimeInterval(seconds)
        f.clock.seconds += seconds
    }

    /// A future-block edit of the next day, so the day's next open starts a new run.
    private func edit(_ f: NativeSessionFixture, startMinute: Int) throws {
        let plans = f.planService()
        let revision = try plans.load(for: f.second).revision
        _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: startMinute, endMinute: startMinute + 30, note: "edit")],
            for: f.second, expectedRevision: revision, within: plans.workday(for: f.second))
    }

    /// `executing`: the first day's run the executor would be carrying on; no executor runs here.
    private func reader(_ f: NativeSessionFixture, cutoff: Date? = nil, executing: Bool = false) throws -> M3ScheduledHistoryReader {
        let run = M3IsolatedLegacyHandover.RunName(key: f.first.storageKey, generation: 0)
        return M3ScheduledHistoryReader(calendarDirectory: f.admission.calendarDirectory,
            calendar: try #require(f.repository.rootAdmission?.stamp), historyCutoff: { cutoff },
            executingRun: { executing ? .init(run: run, endsBy: nil) : nil })
    }

    private func workday(_ f: NativeSessionFixture) throws -> M3WorkdaySnapshot {
        let start = try SelectedDayPlanTime.instant(on: f.first, minute: 0, in: f.zone)
        return .init(ruleID: UUID(), ruleRevision: 0, localDayKey: f.first.storageKey, startsAt: start,
                     endsAt: f.midnight, timeZoneIdentifier: f.zone.identifier)
    }

    private func at(_ f: NativeSessionFixture, _ minute: Int) throws -> Date {
        try SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone)
    }

    private func interval(_ f: NativeSessionFixture, _ kind: M3ActualKind, _ from: Int, _ to: Int,
                          id: UUID = UUID(), workday: M3WorkdaySnapshot) throws -> M3ActualInterval {
        .init(executionID: id, kind: kind, startedAt: try at(f, from), endedAt: try at(f, to),
              plannedOccurrenceID: nil, reasonCode: "test", workdaySnapshot: workday)
    }

    /// Creates `count` unstarted runs of the first day, each after a calendar edit.
    private func makeRuns(_ f: NativeSessionFixture, count: Int) throws {
        for generation in 0..<count {
            if generation > 0 { try edit(f, startMinute: 60 * generation) }
            advance(f, 60)
            let run = try open(f)
            #expect(run.generation == generation)
            try run.shutdown()
        }
    }

    /// Test-only: replaces a closed run's recorded intervals in its own temporary store.
    private func record(_ f: NativeSessionFixture, suffix: String, _ intervals: [M3ActualInterval]) throws {
        let root = f.admission.calendarDirectory.appending(path: "native-day-" + suffix)
        let admission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        defer { try? admission.close() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: root.appending(path: M3DataBootstrap.storeFilename), admission: admission)
        defer { try? repository.shutdown() }
        let s = try repository.loadSnapshot()
        try repository.install(.init(plannedOccurrences: s.plannedOccurrences, actualIntervals: intervals,
            runtime: s.runtime, quarantine: s.quarantine, planDocuments: s.planDocuments,
            reminderDocuments: s.reminderDocuments, actionReceipts: s.actionReceipts,
            lifecycleIntervals: s.lifecycleIntervals, actionEvents: s.actionEvents,
            deviceIdentities: s.deviceIdentities, retentionState: s.retentionState, planProposals: s.planProposals))
    }

    private func names(_ f: NativeSessionFixture) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: f.admission.calendarDirectory.path).sorted()
    }

    // MARK: - Reader

    @Test("All runs of a day are read in order, and a later run never re-counts time an earlier run recorded")
    func generations() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        try makeRuns(f, count: 3)
        let w = try workday(f)
        let shared = UUID()
        try record(f, suffix: f.first.storageKey, [
            try interval(f, .focus, 540, 600, workday: w),
            try interval(f, .rest, 600, 610, id: shared, workday: w),
        ])
        // The second run's first interval overlaps the first run's Rest, and
        // the third run repeats that Rest's record.
        try record(f, suffix: f.first.storageKey + ".g1", [
            try interval(f, .unavailable, 605, 630, workday: w),
            try interval(f, .away, 630, 660, workday: w),
        ])
        try record(f, suffix: f.first.storageKey + ".g2", [
            try interval(f, .rest, 600, 610, id: shared, workday: w),
            try interval(f, .idle, 660, 700, workday: w),
        ])
        let day = try #require(try reader(f).day(f.first.storageKey, observedAt: f.clock.now))
        #expect(day.intervals.map(\.kind) == [.focus, .rest, .unavailable, .away, .idle])
        #expect(day.intervals.map(\.generation) == [0, 0, 1, 1, 2])
        #expect(day.intervals.first { $0.kind == .unavailable }?.start == (try at(f, 610)))
        for pair in zip(day.intervals, day.intervals.dropFirst()) { #expect(pair.0.end <= pair.1.start) }
        #expect(day.duration(of: .focus) == 3600)
        #expect(day.duration(of: .rest) == 600)
        #expect(day.duration(of: .unavailable) == 20 * 60)
        #expect(day.duration(of: .away) == 1800)
        #expect(day.duration(of: .idle) == 40 * 60)
        #expect(day.trackedDuration == (try at(f, 700)).timeIntervalSince(try at(f, 540)))
        #expect(day.workdayStart == w.startsAt && day.workdayEnd == w.endsAt)
        #expect(!day.isIncomplete)
        // A day without runs has no scheduled record.
        #expect(try reader(f).day(f.second.storageKey, observedAt: f.clock.now) == nil)
    }

    @Test("A run that is still running is read without blocking it: its open interval reaches now and it keeps writing")
    func runningGeneration() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let run = try open(f)
        let started = try run.owner.beginOrRecover()
        let begunAt = f.clock.now
        advance(f, 120)
        let reader = try reader(f, executing: true)
        let storeBytes = try Data(contentsOf: run.repository.storeURL)
        let live = try #require(reader.day(f.first.storageKey, observedAt: f.clock.now))
        #expect(live.intervals.count == started.snapshot.actualIntervals.count)
        let open = try #require(live.intervals.last)
        #expect(open.isOpen && open.start == begunAt && open.end == f.clock.now)
        #expect(live.trackedDuration == 120)
        // Reading changed nothing, and the run's own writer still records.
        #expect(try Data(contentsOf: run.repository.storeURL) == storeBytes)
        #expect(reader.storeReadsForTesting == 1)
        _ = reader.day(f.first.storageKey, observedAt: f.clock.now)
        #expect(reader.storeReadsForTesting == 1, "An unchanged store is not reopened")
        advance(f, 60)
        let ended = try run.owner.cleanClose()
        #expect(ended.snapshot.actualIntervals.allSatisfy { $0.endedAt != nil })
        let closed = try #require(reader.day(f.first.storageKey, observedAt: f.clock.now.addingTimeInterval(600)))
        #expect(reader.storeReadsForTesting == 2, "A store its writer changed is read again")
        #expect(closed.intervals.allSatisfy { !$0.isOpen } && closed.trackedDuration == 180)
        try run.shutdown()
    }

    @Test("A stopped run's never-ended interval is left out and the day is marked incomplete")
    func stoppedRun() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        let run = try open(f)
        _ = try run.owner.beginOrRecover()
        try run.shutdown()
        advance(f, 300)
        try M3IsolatedLegacyHandover.abandon(executor: f.admission, source: f.repository,
                                             day: f.first.storageKey, generation: 0, at: f.clock.now)
        let day = try #require(try reader(f).day(f.first.storageKey, observedAt: f.clock.now))
        #expect(!day.hasRecords && day.omittedOpenIntervalCount == 1 && day.isIncomplete)
    }

    @Test("Retired and retiring runs are invisible, and Clear History's cutoff hides records not yet retired")
    func retirement() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        defer { M3IsolatedLegacyHandover.retiredRemovalFailureForTesting = nil }
        try writeLegacy(f)
        // Two runs that each record and exit cleanly, as Clear History requires.
        for generation in 0...1 {
            if generation > 0 { try edit(f, startMinute: 60) }
            advance(f, 60)
            let run = try open(f)
            _ = try run.owner.beginOrRecover()
            advance(f, 30)
            _ = try run.owner.cleanClose()
            try run.shutdown()
        }
        let key = f.first.storageKey
        let both = try #require(try reader(f).day(key, observedAt: f.clock.now))
        #expect(Set(both.intervals.map(\.generation)) == [0, 1] && both.trackedDuration == 60)
        // Clear History's persisted cutoff, before its retirement has run.
        #expect(try reader(f, cutoff: f.midnight).day(key, observedAt: f.clock.now)?.hasRecords == false)
        // A cutoff that cannot be read shows nothing rather than cleared history.
        let failing = M3ScheduledHistoryReader(calendarDirectory: f.admission.calendarDirectory,
            calendar: f.repository.rootAdmission?.stamp, historyCutoff: { throw M3DataRepositoryError.storeUnavailable },
            executingRun: { nil })
        #expect(failing.days([key], observedAt: f.clock.now).isEmpty)

        // A run whose link moved inside it is being retired.
        let parent = f.admission.calendarDirectory
        try FileManager.default.moveItem(at: parent.appending(path: "native-link-" + key + ".g1.json"),
            to: parent.appending(path: "native-day-" + key + ".g1/retiring-history-link.json"))
        let retiring = try #require(try reader(f).day(key, observedAt: f.clock.now))
        #expect(Set(retiring.intervals.map(\.generation)) == [0] && !retiring.isIncomplete)
        try FileManager.default.moveItem(at: parent.appending(path: "native-day-" + key + ".g1/retiring-history-link.json"),
            to: parent.appending(path: "native-link-" + key + ".g1.json"))

        // Retired runs whose files could not yet be removed stay on disk as retired-history-*.
        M3IsolatedLegacyHandover.retiredRemovalFailureForTesting = { _ in throw M3DataRepositoryError.storeUnavailable }
        let scope = try f.admission.isolatedCalendarScope(for: f.repository)
        let stamp = try #require(f.repository.rootAdmission?.stamp)
        #expect(throws: M3IsolatedLegacyHandover.RetiredHistoryResidue.self) {
            _ = try M3IsolatedLegacyHandover.retireHistory(in: parent, source: stamp, executorScope: scope, cutoff: f.midnight)
        }
        #expect(try names(f).filter { $0.hasPrefix("retired-history-") }.count == 2)
        #expect(try reader(f).day(key, observedAt: f.clock.now) == nil)
        #expect(try reader(f).recordedDayKeys().isEmpty)
    }

    @Test("Runs linked from another calendar are not read")
    func otherCalendar() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        try makeRuns(f, count: 1)
        let w = try workday(f)
        try record(f, suffix: f.first.storageKey, [try interval(f, .focus, 540, 600, workday: w)])
        // Any other root's identity: here, the run's own store.
        let peer = try #require(try StorageRootAdmission.join(
            at: f.admission.calendarDirectory.appending(path: "native-day-" + f.first.storageKey), role: .command))
        let foreign = peer.stamp
        try peer.close()
        #expect(foreign.rootID != f.repository.rootAdmission?.stamp.rootID)
        let other = M3ScheduledHistoryReader(calendarDirectory: f.admission.calendarDirectory,
            calendar: foreign, historyCutoff: { nil }, executingRun: { nil })
        let day = try #require(other.day(f.first.storageKey, observedAt: f.clock.now))
        #expect(!day.hasRecords && day.unreadableRunCount == 1)
    }

    // MARK: - Runs the planner's executor recorded

    private func block(_ kind: SelectedDayPlanBlockKind, _ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: kind, startMinute: start, endMinute: end, note: "")
    }

    /// As the app store makes it: the run the executor is carrying on comes from the executor.
    private func reader(_ h: ExecutorHarness, cutoff: Date? = nil) throws -> M3ScheduledHistoryReader {
        M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(h.store.scheduledExecutionRepository?.rootAdmission?.stamp), historyCutoff: { cutoff },
            executingRun: { h.runner?.executingRun })
    }

    /// As the app store makes it, with the time reminders were paused.
    private func pausingReader(_ h: ExecutorHarness, cutoff: Date? = nil) throws -> M3ScheduledHistoryReader {
        M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(h.store.scheduledExecutionRepository?.rootAdmission?.stamp), historyCutoff: { cutoff },
            executingRun: { h.runner?.executingRun },
            pauses: { h.store.remindersPause.log.intervals(observedAt: $0) })
    }

    @Test("Paused time is Idle with its reason, Away while locked; what the runs recorded around it stays",
          arguments: [false, true])
    func pausedTimeIsIdle(planChanges: Bool) async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660), block(.rest, 700, 710)],
                          mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 620)
        // Not resumed yet: the paused time is already shown.
        let paused = try #require(try pausingReader(h).day(h.day.storageKey, observedAt: h.clock.now))
        #expect(paused.duration(of: .focus) == 60 * 60 && paused.remindersPausedDuration == 20 * 60)
        #expect(paused.intervals.last?.isOpen == true && !paused.isIncomplete)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 630)
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()
        if planChanges {
            // The next run is a new one, which records nothing of the pause.
            try h.editPlan { $0.map { $0.startMinute == 700 ? .init(id: $0.id, kind: .rest, startMinute: 700, endMinute: 715,
                                                                    note: "", startPolicyOverride: nil) : $0 } }
        }
        try await h.advance(toMinute: 640)
        h.store.remindersPause.resumeToday()
        try await h.advance(toMinute: 650)

        let day = try #require(try pausingReader(h).day(h.day.storageKey, observedAt: h.clock.now))
        let shown = "\(day.intervals.map { ($0.kind, $0.start, $0.end, $0.remindersPaused) })"
        #expect(day.duration(of: .focus) == 60 * 60, "\(shown)")
        #expect(day.remindersPausedDuration == 30 * 60, "\(shown)")
        #expect(day.duration(of: .away) == 10 * 60, "\(shown)")
        #expect(day.duration(of: .unavailable) == 0 && day.duration(of: .unknown) == 0, "\(shown)")
        // The rest of the block Resume skipped is ordinary Idle.
        #expect(day.duration(of: .idle) == 40 * 60, "\(shown)")
        #expect(day.trackedDuration == 110 * 60, "\(shown)")
        // Clear History hides what ended before its cutoff.
        let cleared = try pausingReader(h, cutoff: try h.instant(640)).day(h.day.storageKey, observedAt: h.clock.now)
        #expect(cleared?.remindersPausedDuration == 0)
        await h.close()
    }

    @Test("Quitting during a pause is Unavailable until the app is open again; the day needs no resume to be shown")
    func quitWhilePaused() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 600, 660)], mode: .automatic)
        // Paused before the workday starts at 540: no run records the day.
        try await h.advance(toMinute: 530)
        h.store.remindersPause.pauseToday()
        h.makeRunner()
        h.runner.start()
        #expect(h.runner.phaseForTesting == .paused)
        try await h.advance(toMinute: 560)
        h.runner.shutdown()
        try await h.advance(toMinute: 580)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 610)
        let day = try #require(try pausingReader(h).day(h.day.storageKey, observedAt: h.clock.now))
        #expect(day.intervals.map(\.kind) == [.idle, .unavailable, .idle])
        #expect(day.remindersPausedDuration == 50 * 60 && day.duration(of: .unavailable) == 20 * 60)
        #expect(day.workdayStart == (try h.instant(540)))
        // Reset Gentle Loop removes the record with the pause.
        h.store.remindersPause.resetToDefault()
        #expect(h.store.remindersPause.log.entries.isEmpty)
        await h.close()
    }

    /// Test-only: the app is force-quit. Its run records no exit; the run's
    /// store is detached, which drops its owner lock, and nothing of the old
    /// executor acts again.
    private func forceQuit(_ h: ExecutorHarness) throws {
        for handle in h.scheduler.handles { handle.cancel() }
        try #require(h.runner.leaseForTesting).shutdown()
    }

    /// Focus from 540, paused today at 550, force-quit at 560, reopened at 570
    /// still paused; the clock is then at 700.
    private func forceQuitWhilePausedAndReopen(_ h: ExecutorHarness) async throws {
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 560)
        try forceQuit(h)
        try await h.advance(toMinute: 570)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 700)
    }

    @Test("After a force-quit and a same-day reopen while paused, the old run's open Focus is not counted up to now")
    func forceQuitThenPausedReopen() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        // Paused today: the Focus in progress would run to its end at 600.
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 555)
        // While the app has the run open, its Focus is shown up to now.
        let open = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        #expect(open.duration(of: .focus) == 15 * 60 && open.intervals.last?.isOpen == true && !open.isIncomplete)
        try await h.advance(toMinute: 560)
        try forceQuit(h)
        // Reopened the same day, still paused: nothing takes the old run over.
        try await h.advance(toMinute: 570)
        h.makeRunner()
        h.runner.start()
        #expect(h.runner.phaseForTesting == .paused && h.runner.leaseForTesting == nil)
        try await h.advance(toMinute: 700)
        #expect(try h.latest().status == .running)

        let day = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        let quitAt = try h.instant(560)
        // Its last recorded evidence is the Focus's start: none of the time
        // the app was closed or paused is Focus.
        #expect(day.intervals.allSatisfy { $0.end <= quitAt },
                "intervals: \(day.intervals.map { ($0.kind, $0.start, $0.end) })")
        #expect(day.duration(of: .focus) == 0, "Focus: \(day.duration(of: .focus))")
        #expect(day.trackedDuration == 0)
        #expect(day.omittedOpenIntervalCount == 1 && day.isIncomplete)
        await h.close()
    }

    @Test("History shows a day whose only record has no evidence as incomplete, not as no records; a cleared day is unchanged")
    func unevidencedDayShownIncomplete() async throws {
        let h = try ExecutorHarness()
        try await forceQuitWhilePausedAndReopen(h)
        h.store.scheduledHistoryReaderForTesting = try reader(h)
        let today = try #require(h.store.insights().days.last)
        #expect(today.localDayKey == h.day.storageKey && today.availability == .recorded)
        let record = try #require(today.scheduledRecord, "the scheduled day is not shown: \(today)")
        #expect(record.isIncomplete && record.trackedDuration == 0)
        #expect(today.insights.isEmpty, "the planner's own records are shown in its place")

        // Cleared by Clear History: the day keeps its current treatment.
        h.store.scheduledHistoryReaderForTesting = try reader(h, cutoff: try h.instant(1440))
        let cleared = try #require(h.store.insights().days.last)
        #expect(cleared.scheduledRecord == nil)
        await h.close()
    }

    @Test("A run whose producer is blocked, then whose detach waits for Try Again, adds no time while nothing executes")
    func blockedRunStopsAccumulating() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 590)
        // Running normally: the Focus is shown up to now.
        let running = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        #expect(running.duration(of: .focus) == 50 * 60 && running.intervals.last?.isOpen == true && !running.isIncomplete)

        // The Rest's start cannot be saved: the producer blocks with the Focus
        // still open, while the run stays open and its owner lock held.
        let lease = try #require(h.runner.leaseForTesting)
        lease.repository.failNativeSessionForTesting(.beforeMutation)
        try await h.advance(toMinute: 600)
        #expect(h.runner.producer?.state == .blocked)
        #expect(h.runner.leaseForTesting === lease)
        try await h.advance(toMinute: 640)
        let blockedAt = try h.instant(600)
        let blocked = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        #expect(blocked.intervals.allSatisfy { $0.end <= blockedAt && !$0.isOpen },
                "intervals: \(blocked.intervals.map { ($0.kind, $0.start, $0.end) })")
        #expect(blocked.duration(of: .focus) == 0 && blocked.isIncomplete)

        // Try Again cannot continue it either, and its store then fails to
        // detach: the run waits for another Try Again, still attached.
        lease.repository.failNativeSessionForTesting(.beforeMutation)
        lease.shutdownFailuresForTesting = 1
        h.runner.statusSource.performRecovery?(.retry)
        #expect(h.runner.leaseForTesting == nil && h.runner.closingLeaseForTesting === lease)
        try await h.advance(toMinute: 680)
        let closing = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        #expect(closing.intervals.allSatisfy { $0.end <= blockedAt && !$0.isOpen },
                "intervals: \(closing.intervals.map { ($0.kind, $0.start, $0.end) })")
        #expect(closing.duration(of: .focus) == 0 && closing.isIncomplete)
        await h.close()
    }

    /// Moves the clock without firing any wake that falls due: a late callback.
    private func jump(_ h: ExecutorHarness, to instant: Date) {
        h.clock.seconds += instant.timeIntervalSince(h.clock.now)
        h.clock.now = instant
    }

    @Test("A Rest whose end callback runs late is never shown past its effective end, and its total never shrinks when the callback runs",
          arguments: [false, true])
    func lateRestEndCallback(extended: Bool) async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 605)
        if extended {
            // Extended by 5 minutes from the Rest screen.
            let producer = try #require(h.runner.producer)
            let controls = try #require(try producer.askRestControls())
            try producer.restAction(.extend(token: controls.token, seconds: 5 * 60))
        }
        let restEnd = try h.instant(extended ? 620 : 615)
        let restStart = try h.instant(600)
        await h.advance(to: restEnd.addingTimeInterval(-30))
        // Past the Rest's end, with its end callback not yet run.
        jump(h, to: restEnd.addingTimeInterval(90))
        let late = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        let lateRest = late.duration(of: .rest)
        #expect(lateRest == restEnd.timeIntervalSince(restStart), "Rest read late: \(lateRest / 60) min")
        #expect(late.intervals.allSatisfy { $0.end <= restEnd }, "intervals: \(late.intervals.map { ($0.kind, $0.start, $0.end) })")
        // The callback runs: the Rest is closed at its effective end.
        await h.advance(to: h.clock.now)
        let closed = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        let ended = try #require(closed.intervals.first { $0.kind == .rest })
        #expect(ended.end == restEnd && !ended.isOpen, "Rest ended at \(ended.end)")
        #expect(closed.duration(of: .rest) >= lateRest, "Rest shrank from \(lateRest / 60) to \(closed.duration(of: .rest) / 60) min")
        await h.close()
    }

    @Test("Away while the screen is locked keeps counting up to now, past the end of the block it interrupted")
    func lockedAwayKeepsCounting() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        try await h.advance(toMinute: 570)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 580)
        #expect(h.runner.producer?.state == .noninteractive)
        jump(h, to: try h.instant(610))
        let day = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        let away = try #require(day.intervals.last)
        #expect(away.kind == .away && away.isOpen && away.end == h.clock.now,
                "intervals: \(day.intervals.map { ($0.kind, $0.start, $0.end, $0.isOpen) })")
        await h.close()
    }

    @Test("A run closed as stopped shows its open interval only up to the last evidence it recorded, and is incomplete")
    func abandonedShowsEvidencedTime() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 545)
        await h.presenter.click(start: true)
        // The Rest's Ask is not answered: the Focus continues, and the Ask's
        // re-delivery at 605 is the run's last record while it is open.
        try await h.advance(toMinute: 606)
        try forceQuit(h)
        try await h.advance(toMinute: 610)
        let source = try #require(h.store.scheduledExecutionRepository)
        try M3IsolatedLegacyHandover.abandon(executor: h.admission, source: source, day: h.day.storageKey,
                                             generation: 0, at: h.clock.now)
        #expect(try h.latest().status == .abandoned)
        try await h.advance(toMinute: 700)

        let day = try #require(try reader(h).day(h.day.storageKey, observedAt: h.clock.now))
        let focus = try #require(day.intervals.first { $0.kind == .focus })
        let (focusStart, lastEvidence) = (try h.instant(545), try h.instant(605))
        #expect(focus.start == focusStart && focus.end == lastEvidence && !focus.isOpen,
                "Focus: \(focus.start) to \(focus.end)")
        #expect(day.duration(of: .focus) == 60 * 60, "Focus: \(day.duration(of: .focus))")
        #expect(day.duration(of: .idle) == 5 * 60)
        #expect(day.trackedDuration == 65 * 60)
        // The rest of the Focus has no recorded end: left out, and the day is incomplete.
        #expect(day.omittedOpenIntervalCount == 1 && day.isIncomplete)
        await h.close()
    }

    @Test("A run created on a day without a workday that executes the next workday is shown on that workday")
    func runExecutingTheNextDay() async throws {
        let h = try ExecutorHarness()
        try await h.openStore()
        var onboarding = h.store.onboardingProgress
        while onboarding.currentStep != .ready { onboarding.moveForward() }
        try await h.store.completeOnboarding(onboarding)
        // Like a Sunday with no workday, followed by a Monday workday.
        let calendar = try #require(h.store.futureWorkdayService)
        try calendar.save(.init(isEnabled: false, startMinute: 540, endMinute: 1020), replacing: calendar.load(for: h.day))
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 1020), replacing: calendar.load(for: h.nextDay))
        _ = h.store.refreshPlanAuthority()
        try await h.store.reloadConfigurationFromPersistence()
        var draft = GentleLoopConfigurationDraft(h.store.configuration)
        draft.defaultStartPolicy = .automatic
        try await h.store.updateConfiguration(draft.configuration())
        let plans = try #require(h.store.planCommandService)
        _ = try plans.save(blocks: [block(.focus, 540, 600), block(.rest, 600, 615)], for: h.nextDay,
                           expectedRevision: 0, within: plans.workday(for: h.nextDay))
        try await h.advance(toMinute: 600)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 620, on: h.nextDay)
        // The run opened on the first day and executed the next one.
        #expect(h.runner.leaseForTesting?.day == h.day.storageKey)
        #expect(try names(h).filter { $0.hasPrefix("native-day-") } == ["native-day-" + h.day.storageKey])

        let reader = try reader(h)
        let next = try #require(reader.day(h.nextDay.storageKey, observedAt: h.clock.now))
        #expect(next.duration(of: .focus) == 60 * 60, "Focus: \(next.duration(of: .focus))")
        #expect(next.duration(of: .rest) == 15 * 60)
        #expect(next.intervals.allSatisfy { $0.generation == 0 })
        let workdayStart = try h.instant(540, on: h.nextDay)
        #expect(next.workdayStart == workdayStart)
        // The first day recorded nothing, and the next day's records are not shown on it.
        #expect(reader.day(h.day.storageKey, observedAt: h.clock.now)?.hasRecords != true)
        let both = reader.days([h.day.storageKey, h.nextDay.storageKey], observedAt: h.clock.now)
        #expect(both[h.nextDay.storageKey] == next)
        #expect(reader.recordedDayKeys().contains(h.nextDay.storageKey))
        await h.close()
    }

    private func names(_ h: ExecutorHarness) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: h.admission.calendarDirectory.path).sorted()
    }

    // MARK: - App store wiring

    @Test("The app store feeds a scheduled day to History and Today, preferring it over the planner's own records")
    func appStoreWiring() throws {
        let f = try NativeSessionFixture(plan: false)
        defer { f.close() }
        try writeLegacy(f)
        try makeRuns(f, count: 1)
        let w = try workday(f)
        try record(f, suffix: f.first.storageKey, [
            try interval(f, .focus, 540, 600, workday: w),
            try interval(f, .rest, 600, 610, workday: w),
            try interval(f, .away, 610, 640, workday: w),
        ])
        let reading = f.clock.read()
        let seed = try TodayTimelineSeedFactory.empty(at: reading.wallTime, timeZone: f.zone)
        let state = SessionState(activeIntent: nil, automation: .running, completedIntents: [],
            routineCompletedFocusCount: 0, commandResultsByID: [:])
        let store = GentleLoopAppStore(sessionState: state, timeline: seed, timeZone: f.zone,
                                       clock: { reading }, makeID: UUID.init)
        store.scheduledHistoryReaderForTesting = try reader(f)

        let today = try #require(store.insights().days.last)
        #expect(today.localDayKey == f.first.storageKey && today.availability == .recorded)
        let record = try #require(today.scheduledRecord)
        #expect(record.focusDuration == 3600 && record.restDuration == 600 && record.awayDuration == 1800)
        #expect(today.trackedDuration == 6000)

        let timeline = store.today().timeline
        #expect(timeline.axisStart == w.startsAt && timeline.axisEnd == w.endsAt)
        #expect(timeline.elapsedDuration(for: .plannedFocus) == 3600)
        #expect(timeline.elapsedDuration(for: .plannedRest) == 600)
        #expect(timeline.elapsedDuration(for: .away) == 1800)
    }
}
#endif
