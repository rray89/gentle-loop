#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B02 private Lab boundary caller") @MainActor
struct M3DayBoundaryLabTests {
    @Test("Lab scenarios use native commits and revoke old callbacks", arguments: M3DayBoundaryLabScenario.allCases)
    func scenario(_ example: M3DayBoundaryLabScenario) throws {
        let session = try M3DayBoundaryLabSession.openIsolated(example)
        defer { session.close() }
        let oldID = try #require(session.currentActual?.executionID)
        let oldGeneration = session.deadlineGeneration
        let oldRest = session.restPresentationExecutionID
        try session.advance(to: session.midnight)
        #expect(session.deadlineGeneration > oldGeneration)
        #expect(session.currentActual?.executionID != oldID)
        #expect(session.currentActual?.workdaySnapshot?.localDayKey == session.authority.nextDay.storageKey)
        #expect(session.snapshot.actualIntervals.first { $0.executionID == oldID }?.endedAt == session.midnight)
        if let oldRest { #expect(session.invalidatedRestExecutionID == oldRest) }
        try session.fireOldDeadline()
        if session.oldPendingToken != nil { try session.tryOldPendingStart() }
        if session.oldAction != nil { try session.tryOldPresentedAction() }
        try session.selectDay(session.authority.nextDay)
        #expect(session.currentStatus != nil)
        #expect(session.goals?.plannedFocusSeconds == (example.kind == .focus ? 3_600 : 0))
        if example != .away { try session.replayBoundary() }
        try session.advance(seconds: 60)
        if example == .away {
            #expect(session.snapshot.lifecycleIntervals.count == 1)
            try session.returnFromAway()
            #expect(session.snapshot.lifecycleIntervals.first?.endedAt == session.now)
        }
        try session.authority.repository.validate()
    }

    @Test("Unacknowledged boundary withholds status and retains exact command", arguments: [false, true])
    func fault(afterCommit: Bool) throws {
        let session = try M3DayBoundaryLabSession.openIsolated(.idlePending)
        defer { session.close() }
        let before = session.snapshot
        try session.failNextBoundary(afterCommit: afterCommit)
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try session.advance(to: session.midnight) }
        #expect(session.currentStatus == nil)
        #expect(session.waitingForRetry)
        #expect(session.snapshot == before)
        let retained = try #require(session.failedCommand)
        let durable = try session.authority.repository.loadSnapshot()
        #expect((durable == before) == !afterCommit)
        try session.retryBoundary()
        #expect(session.lastBoundaryCommand == retained)
        #expect(session.currentStatus != nil)
        #expect(!session.waitingForRetry)
        if afterCommit { #expect(session.snapshot == durable) }
        try session.replayBoundary()
        try session.fireOldDeadline()
        try session.tryOldPendingStart()
    }
}
#endif
