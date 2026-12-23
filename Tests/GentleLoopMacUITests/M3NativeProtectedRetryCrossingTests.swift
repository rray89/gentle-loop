#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// An Ask hidden while a protected app was frontmost and then restored still
/// owes one final retry. A wake whose reads cross that retry instant must
/// keep it due and issue it once.
@Suite("Restored Ask final retry across one wake", .serialized) @MainActor
struct M3NativeProtectedRetryCrossingTests {
    private func finalRetries(_ f: NativeSessionFixture) throws -> Int {
        try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).filter { $0.channel == .finalRetry }.count
    }

    @Test("The final retry is issued once whether or not the wake's reads cross its instant", arguments: [false, true])
    func finalRetryCrossedWithinOneWake(earlyFirstRead: Bool) async throws {
        let scenario = M3NativeProtectedRestTests()
        let f = try scenario.fixture(.ask)
        defer { f.close() }
        let (life, source) = try scenario.enroll(f, mode: .ask, bundle: "com.example.other")
        defer { withExtendedLifetime((life, source)) {} }
        let advance = scenario.helpers.at
        try advance(f, 610, 0)
        _ = try f.owner.reconcileProtectedRest()
        try advance(f, 611, 0)
        source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
        _ = try f.owner.receiveProtectionSources()
        source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        _ = try f.owner.receiveProtectionSources()
        try advance(f, 611, 5)
        _ = try f.owner.reconcileProtectedRest()
        let scheduler = AutomaticScheduler()
        let producer = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { producer.stop() }
        producer.reconcile()
        let token = try #require(producer.nextWake)
        try #require(token.kind == .retry)
        let handle = try #require(scheduler.handles.last)
        // The early case reads 11 ms before the retry instant, then 1 ms after.
        try advance(f, 615, earlyFirstRead ? -0.011 : 0.001)
        let box = TerminalClockBox()
        f.owner.holdClockForTesting {
            box.reads += 1
            if earlyFirstRead && box.reads == 3 {
                f.clock.now.addTimeInterval(0.012)
                f.clock.seconds += 0.012
            }
            return f.clock.read()
        }
        await handle.fire()
        f.attachClock()
        if earlyFirstRead {
            #expect(try finalRetries(f) == 0)
            let owed = try #require(producer.nextWake)
            #expect(owed.kind == .retry && owed.at <= f.clock.now, "owed retry \(owed)")
            let follow = try #require(scheduler.handles.last)
            await follow.fire()
        }
        #expect(try finalRetries(f) == 1)
        // The next wake is a later edge; firing it issues no second retry.
        let next = try #require(producer.nextWake)
        #expect(next.kind != .retry && next.at > f.clock.now, "next \(next)")
        let later = try #require(scheduler.handles.last)
        f.clock.seconds += next.at.timeIntervalSince(f.clock.now); f.clock.now = next.at
        await later.fire()
        #expect(try finalRetries(f) == 1)
    }

    @Test("An Ask never hidden by protection issues its final retry once when a wake's reads cross its instant", arguments: [false, true])
    func unprotectedAskRetryCrossedWithinOneWake(earlyFirstRead: Bool) async throws {
        let scenario = M3NativeProtectedRestTests()
        let f = try scenario.fixture(.ask)
        defer { f.close() }
        let sources = try scenario.enroll(f, mode: .ask, bundle: "com.example.other")
        defer { withExtendedLifetime(sources) {} }
        try scenario.helpers.at(f, 610, second: 0)
        _ = try f.owner.reconcileProtectedRest()
        let scheduler = AutomaticScheduler()
        let producer = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { producer.stop() }
        producer.reconcile()
        try #require(producer.nextWake?.kind == .retry)
        let wake = try #require(scheduler.handles.last)
        try scenario.helpers.at(f, 615, second: earlyFirstRead ? -0.011 : 0.001)
        let box = TerminalClockBox()
        f.owner.holdClockForTesting {
            box.reads += 1
            if earlyFirstRead && box.reads == 3 {
                f.clock.now.addTimeInterval(0.012)
                f.clock.seconds += 0.012
            }
            return f.clock.read()
        }
        await wake.fire()
        f.attachClock()
        let audit = try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot()))
        #expect(audit.context.protection != nil && audit.context.protection?.episode == nil)
        if earlyFirstRead {
            #expect(try finalRetries(f) == 0)
            let owed = try #require(producer.nextWake)
            #expect(owed.kind == .retry && owed.at <= f.clock.now, "owed retry \(owed)")
            let follow = try #require(scheduler.handles.last)
            await follow.fire()
        }
        #expect(try finalRetries(f) == 1)
        let next = try #require(producer.nextWake)
        #expect(next.kind != .retry && next.at > f.clock.now, "next \(next)")
        let later = try #require(scheduler.handles.last)
        f.clock.seconds += next.at.timeIntervalSince(f.clock.now); f.clock.now = next.at
        await later.fire()
        #expect(try finalRetries(f) == 1)
    }

    @Test("No retry wake is owed at or after the occurrence end, hidden-and-restored or never hidden", arguments: [false, true])
    func noRetryWakeAtOccurrenceEnd(restored: Bool) throws {
        let scenario = M3NativeProtectedRestTests()
        let f = try scenario.fixture(.ask)
        defer { f.close() }
        let (life, source) = try scenario.enroll(f, mode: .ask, bundle: "com.example.other")
        defer { withExtendedLifetime((life, source)) {} }
        try scenario.helpers.at(f, 610, second: 0)
        _ = try f.owner.reconcileProtectedRest()
        if restored {
            try scenario.helpers.at(f, 611, second: 0)
            source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
            _ = try f.owner.receiveProtectionSources()
            source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
            _ = try f.owner.receiveProtectionSources()
            try scenario.helpers.at(f, 611, second: 5)
            _ = try f.owner.reconcileProtectedRest()
        }
        let snapshot = try f.repository.loadSnapshot()
        let audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let pending = try #require(try M3NativeAskEpisode.pending(snapshot)?.askFirst)
        #expect((audit.context.protection?.episode != nil) == restored)
        let end = pending.occurrenceEndsAt
        let before = try M3NativeProtectedRest.nextWake(snapshot, audit: audit, at: end.addingTimeInterval(-0.001), generation: 1)
        #expect(before?.kind == .retry && before?.at == end.addingTimeInterval(-0.001))
        for at in [end, end.addingTimeInterval(1)] {
            let wake = try M3NativeProtectedRest.nextWake(snapshot, audit: audit, at: at, generation: 1)
            #expect(wake?.kind != .retry && (wake.map { $0.at > at } ?? true), "at \(at): \(String(describing: wake))")
        }
    }
}
#endif
