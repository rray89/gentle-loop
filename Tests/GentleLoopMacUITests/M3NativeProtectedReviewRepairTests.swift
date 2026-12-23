#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Protected Rest review repairs", .serialized) @MainActor
struct M3NativeProtectedReviewRepairTests {
    let protected = M3NativeProtectedRestTests()
    let helpers = M3NativeAskEpisodeTests()

    @Test("Exact, late and wholly missed next Focus close the predecessor at the same frontier",
          arguments: [M3NativeProtectedMode.automatic, .ask], [640, 645, 670])
    func nextFocus(_ mode: M3NativeProtectedMode, _ minute: Int) throws {
        let f = try protected.fixture(mode); defer { f.close() }; _ = try protected.enroll(f, mode: mode)
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, minute)
        let saves = ProtectedRepairSaveCount(), observer = observeSaves(f, saves)
        let publication = try f.owner.reconcileProtectedRest()
        NotificationCenter.default.removeObserver(observer)
        let snapshot = publication.snapshot, audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let edge = try SelectedDayPlanTime.instant(on: f.first, minute: 640, in: f.zone)
        let current = try #require(M3NativeAskEpisode.current(snapshot))
        #expect(snapshot.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == edge)
        #expect(current.kind == (minute < 660 ? .focus : .idle) && current.startedAt == f.clock.now)
        #expect(current.executionID != old.executionID && snapshot.actualIntervals.count == 2)
        #expect((current.plannedOccurrenceID != nil) == (minute < 660))
        #expect(audit.context.protection?.episode == nil && publication.receipt?.effects.retiredPoints.isEmpty == true)
        #expect(saves.value == 1 && f.owner.unacknowledgedCommand == nil)
        let outcomes = try M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents)
        #expect(outcomes.count == 1 && outcomes[0].1.kind == .suppressedByProtectedApp && outcomes[0].1.resolvedAt == edge)
        print("PROTECTED_REPAIR_NEXT_FOCUS:mode=\(mode.rawValue):minute=\(minute):edge=\(edge.timeIntervalSinceReferenceDate):old=\(old.executionID):new=\(current.executionID):start=\(current.startedAt.timeIntervalSinceReferenceDate):saves=\(saves.value):root=\(audit.latest.command.operationID)")
        try protected.readers(f, "repair-next-focus-\(mode.rawValue)-\(minute)")
    }

    @Test("Late exact close remains atomic and lost durable ACK retains the frozen request",
          arguments: [M3NativeProtectedMode.automatic, .ask])
    func lateCloseRollbackAndACK(_ mode: M3NativeProtectedMode) throws {
        let f = try protected.fixture(mode); defer { f.close() }; let (_, source) = try protected.enroll(f, mode: mode)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest(); try helpers.at(f, 645)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), audit = try #require(try M3NativeReceiptAuthority.audit(before))
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileProtectedRest() }
        let command = try #require(f.owner.unacknowledgedCommand)
        let derived = try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
        let batch = try #require(derived.batch)
        let closeID = try #require(derived.receipt.effects.children.first { child in
            batch.steps.contains { step in
                if case let .scheduledEnd(value) = step { return value.operationID == child.operationID }
                return false
            }
        }?.operationID)
        try f.recordPreservation(before, bytes: bytes, name: "repair-late-first-" + mode.rawValue, command: command)
        for fault in [CoreDataM3DataRepository.NativeSessionFault.afterOwnedChild(closeID), .beforeSave] {
            f.repository.failNativeSessionForTesting(fault)
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
            #expect(f.owner.unacknowledgedCommand == command)
            try f.recordPreservation(before, bytes: bytes, name: "repair-late-\(mode.rawValue)-\(fault)", command: command)
        }
        let saves = ProtectedRepairSaveCount(), observer = observeSaves(f, saves)
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
        NotificationCenter.default.removeObserver(observer); #expect(saves.value == 1)
        let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes()
        source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        #expect(try f.owner.retry().receipt == derived.receipt)
        #expect(f.owner.unacknowledgedCommand == nil && source.queuedFactsForTesting.count == 1)
        try f.recordPreservation(committed, bytes: committedBytes, name: "repair-late-ACK-" + mode.rawValue, command: command)
        print("PROTECTED_REPAIR_ACK:mode=\(mode.rawValue):root=\(command.operationID):request=\(try M3NativeWire.digest(command)):closeChild=\(closeID):saves=\(saves.value)")
        try protected.readers(f, "repair-late-ACK-" + mode.rawValue)
    }

    @Test("Final qualified crossing retains one owed wake, which consumes either Focus or adjacent-Rest resolution",
          arguments: [M3NativeProtectedMode.automatic, .ask], [false, true])
    func finalClockWake(_ mode: M3NativeProtectedMode, _ adjacent: Bool) async throws {
        let policy: SelectedDayPlanStartPolicy = mode == .automatic ? .automatic : .askFirst
        let blocks: [M3NativeAskEpisodeTests.Block]? = adjacent ? [
            .init(kind: .focus, start: 540, end: 610, policy: policy), .init(kind: .rest, start: 610, end: 630, policy: policy),
            .init(kind: .rest, start: 630, end: 650, policy: policy), .init(kind: .focus, start: 650, end: 670, policy: policy)] : nil
        let f = try protected.fixture(mode, blocks: blocks); defer { f.close() }; _ = try protected.enroll(f, mode: mode)
        let scheduler = AutomaticScheduler(), p = try producer(f, mode, scheduler); defer { p.stop() }; p.reconcile()
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try helpers.at(f, 610); p.reconcile(); try helpers.at(f, 628); p.reconcile()
        let minute = adjacent ? 630 : 640
        try helpers.at(f, minute - 1, second: 59); p.reconcile()
        let edge = try SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone)
        #expect(p.state == .ready && p.nextWake?.at == edge && scheduler.activeCount == 1)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), box = ProtectedRepairClockBox()
        f.owner.holdClockForTesting {
            box.reads += 1
            if box.reads == 3 { box.fired = true; f.clock.now = edge; f.clock.seconds += 1 }
            return f.clock.read()
        }
        p.reconcile(); f.attachClock()
        let owed = try #require(p.nextWake), a = try #require(try M3NativeReceiptAuthority.audit(before))
        #expect(box.fired && p.state == .ready && scheduler.activeCount == 1)
        #expect(owed.at == edge && owed.kind == .structural && owed.reminder == nil && owed.commitID == a.latest.command.frameID)
        #expect(try !M3NativeTemporalFrontier.current(before, prior: a.latest, at: edge, context: a.context))
        try f.recordPreservation(before, bytes: bytes, name: "repair-crossing-\(mode.rawValue)-\(adjacent)")
        try f.record(before, name: "repair-owed-\(mode.rawValue)-\(adjacent)")
        await (try #require(scheduler.handles.last)).fire()
        let after = try f.repository.loadSnapshot(), nextAudit = try #require(try M3NativeReceiptAuthority.audit(after))
        #expect(p.state == .ready && scheduler.activeCount == 1 && (p.nextWake?.at ?? edge) > edge)
        #expect(try M3NativeTemporalFrontier.current(after, prior: nextAudit.latest, at: edge, context: nextAudit.context))
        #expect(f.owner.unacknowledgedCommand == nil)
        if adjacent {
            #expect(M3NativeAskEpisode.current(after)?.executionID == old.executionID)
            #expect(nextAudit.context.protection?.episode?.occurrence.startsAt == edge)
        } else {
            #expect(after.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == edge)
            #expect(M3NativeAskEpisode.current(after)?.startedAt == edge && M3NativeAskEpisode.current(after)?.executionID != old.executionID)
            #expect(nextAudit.context.protection?.episode == nil)
        }
        let saved = try f.bytes(); p.deadlineFired(owed); p.reconcile()
        try f.recordPreservation(after, bytes: saved, name: "repair-consumed-\(mode.rawValue)-\(adjacent)")
        #expect(scheduler.activeCount == 1 && (p.nextWake?.at ?? edge) > edge)
        print("PROTECTED_REPAIR_WAKE:mode=\(mode.rawValue):adjacent=\(adjacent):reads=\(box.reads):owed=\(owed.at.timeIntervalSinceReferenceDate):commit=\(owed.commitID):consumedRoot=\(nextAudit.latest.command.operationID):future=\(String(describing:p.nextWake?.at.timeIntervalSinceReferenceDate))")
        try protected.readers(f, "repair-consumed-\(mode.rawValue)-\(adjacent)")
    }

    @Test("Stop during installation cancels the newly retained due handle")
    func dueWakeStop() throws {
        let f = try protected.fixture(); defer { f.close() }; _ = try protected.enroll(f)
        let scheduler = AutomaticScheduler(), p = try producer(f, .automatic, scheduler); defer { p.stop() }; p.reconcile()
        try helpers.at(f, 610); p.reconcile(); try helpers.at(f, 628); p.reconcile(); try helpers.at(f, 639, second: 59)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), box = ProtectedRepairClockBox()
        f.owner.holdClockForTesting {
            box.reads += 1
            if box.reads == 3 { box.fired = true; f.clock.now.addTimeInterval(1); f.clock.seconds += 1 }
            return f.clock.read()
        }
        scheduler.onSchedule = { _ in p.stop() }; p.reconcile(); f.attachClock()
        #expect(box.fired && p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
        p.reconcile(); p.retry(); p.sourceDidChange()
        try f.recordPreservation(before, bytes: bytes, name: "repair-due-wake-stop")
        try protected.readers(f, "repair-due-wake-stop")
    }

    func producer(_ f: NativeSessionFixture, _ mode: M3NativeProtectedMode, _ scheduler: AutomaticScheduler) throws -> M3NativeAskProducer {
        let recorder: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        return try mode == .automatic
            ? .makeAutomaticForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
            : .makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
    }
    private func observeSaves(_ f: NativeSessionFixture, _ counter: ProtectedRepairSaveCount) -> NSObjectProtocol {
        let url = f.repository.storeURL
        return NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in
            guard let context = note.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }
            counter.increment()
        }
    }
}
@MainActor private final class ProtectedRepairClockBox { var reads = 0; var fired = false }
private final class ProtectedRepairSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
#endif
