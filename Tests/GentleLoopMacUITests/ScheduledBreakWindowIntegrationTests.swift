#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@MainActor
@Suite("Scheduled Rest window handoff", .serialized)
struct ScheduledBreakWindowIntegrationTests {
    @MainActor
    final class Windows: BreakPresentationCoordinating {
        var presentedPhaseID: UUID?
        var opened: [UUID] = []
        var closed: [UUID] = []

        func present(phaseID: UUID) {
            opened.append(phaseID)
            presentedPhaseID = phaseID
        }

        func reconcile() {}

        func dismiss(restoreFocus: Bool) {
            if let presentedPhaseID { closed.append(presentedPhaseID) }
            presentedPhaseID = nil
        }
    }

    @Test("An existing ordinary session must be handed over before native execution can start")
    func ordinarySessionHandover() throws {
        let fixture = try NativeSessionFixture()
        defer { fixture.close() }
        let initial = SessionState(activeIntent: nil, automation: .running, completedIntents: [],
                                   routineCompletedFocusCount: 0, commandResultsByID: [:])
        let legacy = try SessionPersistenceCoordinator.open(
            fileStore: M3SessionSnapshotStore(repository: fixture.repository),
            initialState: initial, launchReading: fixture.clock.read(),
            timeZoneIdentifier: fixture.zone.identifier, makeID: UUID.init)
        let before = try fixture.repository.loadSnapshot()
        #expect(before.runtime?.session != nil)
        #expect(throws: M3NativeSessionError.unsupportedInput) { try fixture.owner.beginOrRecover() }
        #expect(try fixture.repository.loadSnapshot() == before)
        withExtendedLifetime(legacy) {}
    }

    @Test("The candidate stops after the first workday even with a plan saved for tomorrow")
    func tomorrowNeedsNewCoverage() throws {
        let rig = try M3NativeGlobalPolicyTests.Rig()
        defer { rig.close() }
        let windows = Windows()
        rig.producer.attachBreakWindows(windows)
        _ = try rig.policy(.automatic)
        try rig.at(1020)
        rig.producer.reconcile()
        let tomorrow = try SelectedDayPlanTime.instant(on: rig.f.second, minute: 610, in: rig.f.zone)
        rig.f.clock.seconds += tomorrow.timeIntervalSince(rig.f.clock.now)
        rig.f.clock.now = tomorrow
        rig.producer.reconcile()
        #expect(try rig.snapshot().plannedOccurrences.contains { $0.dateKey == rig.f.second.storageKey })
        #expect(rig.producer.state == .needsCoverage)
        #expect(rig.producer.nextWake == nil)
        #expect(windows.opened.isEmpty)
    }

    @Test("Skipping an Ask never opens a break window")
    func skip() throws {
        let rig = try M3NativeGlobalPolicyTests.Rig()
        defer { rig.close() }
        let windows = Windows()
        rig.producer.attachBreakWindows(windows)
        _ = try rig.policy(.askFirst)
        try rig.at(610)
        rig.producer.reconcile()
        let pending = try #require(try rig.f.owner.pendingToken())
        try rig.producer.action(.skip(pending))
        try rig.at(611)
        rig.producer.reconcile()
        #expect(windows.opened.isEmpty)
    }

    @Test("Detaching a window closes it and a later read cannot reopen the same break")
    func reattachDuringBreak() throws {
        let rig = try M3NativeGlobalPolicyTests.Rig()
        defer { rig.close() }
        let first = Windows()
        rig.producer.attachBreakWindows(first)
        _ = try rig.policy(.automatic)
        try rig.at(610)
        rig.producer.reconcile()
        let opened = try #require(first.presentedPhaseID)
        let replacement = Windows()
        rig.producer.attachBreakWindows(replacement)
        rig.producer.reconcile()
        #expect(first.closed == [opened])
        #expect(replacement.opened.isEmpty)
        #expect(try rig.f.owner.currentPublication().newScheduledBreakScreenID == nil)
    }

    @Test("A scheduled Rest opens exactly once and closes at its authored end", arguments: [false, true])
    func scheduledRest(automatic: Bool) throws {
        let rig = try M3NativeGlobalPolicyTests.Rig()
        defer { rig.close() }
        let windows = Windows()
        rig.producer.attachBreakWindows(windows)
        _ = try rig.policy(automatic ? .automatic : .askFirst)
        try rig.at(610)
        rig.producer.reconcile()
        if !automatic {
            #expect(windows.opened.isEmpty)
            let token = try #require(try rig.f.owner.pendingToken())
            try rig.at(611)
            try rig.producer.action(.start(token))
        }
        let active = try #require(try M3NativeAskEpisode.current(rig.snapshot()))
        #expect(active.kind == .rest)
        #expect(windows.opened == [active.executionID])
        try rig.at(629, second: 59)
        rig.producer.reconcile()
        #expect(windows.presentedPhaseID == active.executionID)
        try rig.at(630)
        rig.producer.reconcile()
        #expect(windows.closed == [active.executionID])
        #expect(windows.presentedPhaseID == nil)
        #expect(windows.opened.count == 1)
    }
}
#endif
