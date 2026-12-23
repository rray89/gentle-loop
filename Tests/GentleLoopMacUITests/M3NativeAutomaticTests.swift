#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native automatic service", .serialized) @MainActor
struct M3NativeAutomaticTests {
    let base = M3NativeAskEpisodeTests()
    typealias Block = M3NativeAskEpisodeTests.Block
    func fixture(_ blocks: [Block], start: Int = 600) throws -> NativeSessionFixture {
        try base.fixture(blocks.map { .init(kind: $0.kind, start: $0.start, end: $0.end, policy: .automatic) }, start: start)
    }
    func producer(_ f: NativeSessionFixture, scheduler: AutomaticScheduler = .init(),
                  recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }) throws -> M3NativeAskProducer {
        try .makeAutomaticForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
    }
    func readers(_ f: NativeSessionFixture, _ name: String) throws {
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(a.latest.askProfile == nil && a.latest.automaticProfile == M3NativeAutomaticEpisode.profile)
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) == .recoveryRequired)
        try f.record(s, name: "auto-" + name)
    }
    @Test("Retained wake starts first, gap and all adjacency pairs with actual new execution", arguments: ["first", "gap", "focus-rest", "rest-focus", "focus-focus", "rest-rest"])
    func retained(_ mode: String) async throws {
        let from: SelectedDayPlanBlockKind = mode.hasPrefix("rest-") ? .rest : .focus
        let to: SelectedDayPlanBlockKind = mode.hasSuffix("-rest") ? .rest : .focus
        let f = try fixture(mode == "first" ? [.init(kind: to, start: 610, end: 630)] : [.init(kind: from, start: 540, end: 610), .init(kind: to, start: mode == "gap" ? 620 : 610, end: 640)])
        defer { f.close() }; _ = try base.enroll(f)
        let scheduler = AutomaticScheduler(); var calls: [M3NativeDeliveryChannel] = []
        let p = try producer(f, scheduler: scheduler) { claim in calls.append(claim.channel); return .init(claimID: claim.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile()
        let old = try f.repository.loadSnapshot().runtime!.activeExecutionID
        if mode == "gap" { try base.at(f, 610); await (try #require(scheduler.handles.last)).fire(); #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.kind == .idle) }
        let token = try #require(p.nextWake), callback = try #require(scheduler.handles.last)
        #expect(!callback.cancelled && token.at > f.clock.now)
        try base.at(f, mode == "gap" ? 620 : 610); await callback.fire()
        let s = try f.repository.loadSnapshot(), current = try #require(M3NativeAskEpisode.current(s))
        #expect(p.state == .ready && scheduler.activeCount == 1 && current.executionID != old)
        #expect(current.startedAt == f.clock.now && current.plannedOccurrenceID != nil)
        #expect(calls.filter { $0 == .started }.count == 1)
        let claim = try #require(try M3NativeAskEpisode.claims(s).first { $0.channel == .started })
        #expect(claim.opening?.executionID == current.executionID && claim.opening?.occurrence.occurrenceID == current.plannedOccurrenceID)
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("resent") })
        try readers(f, "retained-" + mode)
    }
    @Test("Countdown has one wake and pure ceil values without DB frames", arguments: ["ordinary", "short", "adjacent"])
    func countdown(_ mode: String) throws {
        let previousEnd = mode == "adjacent" ? 620 : mode == "short" ? 619 : 610
        let f = try fixture([.init(kind: .focus, start: 540, end: previousEnd), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f); let p = try producer(f); defer { p.stop() }; p.reconcile()
        try base.at(f, previousEnd); p.deadlineFired(try #require(p.nextWake))
        if mode == "adjacent" { #expect(try p.countdownValue() == nil); try readers(f, "countdown-" + mode); return }
        try base.at(f, 619, second: 55); p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(try p.countdownValue()?.secondsRemaining == 5)
        try base.at(f, 619, second: 58.1); #expect(try p.countdownValue()?.secondsRemaining == 2)
        #expect(p.nextWake?.at == (try SelectedDayPlanTime.instant(on: f.first, minute: 620, in: f.zone)))
        p.reconcile(); try f.recordPreservation(before, bytes: bytes, name: "auto-countdown-" + mode)
        try readers(f, "countdown-" + mode)
    }
    @Test("Late and wholly missed blocks close exact E and start real now only", arguments: ["late", "missed", "gap"])
    func late(_ mode: String) throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 620), .init(kind: .focus, start: 630, end: 650)])
        defer { f.close() }; _ = try base.enroll(f); let p = try producer(f); defer { p.stop() }; p.reconcile()
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try base.at(f, mode == "late" ? 612 : mode == "missed" ? 632 : 625); p.deadlineFired(try #require(p.nextWake))
        let s = try f.repository.loadSnapshot()
        #expect(s.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == (try SelectedDayPlanTime.instant(on: f.first, minute: 610, in: f.zone)))
        #expect(M3NativeAskEpisode.current(s)?.startedAt == f.clock.now && p.state == .ready)
        if mode != "late" { #expect(!s.actualIntervals.contains { $0.kind == .rest }); #expect(try M3NativeAskEpisode.claims(s).filter { $0.channel == .started }.count == (mode == "gap" ? 0 : 1)) }
        try readers(f, "late-" + mode)
    }
    @Test("Nil/Ask crossed B is rejected even if wholly missed or now in gap", arguments: ["nil-current", "ask-current", "nil-missed", "ask-missed", "nil-gap", "ask-gap"])
    func unsupported(_ mode: String) throws {
        let f = try base.fixture([.init(kind: .focus, start: 540, end: 610, policy: .automatic), .init(kind: .rest, start: 610, end: 620, policy: mode.hasPrefix("nil") ? nil : .askFirst), .init(kind: .focus, start: 630, end: 650, policy: .automatic)])
        defer { f.close() }; _ = try base.enroll(f)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        try base.at(f, mode.hasSuffix("current") ? 612 : mode.hasSuffix("gap") ? 625 : 632)
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.reconcileAutomaticEpisode() }
        let c = try #require(f.owner.unacknowledgedCommand)
        f.clock.now.addTimeInterval(1); f.clock.seconds += 1
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == c)
        try f.recordPreservation(before, bytes: bytes, name: "auto-unsupported-" + mode, command: c)
        try f.record(before, name: "auto-unsupported-" + mode)
    }
    @Test("Early Focus/Rest binds exact child and cancels target reminder and T entry", arguments: ["focus", "rest"])
    func early(_ mode: String) throws {
        let kind: SelectedDayPlanBlockKind = mode == "focus" ? .focus : .rest
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: kind, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f); let p = try producer(f); defer { p.stop() }; p.reconcile()
        try base.at(f, 610); p.deadlineFired(try #require(p.nextWake)); try base.at(f, 619, second: 56)
        try p.manual(mode == "focus" ? .manualFocus : .manualRest)
        let s = try f.repository.loadSnapshot(), a = try #require(M3NativeAskEpisode.current(s)), audit = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(a.plannedOccurrenceID != nil && audit.validatedOpenings[a.executionID]?.manual == true)
        #expect(try p.countdownValue() == nil && p.nextWake?.at == (try SelectedDayPlanTime.instant(on: f.first, minute: 640, in: f.zone)))
        let bytes = try f.bytes(); try base.at(f, 620); p.reconcile()
        try f.recordPreservation(s, bytes: bytes, name: "auto-early-T-" + mode)
        #expect(try M3NativeAskEpisode.claims(s).filter { $0.channel == .started }.isEmpty)
        if mode == "rest" {
            let o = try #require(s.plannedOccurrences.first { $0.occurrenceID == a.plannedOccurrenceID })
            #expect(M3RuntimeTransitionContext.isEligibleBoundRestStart(a, occurrence: o, receipts: s.actionReceipts, nativeOpenings: audit.validatedOpenings))
            #expect(!M3RuntimeTransitionContext.isEligibleBoundRestStart(a, occurrence: o, receipts: s.actionReceipts))
        }
        try readers(f, "early-" + mode)
        try f.reopen(); _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        let reopened = try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot()))
        #expect(reopened.validatedOpenings[a.executionID] == audit.validatedOpenings[a.executionID])
        try readers(f, "early-reopen-" + mode)
    }
    @Test("Temporary survives current E/diagnostic then next T or endTemporary preempts", arguments: ["next", "end"])
    func temporary(_ mode: String) throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .focus, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f); let p = try producer(f); defer { p.stop() }; p.reconcile()
        try base.at(f, 601); try p.manual(.manualRest)
        let a = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        #expect(a.plannedOccurrenceID == nil)
        try base.at(f, 610); p.reconcile(); #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.executionID == a.executionID)
        try base.at(f, 615); p.reconcile(); #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.executionID == a.executionID)
        try base.at(f, mode == "end" ? 616 : 620)
        if mode == "end" { try p.manual(.endTemporary) } else { p.deadlineFired(try #require(p.nextWake)) }
        #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.kind == (mode == "end" ? .idle : .focus))
        try readers(f, "temporary-" + mode)
    }
    @Test("Owner permits one attached producer and sticky enrollment refuses legacy/mode bypass", arguments: ["second-auto", "second-ask", "legacy-active", "legacy-stopped", "ask", "reopen"])
    func ownership(_ mode: String) throws {
        let f = try fixture([.init(kind: .focus, start: 610, end: 640)])
        defer { f.close() }; _ = try base.enroll(f); let p = try producer(f); defer { p.stop() }; p.reconcile()
        if mode == "second-auto" {
            let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try producer(f) }
            try f.recordPreservation(before, bytes: bytes, name: "auto-owner-" + mode)
            try f.record(before, name: "auto-owner-" + mode); return
        }
        if mode == "second-ask" {
            let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: AutomaticScheduler(), recorder: { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }) }
            try f.recordPreservation(before, bytes: bytes, name: "auto-owner-" + mode)
            try f.record(before, name: "auto-owner-" + mode); return
        }
        try base.at(f, 605); p.reconcile()
        if mode == "legacy-active" {
            // The attached producer's proof reaches the sticky automatic refusal, which freezes the
            // rejected command. Its own fixture keeps that command out of the stopped scenario.
            let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.transitionActual(.manualRest) }
            let c = try #require(f.owner.unacknowledgedCommand)
            try f.recordPreservation(before, bytes: bytes, name: "auto-owner-" + mode, command: c)
            try readers(f, "owner-" + mode); return
        }
        p.stop()
        if mode == "reopen" { try f.reopen(); _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if mode == "legacy-stopped" {
            // Stop detaches the producer and revokes its proof, so legacy Actual is refused before any command is frozen.
            #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualRest) }
            #expect(f.owner.unacknowledgedCommand == nil)
        }
        else { #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: AutomaticScheduler(), recorder: { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }) } }
        try f.recordPreservation(before, bytes: bytes, name: "auto-owner-" + mode, command: f.owner.unacknowledgedCommand)
        try readers(f, "owner-" + mode)
    }
}
@MainActor final class AutomaticScheduler: RuntimeWakeScheduling {
    final class Handle: RuntimeWakeCancellation {
        var cancelled = false
        var onCancel: (() -> Void)?
        private let action: @MainActor () async -> Void
        init(_ action: @escaping @MainActor () async -> Void) { self.action = action }
        @MainActor func fire() async { guard !cancelled else { return }; await action() }
        func cancel() { guard !cancelled else { return }; cancelled = true; onCancel?() }
    }
    var handles: [Handle] = []
    var onSchedule: ((Handle) -> Void)?
    var activeCount: Int { handles.filter { !$0.cancelled }.count }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let handle = Handle(action); handles.append(handle); onSchedule?(handle); return handle
    }
}
#endif
