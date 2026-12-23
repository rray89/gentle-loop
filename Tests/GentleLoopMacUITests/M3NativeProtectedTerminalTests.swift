#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Protected terminal final clock", .serialized) @MainActor
struct M3NativeProtectedTerminalTests {
    struct Prepared {
        let f: NativeSessionFixture
        let life: M3NativeLifecycleSource
        let source: M3NativeFrontmostSource
        let p: M3NativeAskProducer
        let scheduler: AutomaticScheduler
        let calls: TerminalClockBox
    }
    func at(_ f: NativeSessionFixture, day: SelectedDayPlanDate, minute: Int, second: Double = 0) throws {
        let next = try SelectedDayPlanTime.instant(on: day, minute: minute, in: f.zone).addingTimeInterval(second)
        f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next
    }
    func prepare(_ mode: M3NativeProtectedMode, startFocus: Bool = true) throws -> Prepared {
        let f = try NativeSessionFixture(startMinute: 700, plan: false, workdayStart: 540, workdayEnd: 1440)
        let policy: SelectedDayPlanStartPolicy = mode == .automatic ? .automatic : .askFirst
        let service = f.planService()
        for day in [f.first, f.second] {
            _ = try service.save(blocks: [
                .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 610, note: "private terminal", startPolicyOverride: policy),
                .init(id: UUID(), kind: .rest, startMinute: 610, endMinute: 630, note: "private terminal", startPolicyOverride: policy),
                .init(id: UUID(), kind: .focus, startMinute: 640, endMinute: 1440, note: "private terminal", startPolicyOverride: policy)
            ], for: day, expectedRevision: 0, within: service.workday(for: day))
        }
        let store = M3GentleLoopConfigurationStore(repository: f.repository)
        var config = try #require(try store.load())
        config.protectedApplications = [.init(bundleIdentifier: "com.example.protected", displayName: "private")]
        try store.replaceForReset(config)
        let (life, source) = try M3NativeProtectedRestTests().enroll(f, mode: mode)
        try at(f, day: f.second, minute: 700); _ = try f.owner.reconcileProtectedRest()
        if mode == .ask, startFocus {
            _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(try #require(try M3NativeAskEpisode.pending(f.repository.loadSnapshot())))))
        }
        let scheduler = AutomaticScheduler(), calls = TerminalClockBox()
        let recorder: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = { claim in
            calls.calls += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
        }
        let p = try mode == .automatic
            ? M3NativeAskProducer.makeAutomaticForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
            : M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
        p.reconcile(); try at(f, day: f.second, minute: 1439, second: 59); p.reconcile()
        #expect(p.state == .ready && scheduler.activeCount == 1)
        return .init(f: f, life: life, source: source, p: p, scheduler: scheduler, calls: calls)
    }
    func crossing(_ x: Prepared, hook: (@MainActor (Int) -> Void)? = nil) -> TerminalClockBox {
        let box = TerminalClockBox(), f = x.f
        f.owner.holdClockForTesting {
            box.reads += 1
            if box.reads == 3 { box.fired = true; f.clock.now.addTimeInterval(1); f.clock.seconds += 1 }
            hook?(box.reads)
            return f.clock.read()
        }
        return box
    }
    @Test("Final H closes once, cleans Pending and stops with no new execution, claim or proof",
          arguments: ["auto-focus", "ask-focus", "ask-pending"])
    func terminal(_ name: String) throws {
        let mode: M3NativeProtectedMode = name.hasPrefix("auto") ? .automatic : .ask
        let x = try prepare(mode, startFocus: name != "ask-pending"), f = x.f; defer { x.p.stop(); f.close() }
        let before = try f.repository.loadSnapshot(), old = try #require(M3NativeAskEpisode.current(before))
        let audit = try #require(try M3NativeReceiptAuthority.audit(before)), h = audit.origin.coverage.endsAt
        #expect(old.workdaySnapshot?.endsAt == h && x.p.nextWake?.at == h)
        let wake = try #require(x.p.nextWake), calls = x.calls.calls, counter = TerminalSaveCount(), observer = saves(f, counter)
        let box = crossing(x); x.p.reconcile(); f.attachClock(); NotificationCenter.default.removeObserver(observer)
        let after = try f.repository.loadSnapshot()
        #expect(box.fired && f.clock.now == h && x.p.state == .needsCoverage && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        #expect(after.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == h && after.actualIntervals.count == before.actualIntervals.count)
        #expect(M3NativeAskEpisode.current(after) == nil && after.runtime?.activeExecutionID == nil && f.owner.unacknowledgedCommand == nil)
        #expect(try M3NativeAskEpisode.pending(after)?.status != .awaitingDecision)
        #expect(try M3NativeAskEpisode.claims(after).count == M3NativeAskEpisode.claims(before).count)
        #expect(counter.value == 1 && x.calls.calls == calls)
        let bytes = try f.bytes(); x.p.deadlineFired(wake); x.p.reconcile(); x.p.reconcile()
        let diagnostic = try f.owner.reconcileProtectedRest()
        #expect(diagnostic.coverageExhausted && diagnostic.proof == nil && diagnostic.receipt == nil)
        try f.recordPreservation(after, bytes: bytes, name: "terminal-repeat-" + name)
        try f.record(before, name: "terminal-before-" + name); try readers(f, "terminal-after-" + name)
        print("PROTECTED_TERMINAL:case=\(name):reads=\(box.reads):h=\(h.timeIntervalSinceReferenceDate):old=\(old.executionID):saves=\(counter.value):callbacks=\(x.calls.calls-calls):state=\(x.p.state):handles=\(x.scheduler.activeCount)")
    }
    @Test("Final observation and terminal write retain both source leases, serialization and terminal stop",
          arguments: [M3NativeProtectedMode.automatic, .ask], ["frontmostFinal", "frontmostWrite", "lifeWrite", "stopFinal", "stopWrite"])
    func fence(_ mode: M3NativeProtectedMode, _ phase: String) throws {
        let x = try prepare(mode), f = x.f; defer { x.p.stop(); f.close() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), calls = x.calls.calls
        let trigger = phase.hasSuffix("Final") ? 3 : 5
        let box = crossing(x) { read in
            guard read == trigger else { return }
            if phase.hasPrefix("frontmost") { x.source.revokeForTesting() }
            else if phase.hasPrefix("life") { x.life.revokeForTesting() }
            else { x.p.stop() }
        }
        x.p.reconcile(); f.attachClock()
        #expect(box.fired && box.reads >= trigger)
        #expect(x.p.state == (phase.hasPrefix("stop") ? .stopped : .blocked))
        #expect(x.p.nextWake == nil && x.scheduler.activeCount == 0 && x.calls.calls == calls)
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "terminal-fence-\(mode.rawValue)-\(phase)")
        try readers(f, "terminal-fence-\(mode.rawValue)-\(phase)")
        print("PROTECTED_TERMINAL_FENCE:mode=\(mode.rawValue):phase=\(phase):reads=\(box.reads):state=\(x.p.state):pending=\(f.owner.unacknowledgedCommand != nil)")
    }
    @Test("Terminal close rollback retains command and durable ACK never rewrites or drains later facts",
          arguments: [M3NativeProtectedMode.automatic, .ask])
    func rollbackACK(_ mode: M3NativeProtectedMode) throws {
        let x = try prepare(mode, startFocus: mode != .ask), f = x.f; defer { x.p.stop(); f.close() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), audit = try #require(try M3NativeReceiptAuthority.audit(before))
        f.repository.failNativeSessionForTesting(.beforeMutation)
        let box = crossing(x); x.p.reconcile(); f.attachClock()
        #expect(box.fired && x.p.state == .blocked && x.scheduler.activeCount == 0)
        let command = try #require(f.owner.unacknowledgedCommand)
        let derived = try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
        let batch = try #require(derived.batch)
        let closeIDs = batch.steps.flatMap { step -> [UUID] in
            if case let .actual(c) = step, c.start == nil { return [c.operationID] }
            if case let .boundary(b) = step {
                return b.steps.compactMap { child -> UUID? in
                    if case let .actual(c) = child, c.start == nil { return c.operationID }
                    if case let .ask(c) = child, c.replacementPending.status == .closed { return c.operationID }
                    return nil
                }
            }
            return []
        }
        #expect(closeIDs.count == (mode == .ask ? 2 : 1))
        try f.recordPreservation(before, bytes: bytes, name: "terminal-first-" + mode.rawValue, command: command)
        for fault in closeIDs.map(CoreDataM3DataRepository.NativeSessionFault.afterOwnedChild) + [.beforeSave] {
            f.repository.failNativeSessionForTesting(fault); x.p.retry()
            #expect(x.p.state == .blocked && f.owner.unacknowledgedCommand == command)
            try f.recordPreservation(before, bytes: bytes, name: "terminal-\(mode.rawValue)-\(fault)", command: command)
        }
        let counter = TerminalSaveCount(), observer = saves(f, counter)
        f.repository.failNativeSessionForTesting(.afterCommit); x.p.retry()
        NotificationCenter.default.removeObserver(observer)
        #expect(counter.value == 1 && f.owner.unacknowledgedCommand == command && x.p.state == .blocked)
        let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes(), calls = x.calls.calls
        #expect(try M3NativeAskEpisode.current(committed) == nil && M3NativeAskEpisode.pending(committed)?.status != .awaitingDecision)
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        let ack = try f.owner.retry()
        #expect(ack.receipt == derived.receipt && ack.proof == nil && ack.coverageExhausted)
        #expect(f.owner.unacknowledgedCommand == nil && x.source.queuedFactsForTesting.count == 1 && x.calls.calls == calls)
        try f.recordPreservation(committed, bytes: committedBytes, name: "terminal-ACK-" + mode.rawValue, command: command)
        try readers(f, "terminal-ACK-" + mode.rawValue)
        print("PROTECTED_TERMINAL_ACK:mode=\(mode.rawValue):root=\(command.operationID):request=\(try M3NativeWire.digest(command)):children=\(closeIDs):saves=\(counter.value)")
    }
    @Test("The bounded terminal call cannot write when its fresh reading has passed H",
          arguments: [M3NativeProtectedMode.automatic, .ask])
    func outsideH(_ mode: M3NativeProtectedMode) throws {
        let x = try prepare(mode), f = x.f; defer { x.p.stop(); f.close() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let box = crossing(x) { read in
            if read == 5 { f.clock.now.addTimeInterval(0.001); f.clock.seconds += 0.001 }
        }
        x.p.reconcile(); f.attachClock()
        #expect(box.fired && box.reads >= 5 && x.p.state == .blocked)
        #expect(x.p.nextWake == nil && x.scheduler.activeCount == 0)
        let command = f.owner.unacknowledgedCommand
        x.p.retry(); #expect(f.owner.unacknowledgedCommand == command && x.p.state == .blocked)
        try f.recordPreservation(before, bytes: bytes, name: "terminal-outside-" + mode.rawValue, command: command)
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(before)
        try f.record(before, name: "terminal-outside-" + mode.rawValue)
        print("PROTECTED_TERMINAL_OUTSIDE:mode=\(mode.rawValue):reads=\(box.reads):clock=\(f.clock.now.timeIntervalSinceReferenceDate):pending=\(String(describing:command?.operationID))")
    }
    func readers(_ f: NativeSessionFixture, _ name: String) throws {
        let s = try f.repository.loadSnapshot(); _ = try #require(try M3NativeReceiptAuthority.audit(s))
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) == .recoveryRequired)
        try f.record(s, name: name)
    }
    private func saves(_ f: NativeSessionFixture, _ counter: TerminalSaveCount) -> NSObjectProtocol {
        let url = f.repository.storeURL
        return NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in
            guard let context = note.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }
            counter.increment()
        }
    }
}
@MainActor final class TerminalClockBox { var reads = 0; var fired = false; var calls = 0 }
private final class TerminalSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
#endif
