#if DEBUG
import AppKit
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A16 Away lifecycle") @MainActor
struct M3AwayLifecycleTests {
    @Test("Focus, Rest and Idle return as fresh current-time Actual intervals")
    func currentTimeRecoveryForNativeStates() throws {
        let fixture = try AwayFixture()
        defer { fixture.remove() }
        let session = fixture.session
        try session.loadAwayLifecycleSample(focusWithPending: false)
        let plans = session.snapshot.plannedOccurrences
        let focusPlan = try #require(plans.first { $0.kind == .focus })
        let restPlan = try #require(plans.first { $0.kind == .rest })

        let start = TemporalLabFoundationSample.start
        let focusStart = try session.prepareRuntimeAction(
            .manualSwitch(target: .focus, plannedOccurrenceID: focusPlan.occurrenceID)
        )
        _ = try session.applyRuntimeAction(focusStart)
        let initialFocusID = try #require(session.snapshot.actualIntervals.last?.executionID)
        session.clock.jump(to: start.addingTimeInterval(15 * 60))
        #expect(try ConfigurationM3AwayPlanSelector(repository: fixture.repository)
            .selection(at: session.clock.read().wallTime)?.kind == .focus)
        try session.changeAwayReason(.locked, isActive: true)
        let firstLifecycleID = try #require(session.snapshot.lifecycleIntervals.first?.intervalID)
        session.clock.jump(to: start.addingTimeInterval(20 * 60))
        try session.changeAwayReason(.locked, isActive: false)
        let recoveredFocus = try #require(session.snapshot.actualIntervals.last)
        #expect(recoveredFocus.kind == .focus)
        #expect(recoveredFocus.plannedOccurrenceID == focusPlan.occurrenceID)
        #expect(recoveredFocus.executionID != initialFocusID)
        #expect(recoveredFocus.startedAt == start.addingTimeInterval(20 * 60))

        session.clock.jump(to: start.addingTimeInterval(60 * 60))
        let restStart = try session.prepareRuntimeAction(
            .manualSwitch(target: .rest, plannedOccurrenceID: restPlan.occurrenceID)
        )
        _ = try session.applyRuntimeAction(restStart)
        let initialRestID = try #require(session.snapshot.actualIntervals.last?.executionID)
        session.clock.jump(to: start.addingTimeInterval(62 * 60))
        try session.changeAwayReason(.displaySleeping, isActive: true)
        session.clock.jump(to: start.addingTimeInterval(68 * 60))
        try session.changeAwayReason(.displaySleeping, isActive: false)
        let recoveredRest = try #require(session.snapshot.actualIntervals.last)
        #expect(recoveredRest.kind == .rest)
        #expect(recoveredRest.plannedOccurrenceID == restPlan.occurrenceID)
        #expect(recoveredRest.executionID != initialRestID)
        #expect(recoveredRest.startedAt == start.addingTimeInterval(68 * 60))

        session.clock.jump(to: start.addingTimeInterval(70 * 60))
        let idleStart = try session.prepareRuntimeAction(
            .syncTrackedState(target: .idle, plannedOccurrenceID: nil)
        )
        _ = try session.applyRuntimeAction(idleStart)
        let initialIdleID = try #require(session.snapshot.actualIntervals.last?.executionID)
        session.clock.jump(to: start.addingTimeInterval(72 * 60))
        try session.changeAwayReason(.switchedAwayFromThisSession, isActive: true)
        session.clock.jump(to: start.addingTimeInterval(80 * 60))
        try session.changeAwayReason(.switchedAwayFromThisSession, isActive: false)
        let recoveredIdle = try #require(session.snapshot.actualIntervals.last)
        #expect(recoveredIdle.kind == .idle)
        #expect(recoveredIdle.plannedOccurrenceID == nil)
        #expect(recoveredIdle.executionID != initialIdleID)
        #expect(recoveredIdle.startedAt == start.addingTimeInterval(80 * 60))

        #expect(session.snapshot.lifecycleIntervals.count == 3)
        #expect(session.snapshot.lifecycleIntervals.allSatisfy { $0.endedAt != nil })
        #expect(session.snapshot.lifecycleIntervals.first?.intervalID == firstLifecycleID)
        #expect(session.snapshot.actualIntervals.filter { $0.kind == .away }.count == 3)
        #expect(session.snapshot.runtime?.activeExecutionID == recoveredIdle.executionID)
    }

    @Test("Away spans untracked time with two Actual slices and no plan catch-up")
    func trackingIntersectionAcrossWorkdays() throws {
        let fixture = try AwayFixture()
        defer { fixture.remove() }
        let session = fixture.session
        try session.loadAwayLifecycleSample(focusWithPending: false)
        let start = TemporalLabFoundationSample.start
        let focusPlan = try #require(session.snapshot.plannedOccurrences.first { $0.kind == .focus })
        _ = try session.applyRuntimeAction(session.prepareRuntimeAction(
            .manualSwitch(target: .focus, plannedOccurrenceID: focusPlan.occurrenceID)
        ))
        let initialFocusID = try #require(session.snapshot.actualIntervals.first?.executionID)
        session.clock.jump(to: start.addingTimeInterval(7.5 * 60 * 60))
        try session.changeAwayReason(.machineSleeping, isActive: true)
        let lifeID = try #require(session.snapshot.lifecycleIntervals.first?.intervalID)

        let nextDayStart = start.addingTimeInterval(24 * 60 * 60)
        session.clock.jump(to: nextDayStart.addingTimeInterval(30 * 60))
        try session.reconcileAwayWorkdayEdges()
        let awaySlices = session.snapshot.actualIntervals.filter { $0.kind == .away }
        #expect(awaySlices.count == 2)
        #expect(awaySlices[0].startedAt == start.addingTimeInterval(7.5 * 60 * 60))
        #expect(awaySlices[0].endedAt == start.addingTimeInterval(8 * 60 * 60))
        #expect(awaySlices[1].startedAt == nextDayStart)
        #expect(awaySlices[1].endedAt == nil)
        #expect(awaySlices.allSatisfy { $0.workdaySnapshot != nil })
        #expect(session.snapshot.lifecycleIntervals.count == 1)
        #expect(session.snapshot.lifecycleIntervals.first?.intervalID == lifeID)
        #expect(session.snapshot.actualIntervals.filter { $0.kind == .focus || $0.kind == .rest }.count == 1)

        try session.changeAwayReason(.machineSleeping, isActive: false)
        let recovered = try #require(session.snapshot.actualIntervals.last)
        let secondDayFocus = try #require(session.snapshot.plannedOccurrences.first {
            $0.dateKey == "2026-09-15" && $0.kind == .focus
        })
        #expect(recovered.kind == .focus)
        #expect(recovered.plannedOccurrenceID == secondDayFocus.occurrenceID)
        #expect(recovered.startedAt == nextDayStart.addingTimeInterval(30 * 60))
        #expect(recovered.executionID != initialFocusID)
        #expect(session.snapshot.lifecycleIntervals.first?.endedAt == recovered.startedAt)
        #expect(session.snapshot.actualIntervals.filter { $0.kind == .away }.count == 2)
    }

    @Test("Positive-offset anchor timezone includes the next local Workday start")
    func trackingBoundariesUseAnchorLocalDates() throws {
        let source = try M3RuntimeActionService.makeAwayLifecycleLabSnapshot(identity: UUID())
        let sourceRuntime = try #require(source.runtime)
        let zone = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
        let rules = Weekday.allCases.map {
            WorkdayRule(
                id: UUID(), revision: 0, weekday: $0, enabled: true,
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 17, minute: 0)
            )
        }
        let configuration = GentleLoopConfiguration(
            workdayRules: rules,
            routineCadence: .recommended,
            scheduleRules: [],
            workdayCalendar: WorkdayCalendar(
                anchorTimeZoneIdentifier: zone.identifier,
                baselineRules: rules
            )
        )
        let runtime = M3RuntimeState(
            deviceID: sourceRuntime.deviceID,
            configuration: try JSONEncoder().encode(configuration),
            session: sourceRuntime.session,
            onboarding: sourceRuntime.onboarding,
            activeExecutionID: sourceRuntime.activeExecutionID,
            sessionRevision: sourceRuntime.sessionRevision
        )
        let snapshot = M3DataSnapshot(
            plannedOccurrences: source.plannedOccurrences,
            actualIntervals: source.actualIntervals,
            runtime: runtime,
            quarantine: source.quarantine,
            planDocuments: source.planDocuments,
            reminderDocuments: source.reminderDocuments,
            actionReceipts: source.actionReceipts,
            lifecycleIntervals: source.lifecycleIntervals,
            actionEvents: source.actionEvents,
            deviceIdentities: source.deviceIdentities,
            retentionState: source.retentionState,
            planProposals: source.planProposals
        )
        let selector = ConfigurationM3AwayPlanSelector(repository: ImmutableAwaySnapshotRepository(snapshot: snapshot))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let start = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 22, hour: 16, minute: 30
        )))
        let end = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 23, hour: 9, minute: 30
        )))
        let expectedStart = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 23, hour: 9, minute: 0
        )))
        let expectedEnd = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 9, day: 22, hour: 17, minute: 0
        )))

        let boundaries = try selector.trackingBoundaries(from: start, through: end)
        #expect(boundaries.count == 2)
        #expect(boundaries[0].at == expectedEnd)
        #expect(boundaries[0].startsTracking == false)
        #expect(boundaries[1].at == expectedStart)
        #expect(boundaries[1].startsTracking == true)
        #expect(boundaries[1].workday.localDayKey == "2026-09-23")
        #expect(boundaries[1].workday.timeZoneIdentifier == zone.identifier)
    }

    @Test("Pending interruption, rollback, retry and reopen preserve one lifecycle")
    func pendingInterruptionIsAtomicAndDurable() throws {
        let fixture = try AwayFixture()
        defer { fixture.remove() }
        var session = fixture.session
        try session.loadAwayLifecycleSample(focusWithPending: true)
        session.clock.jump(to: TemporalLabFoundationSample.start.addingTimeInterval(21 * 60))
        let repository = fixture.repository
        let before = try repository.loadSnapshot()
        let boundary = session.awayCoordinator.makeLabBoundary(
            change: .reasonsChanged(added: [.locked], removed: []),
            reading: session.clock.read()
        )

        repository.failNextLifecycleBoundaryForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try session.awayCoordinator.receive(boundary)
        }
        #expect(try repository.loadSnapshot() == before)

        let maybeReceipt = try session.awayCoordinator.receive(boundary)
        let receipt = try #require(maybeReceipt)
        #expect(try session.awayCoordinator.receive(boundary) == receipt)
        let after = try repository.loadSnapshot()
        let decodedPending = try M3PendingPayload.current(in: after.actionEvents)
        let pending = try #require(decodedPending)
        #expect(pending.status == .interruptedByAway)
        #expect(pending.revision == 1)
        #expect(after.actionEvents.filter { $0.kind == M3PendingPayload.eventKind }.count == 2)
        #expect(after.actualIntervals.first(where: { $0.kind == .focus })?.endedAt == boundary.reading.wallTime)
        #expect(after.actualIntervals.first(where: { $0.kind == .away && $0.endedAt == nil }) != nil)
        #expect(after.lifecycleIntervals.filter { $0.endedAt == nil }.count == 1)
        #expect(receipt.activeExecutionID == after.runtime?.activeExecutionID)

        let stale = SystemAwayBoundary(
            reading: boundary.reading,
            eventID: UUID(),
            eventStreamID: boundary.eventStreamID,
            eventOrder: boundary.eventOrder - 1,
            change: .reasonsChanged(added: [], removed: [.locked]),
            activeReasons: []
        )
        #expect(try session.awayCoordinator.receive(stale) == nil)
        #expect(try repository.loadSnapshot() == after)

        session = try fixture.reopen()
        #expect(session.awayCoordinator.activeReasons == [.locked])
        #expect(try session.awayCoordinator.receive(boundary) == receipt)
        session.clock.jump(to: TemporalLabFoundationSample.start.addingTimeInterval(30 * 60))
        try session.changeAwayReason(.locked, isActive: false)
        let recovered = try #require(session.snapshot.actualIntervals.last)
        #expect(recovered.kind == .focus)
        #expect(recovered.executionID != before.actualIntervals.first?.executionID)
        #expect(try M3PendingPayload.current(in: session.snapshot.actionEvents)?.status == .interruptedByAway)
        #expect(session.snapshot.lifecycleIntervals.first?.endedAt == recovered.startedAt)
    }

    @Test("Later-order Pending interruption returns and retries without ID collision")
    func laterOrderPendingInterruptionCanReturnAndRetry() throws {
        let fixture = try AwayFixture()
        defer { fixture.remove() }
        let session = fixture.session
        try session.loadAwayLifecycleSample(focusWithPending: true)
        let base = TemporalLabFoundationSample.start

        // The selected block becomes Rest at 10:00. This committed clock
        // reconciliation is command 1 while Pending remains awaiting.
        session.clock.jump(to: base.addingTimeInterval(61 * 60))
        let sync = session.awayCoordinator.makeLabBoundary(
            change: .timeContextChanged, reading: session.clock.read()
        )
        try session.receiveAwayBoundary(sync)
        let openRest = try #require(session.snapshot.actualIntervals.last)
        #expect(openRest.kind == .rest)
        #expect(try M3PendingPayload.current(in: session.snapshot.actionEvents)?.status == .awaitingDecision)

        // Away is command 2 (Pending's transition ID), and final return is
        // command 3. These adjacent non-first orders collided under order XOR.
        session.clock.jump(to: base.addingTimeInterval(62 * 60))
        let interruption = session.awayCoordinator.makeLabBoundary(
            change: .reasonsChanged(added: [.locked], removed: []),
            reading: session.clock.read()
        )
        let interruptionReceipt = try #require(try session.awayCoordinator.receive(interruption))
        try session.receiveAwayBoundary(interruption)
        let interrupted = try #require(try M3PendingPayload.current(in: session.snapshot.actionEvents))
        #expect(interrupted.status == .interruptedByAway)
        #expect(interrupted.revision == 1)

        session.clock.jump(to: base.addingTimeInterval(63 * 60))
        let returned = session.awayCoordinator.makeLabBoundary(
            change: .reasonsChanged(added: [], removed: [.locked]),
            reading: session.clock.read()
        )
        let returnReceipt = try #require(try session.awayCoordinator.receive(returned))
        try session.receiveAwayBoundary(returned)
        let afterReturn = try fixture.repository.loadSnapshot()
        let recoveredRest = try #require(afterReturn.actualIntervals.last)
        #expect(recoveredRest.kind == .rest)
        #expect(recoveredRest.executionID != openRest.executionID)
        #expect(recoveredRest.startedAt == returned.reading.wallTime)
        #expect(afterReturn.lifecycleIntervals.first?.endedAt == returned.reading.wallTime)
        #expect(try M3PendingPayload.current(in: afterReturn.actionEvents)?.status == .interruptedByAway)

        #expect(try session.awayCoordinator.receive(interruption) == interruptionReceipt)
        #expect(try session.awayCoordinator.receive(returned) == returnReceipt)
        #expect(try fixture.repository.loadSnapshot() == afterReturn)
    }

    @Test("Definite monitor signals stay typed, nested and ordered across uncertain wake")
    func monitorDefiniteReasonStream() async throws {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let system = NotificationCenter()
        let lockState = AwayLockState(nil)
        let clock = AwayClockSource()
        let monitor = SystemDeadlinePresenceMonitor(
            workspaceCenter: workspace,
            distributedCenter: distributed,
            systemCenter: system,
            queryScreenLockState: { lockState.value },
            readClock: clock.read
        )
        var boundaries: [SystemAwayBoundary] = []
        monitor.onAwayBoundary = { boundaries.append($0) }
        #expect(monitor.activeAwayReasons.isEmpty)

        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        await monitor.waitForPendingPresenceBoundaries()
        #expect(boundaries.count == 1)
        #expect(boundaries[0].activeReasons == [.locked])

        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        lockState.value = nil
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        await monitor.waitForPendingPresenceBoundaries()
        #expect(boundaries.last?.activeReasons == [.locked, .machineSleeping])

        lockState.value = false
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        await monitor.waitForPendingPresenceBoundaries()
        #expect(boundaries.last?.activeReasons == [.displaySleeping, .switchedAwayFromThisSession])

        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        system.post(name: Notification.Name.NSSystemClockDidChange, object: nil)
        await monitor.waitForPendingPresenceBoundaries()
        #expect(boundaries.last?.change == .timeContextChanged)
        #expect(boundaries.last?.activeReasons.isEmpty == true)
        #expect(boundaries.map(\.eventOrder) == Array(1...UInt64(boundaries.count)))
        #expect(Set(boundaries.map(\.eventStreamID)).count == 1)
        #expect(boundaries.allSatisfy { $0.reading.wallTime == clock.value.wallTime })
    }

    @Test("Notification-center callback enters and exits the same Lab coordinator path")
    func genuineNotificationAdapterPersistsLifecycle() async throws {
        let fixture = try AwayFixture()
        defer { fixture.remove() }
        let session = fixture.session
        try session.loadAwayLifecycleSample(focusWithPending: false)
        let focus = try #require(session.snapshot.plannedOccurrences.first { $0.kind == .focus })
        _ = try session.applyRuntimeAction(session.prepareRuntimeAction(
            .manualSwitch(target: .focus, plannedOccurrenceID: focus.occurrenceID)
        ))

        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let system = NotificationCenter()
        let monitor = SystemDeadlinePresenceMonitor(
            workspaceCenter: workspace,
            distributedCenter: distributed,
            systemCenter: system,
            queryScreenLockState: { false },
            readClock: { session.clock.read() }
        )
        var callbackError: (any Error)?
        let coordinator = session.awayCoordinator
        monitor.onAwayBoundary = { boundary in
            do { try session.receiveAwayBoundary(boundary) }
            catch { callbackError = error }
        }

        session.clock.jump(to: TemporalLabFoundationSample.start.addingTimeInterval(60))
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        await monitor.waitForPendingPresenceBoundaries()
        #expect(callbackError == nil)
        #expect(session.snapshot.runtime?.activeExecutionID == session.snapshot.actualIntervals.first(
            where: { $0.kind == .away && $0.endedAt == nil }
        )?.executionID)
        #expect(session.snapshot.lifecycleIntervals.filter { $0.endedAt == nil }.count == 1)

        session.clock.jump(to: TemporalLabFoundationSample.start.addingTimeInterval(5 * 60))
        distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        await monitor.waitForPendingPresenceBoundaries()
        #expect(callbackError == nil)
        #expect(coordinator.activeReasons.isEmpty)
        #expect(session.snapshot.lifecycleIntervals.first?.endedAt == session.clock.read().wallTime)
        #expect(session.snapshot.actualIntervals.last?.kind == .focus)
        #expect(session.snapshot.actualIntervals.last?.executionID != focus.occurrenceID)
    }
}

@MainActor
private final class AwayFixture {
    let root: URL
    let storage: TemporalLabStorage
    let clockSource: AwayClockSource
    let clock: TemporalLabClock
    var repository: CoreDataM3DataRepository
    var session: TemporalLabSession

    init() throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a16-" + UUID().uuidString)
        let storage = try TemporalLabStorage(root: root)
        let repository = try CoreDataM3DataRepository.open(storeURL: storage.repositoryURL)
        let clockSource = AwayClockSource()
        let clock = TemporalLabClock(source: clockSource.read)
        let session = try TemporalLabSession(storage: storage, repository: repository, clock: clock)
        self.root = root
        self.storage = storage
        self.repository = repository
        self.clockSource = clockSource
        self.clock = clock
        self.session = session
    }

    func reopen() throws -> TemporalLabSession {
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: storage.repositoryURL)
        session = try TemporalLabSession(storage: storage, repository: repository, clock: clock)
        return session
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

private struct ImmutableAwaySnapshotRepository: M3DataRepository {
    let snapshot: M3DataSnapshot

    func loadSnapshot() throws -> M3DataSnapshot { snapshot }
    func install(_ snapshot: M3DataSnapshot) throws { throw M3DataRepositoryError.storeUnavailable }
    func transitionActual(_ transition: M3ActualTransition) throws -> M3ActualTransitionResult {
        throw M3DataRepositoryError.storeUnavailable
    }
    func validate() throws {}
}

@MainActor
private final class AwayClockSource {
    var value = ClockReading(
        wallTime: TemporalLabFoundationSample.start,
        continuousTime: .init(scopeID: UUID(), seconds: 1_000)
    )

    func read() -> ClockReading { value }
}

@MainActor
private final class AwayLockState {
    var value: Bool?
    init(_ value: Bool?) { self.value = value }
}
#endif
