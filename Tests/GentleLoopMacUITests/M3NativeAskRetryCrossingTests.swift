#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// An unanswered Ask owes one final retry. A wake whose reads cross that
/// retry instant must keep it due and issue it once.
@Suite("Ask final retry across one wake", .serialized) @MainActor
struct M3NativeAskRetryCrossingTests {
    private func finalRetries(_ f: NativeSessionFixture) throws -> Int {
        try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).filter { $0.channel == .finalRetry }.count
    }

    /// `crossingRead` is the owner read at which the clock passes the retry
    /// instant, 11 ms after the wake began; 0 starts the wake just past it.
    @Test("An Ask issues its final retry once whichever of a wake's reads crosses its instant", arguments: 0...4)
    func finalRetryCrossedWithinOneWake(crossingRead: Int) async throws {
        let helpers = M3NativeAskEpisodeTests()
        let f = try helpers.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630),
            .init(kind: .focus, start: 640, end: 660)])
        defer { f.close() }
        let life = try helpers.enroll(f)
        defer { withExtendedLifetime(life) {} }
        try helpers.at(f, 610)
        _ = try f.owner.reconcileAskEpisode()
        let scheduler = AutomaticScheduler()
        let producer = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { producer.stop() }
        producer.reconcile()
        try #require(producer.nextWake?.kind == .retry)
        let wake = try #require(scheduler.handles.last)
        try helpers.at(f, 615, second: crossingRead == 0 ? 0.001 : -0.011)
        var reads = 0
        f.owner.holdClockForTesting {
            reads += 1
            if reads == crossingRead {
                f.clock.now.addTimeInterval(0.012)
                f.clock.seconds += 0.012
            }
            return f.clock.read()
        }
        await wake.fire()
        f.attachClock()
        if try finalRetries(f) == 0 {
            #expect(crossingRead > 0)
            let owed = try #require(producer.nextWake)
            #expect(owed.kind == .retry, "owed retry \(owed)")
            if owed.at > f.clock.now { f.clock.seconds += owed.at.timeIntervalSince(f.clock.now); f.clock.now = owed.at }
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
}
#endif
