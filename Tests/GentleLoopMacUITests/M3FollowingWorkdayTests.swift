#if DEBUG
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("Separate isolated following Workday", .serialized) @MainActor
struct M3FollowingWorkdayTests {
    typealias Rig = M3NativeGlobalPolicyTests.Rig

    private func move(_ fixture: NativeSessionFixture, to instant: Date) {
        fixture.clock.seconds += instant.timeIntervalSince(fixture.clock.now)
        fixture.clock.now = instant
    }

    enum Arrival: CaseIterable {
        case beforeDay, duringFocus, inGap, unlockDuringFocus
        var minute: Int {
            switch self {
            case .beforeDay: 0
            case .duringFocus, .unlockDuringFocus: 550
            case .inGap: 577
            }
        }
    }

    @Test("First Run crossing into a Rest cannot open it or publish a decision")
    func firstRunCrossesIntoRest() throws {
        let f = try NativeSessionFixture(startMinute: 599, plan: false, workdayStart: 540, workdayEnd: 1020)
        defer { f.close() }
        let plans = f.planService()
        _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: ""),
            .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 615, note: "")
        ], for: f.first, expectedRevision: 0, within: plans.workday(for: f.first))
        let before = try f.repository.loadSnapshot()
        try M3FollowingWorkdayCoordinator.requireOutsideRest(before, at: f.clock.now)
        let end = try SelectedDayPlanTime.instant(on: f.first, minute: 615, in: f.zone)
        move(f, to: try SelectedDayPlanTime.instant(on: f.first, minute: 600, in: f.zone))
        do {
            _ = try f.owner.beginScheduledCalendar()
            Issue.record("A fresh origin was admitted inside a Rest")
        } catch let paused as M3FollowingWorkdayCoordinator.RestInProgress {
            #expect(paused.endsAt == end)
        }
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(try f.repository.loadSnapshot() == before)
        move(f, to: end)
        _ = try f.owner.beginScheduledCalendar()
        #expect(try f.repository.loadSnapshot().actualIntervals.allSatisfy { $0.kind != .rest })
    }

    @Test("A Rest starting between the origin and the first active-display write stays unaccepted")
    func baselineCrossesIntoRest() throws {
        let f = try NativeSessionFixture(startMinute: 599, plan: false, workdayStart: 540, workdayEnd: 1020)
        defer { f.close() }
        let plans = f.planService()
        _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: ""),
            .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 615, note: "")
        ], for: f.first, expectedRevision: 0, within: plans.workday(for: f.first))
        _ = try f.owner.beginScheduledCalendar()
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let before = try f.repository.loadSnapshot()
        #expect(before.actualIntervals.contains { $0.kind == .focus })
        let end = try SelectedDayPlanTime.instant(on: f.first, minute: 615, in: f.zone)
        move(f, to: try SelectedDayPlanTime.instant(on: f.first, minute: 600, in: f.zone))
        do {
            _ = try f.owner.receiveScheduledCalendarBaseline()
            Issue.record("Enrolling the display silently selected a Rest")
        } catch let paused as M3FollowingWorkdayCoordinator.RestInProgress {
            #expect(paused.endsAt == end)
        }
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(try f.repository.loadSnapshot() == before)
        move(f, to: end)
        _ = try f.owner.receiveScheduledCalendarBaseline()
        #expect(try f.repository.loadSnapshot().actualIntervals.allSatisfy { $0.kind != .rest })
    }

    @Test("Terminal notice leaves V1 closed while the next date enters its own Ask or Automatic runtime",
          .timeLimit(.minutes(4)), arguments: [SelectedDayPlanStartPolicy.askFirst, .automatic], Arrival.allCases)
    func successor(policy: SelectedDayPlanStartPolicy, arrival: Arrival) async throws {
        let x = try Rig()
        defer { x.close() }
        try x.policy(policy)
        #expect(throws: M3NativeSessionError.invalidAuthority) { try M3FollowingWorkdayTerminal.read(x.snapshot()) }
        try x.at(610)
        x.producer.reconcile()
        if policy == .askFirst { try x.producer.action(.start(#require(try x.f.owner.pendingToken()))) }
        let firstRest = try #require(M3NativeAskEpisode.current(x.snapshot()))
        #expect(firstRest.kind == .rest)
        try x.at(630)
        x.producer.reconcile()
        let closed = try #require(x.snapshot().actualIntervals.first { $0.executionID == firstRest.executionID })
        #expect(closed.endedAt == x.f.clock.now)
        try x.at(1020)
        let ended: M3FollowingWorkdayTerminal = try await withCheckedThrowingContinuation { receipt in
            x.producer.observeFollowingWorkday { receipt.resume(with: $0) }
            x.producer.reconcile()
        }
        #expect(ended.workday.localDayKey == x.f.first.storageKey)
        #expect(ended.policy == policy)
        #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil)
        let stable = try x.f.bytes()

        let next = try NativeSessionFixture(first: x.f.second, startMinute: 0, plan: false,
                                           workdayStart: 540, workdayEnd: 1020)
        defer { next.close() }
        let store = next.planService()
        // A different schedule in the source on the next day. No first-day
        // occurrences can accidentally pass as the new plan.
        let focusID = UUID(), restID = UUID()
        _ = try store.save(blocks: [
            .init(id: focusID, kind: .focus, startMinute: 540, endMinute: arrival == .inGap ? 575 : 580, note: "", startPolicyOverride: nil),
            .init(id: restID, kind: .rest, startMinute: 580, endMinute: 587, note: "", startPolicyOverride: nil)
        ], for: next.first, expectedRevision: 0, within: store.workday(for: next.first))
        let configuration = M3GentleLoopConfigurationStore(repository: next.repository)
        try configuration.replaceForReset(#require(try configuration.load()))
        let source = try next.repository.loadSnapshot()
        var lifecycle: M3NativeLifecycleSource?
        var producer: M3NativeAskProducer?
        var activations = 0
        let scheduler = GlobalPolicyScheduler()
        let driver = M3FollowingWorkdayCoordinator(previous: ended, clock: x.f.clock.read,
                source: { source }, scheduler: scheduler) { entry in
            activations += 1
            #expect(entry.date == next.first && entry.workday.localDayKey == next.first.storageKey)
            #expect(entry.reading.wallTime == next.clock.now && entry.policy == policy)
            _ = try next.owner.beginScheduledCalendar(following: entry)
            lifecycle = try next.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
            _ = try next.owner.receiveLifecycle()
            let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: next.repository, owner: next.owner,
                clock: next.clock.read, scheduler: scheduler) {
                    .init(claimID: $0.claimID, notification: .denied, companion: .recorded)
                }
            try next.owner.prepareExecutionPolicyForTesting()
            let version = try p.executionPolicyVersion()
            _ = try p.changeExecutionPolicy(.init(mode: entry.policy, expectedConfigurationRevision: version.configurationRevision,
                expectedConfigurationDigest: version.configurationDigest, expectedPolicyGeneration: version.policyGeneration,
                expectedSettingsGeneration: version.settingsGeneration))
            producer = p
        }
        defer { driver.stop(); producer?.stop() }
        driver.refresh()
        #expect(driver.state == .waiting(x.f.midnight) && scheduler.activeCount == 1)
        let oldWake = try #require(scheduler.handles.last)
        driver.refresh()
        await oldWake.fire()
        #expect(activations == 0 && scheduler.activeCount == 1)
        let wake = try #require(scheduler.handles.last)
        let observed = try SelectedDayPlanTime.instant(on: next.first, minute: arrival.minute, in: next.zone)
        move(x.f, to: observed)
        next.clock.now = observed
        next.clock.scope = x.f.clock.scope
        next.clock.seconds = x.f.clock.seconds
        await wake.fire()
        let running = try #require(producer, "\(String(describing: driver.lastError))")
        #expect(driver.state == .activated(next.first) && activations == 1)
        await wake.fire()
        driver.refresh()
        #expect(activations == 1)
        let initial = try next.repository.loadSnapshot()
        if arrival == .beforeDay {
            #expect(initial.actualIntervals.isEmpty)
        } else {
            let first = try #require(M3NativeAskEpisode.current(initial))
            #expect(initial.actualIntervals.count == 1 && first.startedAt == observed)
            #expect(first.kind == (arrival == .inGap ? .idle : .focus))
            #expect(first.plannedOccurrenceID == (arrival == .inGap ? nil : focusID))
            #expect(try M3NativeAskEpisode.pending(initial) == nil)
        }
        if arrival == .unlockDuringFocus {
            let life = try #require(lifecycle)
            move(next, to: try SelectedDayPlanTime.instant(on: next.first, minute: 551, in: next.zone))
            life.emitForTesting(added: [.locked], interactivity: .unproved, reading: next.clock.read())
            running.sourceDidChange()
            #expect(running.state == .noninteractive)
            move(next, to: try SelectedDayPlanTime.instant(on: next.first, minute: 555, in: next.zone))
            life.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: next.clock.read())
            running.sourceDidChange()
            #expect(running.state == .ready)
            #expect(try M3NativeAskEpisode.current(next.repository.loadSnapshot())?.startedAt == next.clock.now)
        }
        for minute in (arrival == .beforeDay ? [540, 580] : [580]) {
            move(next, to: try SelectedDayPlanTime.instant(on: next.first, minute: minute, in: next.zone))
            running.reconcile()
            if minute == 540 && policy == .askFirst,
               let pending = try M3NativeAskEpisode.pending(next.repository.loadSnapshot()), pending.status == .awaitingDecision {
                let token = try #require(try next.owner.pendingToken())
                try running.action(.start(token))
            }
        }
        let snapshot = try next.repository.loadSnapshot()
        if policy == .askFirst {
            #expect(try M3NativeAskEpisode.pending(snapshot)?.occurrenceID == restID)
            #expect(try M3NativeAskEpisode.pending(snapshot)?.status == .awaitingDecision)
            #expect(!snapshot.actualIntervals.contains { $0.plannedOccurrenceID == restID })
        } else {
            #expect(M3NativeAskEpisode.current(snapshot)?.plannedOccurrenceID == restID)
            let scheduledEnd = try SelectedDayPlanTime.instant(on: next.first, minute: 587, in: next.zone)
            move(next, to: scheduledEnd)
            running.reconcile()
            let intervals = try next.repository.loadSnapshot().actualIntervals.filter { $0.plannedOccurrenceID == restID }
            #expect(intervals.count == 1 && intervals.first?.endedAt == scheduledEnd)
        }
        #expect(try x.f.bytes() == stable)
        try next.repository.validate()
    }

    @Test("Calendar re-read honors disabled dates and late wakes skip an in-flight Rest without backfill")
    func lateWake() async throws {
        let x = try Rig()
        defer { x.close() }
        try x.policy(.automatic)
        try x.at(1020)
        x.producer.reconcile()
        let previous = try M3FollowingWorkdayTerminal.read(x.snapshot())
        let source = try NativeSessionFixture(first: x.f.second, startMinute: 0, plan: false,
                                             workdayStart: 540, workdayEnd: 1020)
        defer { source.close() }
        let scheduler = GlobalPolicyScheduler()
        var entries: [M3FollowingWorkdayCoordinator.Entry] = []
        let driver = M3FollowingWorkdayCoordinator(previous: previous, clock: x.f.clock.read,
            source: source.repository.loadSnapshot, scheduler: scheduler) { entries.append($0) }
        defer { driver.stop() }
        driver.refresh()
        let wake = try #require(scheduler.handles.last)
        let workdays = FutureWorkdayService(repository: source.repository, clock: { source.authoredAt },
                                           timeZone: source.zone)
        try workdays.save(.init(isEnabled: false, startMinute: 540, endMinute: 1020),
                          replacing: workdays.load(for: source.first))
        move(x.f, to: x.f.midnight)
        await wake.fire()
        #expect(entries.isEmpty && driver.state == .waiting(source.midnight))
        let disabledWake = try #require(scheduler.handles.last)
        try workdays.save(.init(isEnabled: true, startMinute: 540, endMinute: 1020),
                          replacing: workdays.load(for: source.first))
        let plans = source.planService()
        _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 607, note: "", startPolicyOverride: nil)
        ], for: source.first, expectedRevision: 0, within: plans.workday(for: source.first))
        let insideRest = try SelectedDayPlanTime.instant(on: source.first, minute: 603, in: source.zone)
        let restEnd = try SelectedDayPlanTime.instant(on: source.first, minute: 607, in: source.zone)
        move(x.f, to: insideRest)
        driver.refresh()
        #expect(driver.state == .waiting(restEnd) && entries.isEmpty)
        await disabledWake.fire()
        #expect(driver.state == .waiting(restEnd) && entries.isEmpty)
        let restWake = try #require(scheduler.handles.last)
        move(x.f, to: restEnd)
        await restWake.fire()
        await restWake.fire()
        #expect(entries.count == 1 && entries.first?.reading.wallTime == restEnd)
        #expect(driver.state == .activated(source.first))
        let untouched = try source.repository.loadSnapshot()
        #expect(untouched.actualIntervals.isEmpty && untouched.actionReceipts.isEmpty)
    }

    @Test("When sidecar opening reaches Rest, the owner refuses before writing and retries at its end")
    func crossesIntoRest() async throws {
        let x = try Rig()
        defer { x.close() }
        try x.policy(.automatic)
        try x.at(1020)
        x.producer.reconcile()
        let terminal = try M3FollowingWorkdayTerminal.read(x.snapshot())
        let next = try NativeSessionFixture(first: x.f.second, startMinute: 599, plan: false,
                                           workdayStart: 540, workdayEnd: 1020)
        defer { next.close() }
        let plans = next.planService(), afterRest = UUID()
        _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "", startPolicyOverride: nil),
            .init(id: UUID(), kind: .rest, startMinute: 600, endMinute: 615, note: "", startPolicyOverride: nil),
            .init(id: afterRest, kind: .focus, startMinute: 615, endMinute: 660, note: "", startPolicyOverride: nil)
        ], for: next.first, expectedRevision: 0, within: plans.workday(for: next.first))
        let source = try next.repository.loadSnapshot(), baseline = try next.bytes()
        let restStart = try SelectedDayPlanTime.instant(on: next.first, minute: 600, in: next.zone)
        let restEnd = try SelectedDayPlanTime.instant(on: next.first, minute: 615, in: next.zone)
        let scheduler = GlobalPolicyScheduler()
        var tries = 0
        let driver = M3FollowingWorkdayCoordinator(previous: terminal, clock: next.clock.read,
            source: { source }, scheduler: scheduler) { entry in
            tries += 1
            if tries == 1 { move(next, to: restStart) }
            _ = try next.owner.beginScheduledCalendar(following: entry)
        }
        defer { driver.stop() }
        driver.refresh()
        #expect(driver.state == .waiting(restEnd) && tries == 1)
        #expect(next.owner.unacknowledgedCommand == nil)
        #expect(try next.repository.loadSnapshot() == source && next.bytes() == baseline)
        let wake = try #require(scheduler.handles.last)
        move(next, to: restEnd)
        await wake.fire()
        await wake.fire()
        #expect(driver.state == .activated(next.first) && tries == 2)
        let committed = try next.repository.loadSnapshot()
        let first = try #require(M3NativeAskEpisode.current(committed))
        #expect(first.plannedOccurrenceID == afterRest && first.startedAt == restEnd)
        #expect(committed.actualIntervals.count == 1 && first.kind == .focus)
    }
}
#endif
