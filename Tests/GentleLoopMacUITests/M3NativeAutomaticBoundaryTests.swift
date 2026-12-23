#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Auto boundary and reopen", .serialized) @MainActor
struct M3NativeAutomaticBoundaryTests {
    let base = M3NativeAskEpisodeTests(), auto = M3NativeAutomaticTests()
    @Test("Retained first Workday wake qualifies nil Actual and terminal finite coverage", arguments: ["first", "finite", "spring", "fall"])
    func finite(_ mode: String) throws {
        let date = mode == "spring" ? SelectedDayPlanDate(year: 2027, month: 3, day: 14) : mode == "fall" ? .init(year: 2027, month: 11, day: 7) : .init(year: 2027, month: 2, day: 11)
        let f = try NativeSessionFixture(first: date, startMinute: mode == "first" ? 530 : 1410,
            workdayStart: mode == "first" ? 540 : 0, workdayEnd: 1440)
        defer { f.close() }; _ = try base.enroll(f)
        let p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        if mode == "first" {
            #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == nil)
            #expect(p.nextWake?.at == (try SelectedDayPlanTime.instant(on: f.first, minute: 540, in: f.zone)))
            try base.at(f, 540); p.deadlineFired(try #require(p.nextWake))
            #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.startedAt == f.clock.now)
        } else {
            let token = try #require(p.nextWake); f.clock.seconds += f.midnight.timeIntervalSince(f.clock.now); f.clock.now = f.midnight
            p.deadlineFired(token)
            #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.workdaySnapshot?.localDayKey == f.second.storageKey)
            let next = try #require(p.nextWake); f.clock.seconds += f.end.timeIntervalSince(f.clock.now); f.clock.now = f.end
            p.deadlineFired(next)
            #expect(p.state == .needsCoverage && p.nextWake == nil && f.owner.unacknowledgedCommand == nil)
            #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == nil)
        }
        try auto.readers(f, "finite-" + mode)
    }

    @Test("Whole missed Workday closes ordinary E before current B02 or finite terminal", arguments: ["tracking", "nextday", "finite"])
    func wholeWorkday(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f); let p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot())), token = try #require(p.nextWake)
        let next = mode == "finite" ? f.end : try SelectedDayPlanTime.instant(on: mode == "tracking" ? f.first : f.second, minute: mode == "nextday" ? 620 : 1020, in: f.zone)
        f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next; p.deadlineFired(token)
        let s = try f.repository.loadSnapshot(), end = try SelectedDayPlanTime.instant(on: f.first, minute: 610, in: f.zone)
        #expect(s.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == end)
        #expect(!s.actualIntervals.contains { $0.kind == .rest && $0.workdaySnapshot?.localDayKey == f.first.storageKey })
        if mode == "nextday" {
            #expect(M3NativeAskEpisode.current(s)?.startedAt == next && M3NativeAskEpisode.current(s)?.kind == .rest && p.state == .ready)
            #expect(try M3NativeAskEpisode.claims(s).filter { $0.channel == .started }.count == 1)
        } else { #expect(s.runtime?.activeExecutionID == nil && p.state == (mode == "finite" ? .needsCoverage : .ready)) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try auto.readers(f, "whole-workday-" + mode)
    }
    @Test("Current manual matching, early window and prior committed point retain exact predecessor", arguments: ["current", "point", "too-early", "previous-end", "same-state"])
    func manual(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: mode == "previous-end" ? 620 : 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; _ = try base.enroll(f)
        if mode == "current" || mode == "point" {
            try base.at(f, 601); let original = try #require(try f.owner.automaticManual(.manualRest).receipt)
            if mode == "current" { try base.at(f, 602) }
            let result = try #require(try f.owner.automaticManual(.manualFocus).receipt)
            let current = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
            #expect(current.plannedOccurrenceID != nil && current.startedAt == f.clock.now)
            if mode == "point" {
                let point = try #require(result.effects.retiredPoints.first)
                #expect(point.original.executionID == original.activeExecutionID && point.checkpointCommitID == original.commitID)
                let child = try #require(result.effects.children.first { (try? M3NativeWire.decode(M3ActualTransition.self, $0.requestData)) != nil })
                let transition = try M3NativeWire.decode(M3ActualTransition.self, child.requestData), ended = try M3NativeWire.decode(M3ActualTransitionResult.self, child.resultData)
                #expect(transition.runtimeContext?.expectedPredecessor == .execution(point.original.executionID) && ended.endedExecutionID == point.original.executionID)
                #expect(point.openingOperationID == original.effects.children.first?.operationID)
            }
        } else if mode == "same-state" {
            try base.at(f, 601); let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.automaticManual(.manualFocus) }
            try f.recordPreservation(before, bytes: bytes, name: "auto-manual-same-state", command: f.owner.unacknowledgedCommand); return
        } else {
            if mode == "too-early" { try base.at(f, 610); _ = try f.owner.reconcileAutomaticEpisode() }
            try base.at(f, 619, second: mode == "too-early" ? 54.9 : 56)
            _ = try f.owner.automaticManual(.manualRest)
            #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.plannedOccurrenceID == nil)
        }
        try auto.readers(f, "manual-" + mode)
    }

    @Test("Final producer ACK clock/source fence and stale result preserve at-most-once", arguments: ["E", "revoke", "result"])
    func finalClock(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; let source = try base.enroll(f), box = AutoDeliveryClock()
        f.owner.holdClockForTesting {
            if box.armed { box.reads += 1 }
            if box.armed && box.reads == 7 {
                if mode == "E" { f.clock.seconds += 20 * 60; f.clock.now.addTimeInterval(20 * 60) }
                if mode == "revoke" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
            }
            return f.clock.read()
        }
        let p = try auto.producer(f) { claim in box.callbacks += 1; return .init(claimID: claim.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile(); try base.at(f, 610); box.armed = mode != "result"
        p.deadlineFired(try #require(p.nextWake))
        let s = try f.repository.loadSnapshot(), claim = try #require(try M3NativeAskEpisode.claims(s).first { $0.channel == .started })
        if mode != "result" { #expect(box.reads >= 7 && box.callbacks == 0 && !s.actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind }) }
        else {
            // K14 B: a repeat of the already-recorded Auto result for the same
            // claim is ignored with an empty publication (`receipt == nil`),
            // the order `307d1f5` set and `dispatchStop` pins. The original
            // result stays the only one for this claim with its payload, the
            // callback count stays one, and the repeat itself writes nothing.
            #expect(box.callbacks == 1)
            try base.at(f, 630)
            let results = { (s: M3DataSnapshot) in s.actionEvents.filter { event in
                event.kind == M3NativeDeliveryResult.eventKind
                    && event.payload.flatMap { try? M3NativeWire.decode(M3NativeDeliveryResult.self, $0) }?.claimID == claim.claimID } }
            let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), original = results(before)
            #expect(original.count == 1, "the original result is not recorded once (\(original.count))")
            let counter = AutoSaveCount(), url = f.repository.storeURL
            let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { notification in
                guard let c = notification.object as? NSManagedObjectContext, c.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }; counter.increment()
            }
            // The observer is removed when this scope ends, including when the
            // repeat call throws, so a failure cannot leave it registered.
            let ignored: M3NativeSessionOwner.Publication
            do {
                defer { NotificationCenter.default.removeObserver(observer) }
                ignored = try f.owner.recordDeliveryResult(.init(claimID: claim.claimID, notification: .denied, companion: .recorded))
            }
            #expect(ignored.receipt == nil && counter.value == 0 && box.callbacks == 1 && f.owner.unacknowledgedCommand == nil,
                "repeat result: receipt \(ignored.receipt != nil), saves \(counter.value), callbacks \(box.callbacks)")
            try f.recordPreservation(before, bytes: bytes, name: "auto-final-delivery-result-repeat")
            _ = try f.owner.reconcileAutomaticEpisode()
            let after = results(try f.repository.loadSnapshot())
            #expect(after == original && after.first?.payload == original.first?.payload && box.callbacks == 1,
                "after reconcile: \(after.count) results for the claim, callbacks \(box.callbacks)")
        }
        #expect(f.owner.unacknowledgedCommand == nil)
        try auto.readers(f, "final-delivery-" + mode)
    }
    @Test("Nonempty protection has no private Auto admission")
    func protection() throws {
        let f = try auto.fixture([.init(kind: .focus, start: 610, end: 640)]); defer { f.close() }
        let store = M3GentleLoopConfigurationStore(repository: f.repository), c = try #require(try store.load())
        var next = c.withNextRevision(workdayCalendar: try #require(c.workdayCalendar))
        next.protectedApplications = [.init(bundleIdentifier: "com.example.private-auto", displayName: "Private Auto")]; try store.save(next)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.unsupportedInput) { _ = try f.owner.beginOrRecover() }
        try f.recordPreservation(before, bytes: bytes, name: "auto-protected")
    }
}
@MainActor private final class AutoDeliveryClock { var reads = 0; var armed = false; var callbacks = 0 }
private final class AutoSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
}
#endif
