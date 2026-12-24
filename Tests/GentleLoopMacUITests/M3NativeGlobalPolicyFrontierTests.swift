#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Global policy expiry and future-only continuation", .serialized) @MainActor
struct M3NativeGlobalPolicyFrontierTests {
    typealias Rig = M3NativeGlobalPolicyTests.Rig
    @Test("Frozen T settles pre-change Ask; queued lifecycle wins at the same instant", arguments: ["ordinary", "locked", "unproved", "prior-auto"])
    func sharedInstant(_ state: String) throws {
        let x = try Rig(mode: state == "prior-auto" ? .automatic : .ask); defer { x.close() }; try x.at(610)
        if state == "locked" || state == "unproved" { x.life.emitForTesting(added: state == "locked" ? [.locked] : [], interactivity: .unproved, reading: x.f.clock.read()) }
        let count = GlobalPolicySaveCount(), observer = count.observe(x.f.repository.storeURL)
        let value = try x.policy(state == "prior-auto" ? .askFirst : .automatic); NotificationCenter.default.removeObserver(observer)
        #expect(count.count == 1)
        if state == "prior-auto" {
            #expect(M3NativeAskEpisode.current(value.snapshot)?.kind == .rest)
            #expect(try M3NativeAskEpisode.pending(value.snapshot) == nil)
        } else if state == "ordinary" {
            #expect(try x.pending().status == .awaitingDecision && M3NativeAskEpisode.current(value.snapshot)?.kind == .focus)
        } else {
            #expect(try M3NativeAskEpisode.pending(value.snapshot) == nil && value.proof == nil && x.producer.nextWake == nil)
            #expect(state == "locked" ? value.lifecycleState?.mode == .away : value.lifecycleState?.mode == .unproved)
        }
        #expect(x.deliveries.claims.filter { $0.channel == .started }.isEmpty)
        try x.readers("shared-T-" + state)
    }
    @Test("A normal global Auto opening is not a lifecycle Rest presentation directive")
    func normalRestDirective() throws {
        let x = try Rig(); defer { x.close() }; try x.policy(.automatic); try x.at(610)
        let value = try x.f.owner.reconcileGlobalEpisode()
        #expect(value.proof != nil && value.onScreenRestExecutionID == nil)
        #expect(M3NativeAskEpisode.current(value.snapshot)?.kind == .rest)
        #expect(value.receipt?.effects.globalEpisode?.recoveryRestExecutionID == nil)
        try x.readers("normal-rest-directive")
    }
    @Test("Grandfathered Idle Pending expires once and future Auto does not recreate it")
    func expiry() throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 600), .init(kind: .rest, start: 610, end: 630), .init(kind: .focus, start: 640, end: 660)])
        defer { x.close() }; try x.at(610); x.producer.reconcile(); let pending = try x.pending()
        #expect(pending.askFirst?.continuingFocusExecutionID == nil)
        try x.policy(.automatic); try x.at(631); x.producer.reconcile()
        #expect(try x.pending().status == .closed && M3NativeAskEpisode.current(x.snapshot())?.kind == .idle)
        #expect(try M3AskFirstOutcomeEvent.all(in: x.snapshot().actionEvents).filter { $0.1.generationID == pending.generationID }.count == 1)
        try x.at(640); x.producer.reconcile()
        #expect(x.f.owner.unacknowledgedCommand == nil)
        #expect(x.producer.state == .ready)
        #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus)
        try x.readers("pending-expiry")
    }
    @Test("A whole missed Focus yields only one future reconciliation wake and no backfill")
    func missedFocus() throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 620), .init(kind: .focus, start: 620, end: 630), .init(kind: .focus, start: 640, end: 660)])
        defer { x.close() }; try x.at(610); x.producer.reconcile(); let pending = try x.pending(), actual = try M3NativeAskEpisode.current(x.snapshot())
        try x.policy(.automatic); try x.at(635); x.producer.reconcile()
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        #expect(try M3NativeAskEpisode.current(x.snapshot()) == actual && x.pending().generationID == pending.generationID)
        #expect(x.producer.nextWake?.at == (try SelectedDayPlanTime.instant(on: x.f.first, minute: 640, in: x.f.zone)))
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.f.owner.currentPublication() }
        try x.at(640); x.producer.reconcile()
        #expect(try M3NativeAskEpisode.current(x.snapshot())?.startedAt == x.f.clock.now)
        let snapshot = try x.snapshot(), missedStart = try SelectedDayPlanTime.instant(on: x.f.first, minute: 620, in: x.f.zone)
        let missed = try #require(snapshot.plannedOccurrences.first { $0.startsAt == missedStart })
        #expect(!snapshot.actualIntervals.contains { $0.plannedOccurrenceID == missed.occurrenceID })
        try x.readers("missed-focus-future")
    }
}
#endif
