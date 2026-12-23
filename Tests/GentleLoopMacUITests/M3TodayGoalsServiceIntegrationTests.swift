#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A22 goals service integration") @MainActor
struct M3TodayGoalsServiceIntegrationTests {
    @Test("Unanswered adjacent Rests and their following gap add Actual Focus without changing the plan")
    func unansweredRestsAndGapKeepNativeFocusAccounting() throws {
        let fixture = try GoalsAskFirstServiceFixture()
        defer { fixture.close() }
        let authored = try fixture.repository.loadSnapshot().plannedOccurrences
        let focusID = try fixture.startFocus()

        _ = try fixture.advance(minutes: 20)
        let atB = try fixture.repository.loadSnapshot()
        let goalsB = try project(atB, at: fixture.at(21))
        #expect(goalsB.actualFocusSeconds == 20 * 60)
        #expect(goalsB.guidedRestSeconds == 0)
        #expect(goalsB.awaySeconds == 0)
        #expect(goalsB.summaryReasons.contains {
            $0.kind == .pendingFocus && $0.occurrenceID == M3AskFirstLabScenario.restB
                && $0.executionID == focusID
        })

        _ = try fixture.advance(minutes: 30)
        #expect(try fixture.advance(minutes: 45) == .unchanged)
        let inGap = try fixture.repository.loadSnapshot()
        let goalsGap = try project(inGap, at: fixture.at(45))
        #expect(goalsGap.actualFocusSeconds == 44 * 60)
        #expect(goalsGap.guidedRestSeconds == 0)
        #expect(goalsGap.restCreditSeconds == 0)
        #expect(inGap.actualIntervals.filter { $0.kind == .focus }.map(\.executionID) == [focusID])
        #expect(goalsGap.summaryReasons.filter {
            $0.kind == .missedNoResponse && $0.occurrenceID == M3AskFirstLabScenario.restB
        }.count == 1)

        _ = try fixture.advance(minutes: 50)
        let atNextFocus = try fixture.repository.loadSnapshot()
        let nextFocus = try #require(atNextFocus.actualIntervals.first { $0.endedAt == nil })
        #expect(nextFocus.executionID != focusID)
        #expect(nextFocus.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        let goalsNext = try project(atNextFocus, at: fixture.at(55))
        #expect(goalsNext.actualFocusSeconds == 54 * 60)
        #expect(goalsNext.focusPercentage == 60)
        #expect(goalsNext.restPercentage == 0)
        #expect(Set(goalsNext.summaryReasons.filter { $0.kind == .missedNoResponse }
            .compactMap(\.occurrenceID)) == [M3AskFirstLabScenario.restB, M3AskFirstLabScenario.restC])
        #expect(goalsNext.summaryReasons.filter { $0.kind == .missedNoResponse }.count == 2)
        for goals in [goalsB, goalsGap, goalsNext] {
            #expect(goals.plannedFocusSeconds == 90 * 60)
            #expect(goals.plannedRestSeconds == 85 * 60)
        }
        #expect(atNextFocus.plannedOccurrences == authored)
        #expect(try project(atNextFocus, at: fixture.at(55)) == goalsNext)
        #expect(try fixture.repository.loadSnapshot() == atNextFocus)
    }

    @Test("Explicit Skip keeps native Focus running and retains the skipped Rest in the goal")
    func skipRestPreservesFocusAndPlannedDenominator() throws {
        let fixture = try GoalsAskFirstServiceFixture()
        defer { fixture.close() }
        let focusID = try fixture.startFocus()
        _ = try fixture.advance(minutes: 20)
        let beforeSkip = try fixture.repository.loadSnapshot()
        let pending = try #require(try M3PendingPayload.current(in: beforeSkip.actionEvents))
        #expect(pending.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(pending.askFirst?.continuingFocusExecutionID == focusID)
        let beforeGoals = try project(beforeSkip, at: fixture.at(20))

        _ = try fixture.service.skipPending(
            expected: M3AskFirstPendingToken(pending), at: fixture.reading(fixture.at(21))
        )
        let skipped = try fixture.repository.loadSnapshot()
        let closed = try #require(try M3PendingPayload.current(in: skipped.actionEvents))
        #expect(closed.status == .closed)
        #expect(closed.generationID == pending.generationID)
        #expect(skipped.actualIntervals == beforeSkip.actualIntervals)
        #expect(skipped.runtime?.activeExecutionID == focusID)
        let outcomes = try M3AskFirstOutcomeEvent.all(in: skipped.actionEvents)
        let skipOutcome = try #require(outcomes.first { $0.1.kind == .skipped })
        #expect(skipOutcome.1.occurrenceID == pending.occurrenceID)
        #expect(skipOutcome.1.generationID == pending.generationID)
        #expect(skipOutcome.1.resolvedAt == fixture.at(21))
        #expect(skipOutcome.1.continuingFocusExecutionID == focusID)
        #expect(!outcomes.contains { $0.1.kind == .missedNoResponse })

        let goals = try project(skipped, at: fixture.at(25))
        #expect(goals.actualFocusSeconds == 24 * 60)
        #expect(goals.guidedRestSeconds == 0)
        #expect(goals.awaySeconds == 0)
        #expect(goals.restCreditSeconds == 0)
        #expect(goals.restPercentage == 0)
        #expect(goals.plannedFocusSeconds == beforeGoals.plannedFocusSeconds)
        #expect(goals.plannedRestSeconds == beforeGoals.plannedRestSeconds)
        #expect(goals.plannedRestSeconds == 85 * 60)
        let skipReasons = goals.summaryReasons.filter { $0.kind == .skipped }
        #expect(skipReasons.count == 1)
        let reason = try #require(skipReasons.first)
        #expect(reason.occurrenceID == pending.occurrenceID)
        #expect(reason.executionID == focusID)
        #expect(reason.evidenceIDs.contains(skipOutcome.0.eventID))
        #expect(!goals.summaryReasons.contains { $0.kind == .missedNoResponse })
        #expect(skipped.plannedOccurrences == beforeSkip.plannedOccurrences)
        #expect(try fixture.repository.loadSnapshot() == skipped)
    }

    @Test("Away interrupts C without making it missed, retains B's earlier miss, and credits daily Actual only once")
    func pendingAwayPreservesPriorMissedOutcome() throws {
        let fixture = try GoalsAskFirstServiceFixture()
        defer { fixture.close() }
        let authored = try fixture.repository.loadSnapshot().plannedOccurrences
        let focusID = try fixture.startFocus()
        _ = try fixture.advance(minutes: 20)
        _ = try fixture.advance(minutes: 30)
        let beforeAway = try fixture.repository.loadSnapshot()
        let pendingC = try #require(try M3PendingPayload.current(in: beforeAway.actionEvents))
        #expect(pendingC.occurrenceID == M3AskFirstLabScenario.restC)
        let priorMissed = try M3AskFirstOutcomeEvent.all(in: beforeAway.actionEvents).map(\.1)
            .filter { $0.kind == .missedNoResponse }
        #expect(priorMissed.map(\.occurrenceID) == [M3AskFirstLabScenario.restB])

        let away = try fixture.awayCoordinator(at: fixture.at(31))
        try fixture.changeLock(away, active: true, at: fixture.at(31))
        let interrupted = try fixture.repository.loadSnapshot()
        #expect(try M3PendingPayload.current(in: interrupted.actionEvents)?.status == .interruptedByAway)
        #expect(interrupted.lifecycleIntervals.count == 1)
        #expect(interrupted.actualIntervals.filter { $0.kind == .away }.count == 1)
        let interruptedGoals = try project(interrupted, at: fixture.at(32))
        #expect(interruptedGoals.actualFocusSeconds == 30 * 60)
        #expect(interruptedGoals.guidedRestSeconds == 0)
        #expect(interruptedGoals.awaySeconds == 60)
        #expect(interruptedGoals.restCreditSeconds == 60)
        #expect(interruptedGoals.summaryReasons.filter {
            $0.kind == .awayInterruption && $0.occurrenceID == M3AskFirstLabScenario.restC
                && $0.executionID == focusID
        }.count == 1)

        try fixture.changeLock(away, active: false, at: fixture.at(35))
        let returned = try fixture.repository.loadSnapshot()
        let guidedRest = try #require(returned.actualIntervals.first { $0.endedAt == nil })
        #expect(guidedRest.kind == .rest)
        #expect(guidedRest.plannedOccurrenceID == M3AskFirstLabScenario.restC)
        let returnedGoals = try project(returned, at: fixture.at(36))
        #expect(returnedGoals.actualFocusSeconds == 30 * 60)
        #expect(returnedGoals.guidedRestSeconds == 60)
        #expect(returnedGoals.awaySeconds == 4 * 60)
        #expect(returnedGoals.restCreditSeconds == 5 * 60)
        #expect(abs(try #require(returnedGoals.restPercentage) - 100.0 / 17) < 0.000_001)
        #expect(returned.lifecycleIntervals.first?.endedAt == fixture.at(35))
        #expect(returned.actualIntervals.filter { $0.kind == .away }.count == 1)
        let remainingMissed = try M3AskFirstOutcomeEvent.all(in: returned.actionEvents).map(\.1)
            .filter { $0.kind == .missedNoResponse }
        #expect(remainingMissed == priorMissed)
        #expect(returnedGoals.summaryReasons.filter { $0.kind == .missedNoResponse }
            .compactMap(\.occurrenceID) == [M3AskFirstLabScenario.restB])
        #expect(returnedGoals.summaryReasons.filter { $0.kind == .awayCredit }.count == 1)
        for goals in [interruptedGoals, returnedGoals] {
            #expect(goals.plannedFocusSeconds == 90 * 60)
            #expect(goals.plannedRestSeconds == 85 * 60)
        }
        #expect(returned.plannedOccurrences == authored)
        #expect(try project(returned, at: fixture.at(36)) == returnedGoals)
        #expect(try fixture.repository.loadSnapshot() == returned)
    }

    @Test("Away reentry creates a second Focus execution without duplicating its planned denominator")
    func sameOccurrenceReentryCountsTwoExecutionsAndOnePlan() throws {
        let fixture = try GoalsAskFirstServiceFixture()
        defer { fixture.close() }
        let originalID = try fixture.startFocus()
        let away = try fixture.awayCoordinator(at: fixture.at(10))
        try fixture.changeLock(away, active: true, at: fixture.at(10))
        try fixture.changeLock(away, active: false, at: fixture.at(11))
        let snapshot = try fixture.repository.loadSnapshot()
        let focusExecutions = snapshot.actualIntervals.filter { $0.kind == .focus }
        #expect(focusExecutions.count == 2)
        #expect(Set(focusExecutions.map(\.executionID)).count == 2)
        #expect(focusExecutions.contains { $0.executionID == originalID })
        #expect(focusExecutions.allSatisfy { $0.plannedOccurrenceID == M3AskFirstLabScenario.focusA })
        let goals = try project(snapshot, at: fixture.at(15))
        #expect(goals.actualFocusSeconds == 13 * 60)
        #expect(goals.guidedRestSeconds == 0)
        #expect(goals.awaySeconds == 60)
        #expect(goals.plannedFocusSeconds == 90 * 60)
        #expect(goals.plannedRestSeconds == 85 * 60)
        #expect(snapshot.plannedOccurrences.filter { $0.occurrenceID == M3AskFirstLabScenario.focusA }.count == 1)
        #expect(try fixture.repository.loadSnapshot() == snapshot)
    }

    @Test("Protected delay and suppression preserve origin-specific Actual and the complete Rest plan",
          arguments: M3ProtectedRestLabOrigin.allCases)
    func protectedOriginsAndSuppression(origin: M3ProtectedRestLabOrigin) throws {
        let fixture = try GoalsProtectedServiceFixture(origin: origin)
        defer { fixture.close() }
        let initial = try fixture.repository.loadSnapshot()
        let original = try #require(initial.actualIntervals.first { $0.endedAt == nil })
        let authored = initial.plannedOccurrences
        let expectedKind: M3TodayGoalsSummaryReason.Kind = origin == .focus ? .protectedFocus : .protectedIdle
        let forbiddenKind: M3TodayGoalsSummaryReason.Kind = origin == .focus ? .protectedIdle : .protectedFocus

        _ = try fixture.service.observe(
            .protected(bundleIdentifier: M3ProtectedRestLabScenario.protectedBundleIdentifier),
            at: fixture.reading(minutes: 0)
        )
        let delayed = try fixture.repository.loadSnapshot()
        let delayedState = try #require(try M3ProtectedRestState.current(in: delayed.actionEvents))
        #expect(delayedState.phase == .delayed)
        #expect(delayedState.originKind == original.kind)
        let delayedGoals = try project(delayed, at: fixture.at(5))
        #expect(delayedGoals.actualFocusSeconds == (origin == .focus ? 20 * 60 : 0))
        #expect(delayedGoals.guidedRestSeconds == 0)
        #expect(delayedGoals.awaySeconds == 0)
        #expect(delayedGoals.summaryReasons.filter {
            $0.kind == expectedKind && $0.occurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID
                && $0.executionID == original.executionID
        }.count == 1)
        #expect(!delayedGoals.summaryReasons.contains { $0.kind == forbiddenKind })

        // A second durable Protected revision must not add another reason or duration.
        _ = try fixture.service.lockAutomaticPathIfNeeded(at: fixture.reading(minutes: 28))
        let locked = try fixture.repository.loadSnapshot()
        #expect(try M3ProtectedRestState.current(in: locked.actionEvents)?.phase == .suppressionLocked)
        let lockedGoals = try project(locked, at: fixture.at(28))
        #expect(lockedGoals.actualFocusSeconds == (origin == .focus ? 43 * 60 : 0))
        #expect(lockedGoals.summaryReasons.filter { $0.kind == expectedKind }.count == 1)

        let resolutionMinute: Double = origin == .focus ? 35 : 30
        _ = try fixture.service.finalizeScheduledBoundary(at: fixture.reading(minutes: resolutionMinute))
        let resolved = try fixture.repository.loadSnapshot()
        let outcomes = try M3ProtectedRestOutcomeEvent.all(in: resolved.actionEvents).map(\.1)
        let outcome = try #require(outcomes.first)
        #expect(outcomes.count == 1)
        #expect(outcome.kind == .suppressedByProtectedApp)
        #expect(outcome.originKind == original.kind)
        #expect(outcome.originExecutionID == original.executionID)
        #expect(outcome.occurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID)
        let goals = try project(resolved, at: fixture.at(resolutionMinute + 1))
        #expect(goals.actualFocusSeconds == (origin == .focus ? 51 * 60 : 0))
        #expect(goals.guidedRestSeconds == 0)
        #expect(goals.restCreditSeconds == 0)
        #expect(goals.restPercentage == 0)
        #expect(goals.summaryReasons.filter {
            $0.kind == .protectedSuppression && $0.occurrenceID == outcome.occurrenceID
                && $0.executionID == original.executionID
        }.count == 1)
        #expect(!goals.summaryReasons.contains { $0.kind == forbiddenKind })
        #expect(!goals.summaryReasons.contains { $0.kind == .missedNoResponse })
        #expect(resolved.actualIntervals.allSatisfy { $0.kind == .focus || $0.kind == .idle })
        for result in [delayedGoals, lockedGoals, goals] {
            #expect(result.plannedFocusSeconds == 45 * 60)
            #expect(result.plannedRestSeconds == 30 * 60)
        }
        #expect(resolved.plannedOccurrences == authored)
        #expect(try project(resolved, at: fixture.at(resolutionMinute + 1)) == goals)
        #expect(try fixture.repository.loadSnapshot() == resolved)
    }

    private func project(_ snapshot: M3DataSnapshot, at observedAt: Date) throws -> M3TodayGoalsProjection {
        let workday = try #require(snapshot.actualIntervals.first?.workdaySnapshot)
        return try M3TodayGoalsProjector.project(
            snapshot: snapshot,
            day: M3TodayTimelineDay(
                dateKey: workday.localDayKey,
                timeZoneIdentifier: workday.timeZoneIdentifier,
                workday: workday
            ),
            observedAt: observedAt
        )
    }
}

@MainActor
private struct GoalsAskFirstServiceFixture {
    let root: URL
    let repository: CoreDataM3DataRepository
    let service: M3AskFirstRuntimeService
    private let scopeID = UUID()

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a22-ask-services-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "goals.sqlite"))
        try repository.install(try M3AskFirstLabScenario.make(identity: UUID()))
        service = M3AskFirstRuntimeService(repository: repository)
    }

    func at(_ minutes: Double) -> Date {
        M3AskFirstLabScenario.start.addingTimeInterval(minutes * 60)
    }

    func reading(_ date: Date) -> ClockReading {
        ClockReading(wallTime: date, continuousTime: .init(
            scopeID: scopeID, seconds: date.timeIntervalSince(M3AskFirstLabScenario.start)
        ))
    }

    func advance(minutes: Double) throws -> M3AskFirstStep {
        try service.advance(at: reading(at(minutes)), topology: .asymmetric, retryDelay: .off)
    }

    func startFocus() throws -> UUID {
        _ = try advance(minutes: 0)
        let pending = try #require(try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents))
        _ = try service.startPending(expected: M3AskFirstPendingToken(pending), at: reading(at(1)))
        return try #require(repository.loadSnapshot().runtime?.activeExecutionID)
    }

    func awayCoordinator(at date: Date) throws -> M3AwayCoordinator {
        let actions = M3RuntimeActionService(repository: repository, admission: M3RuntimeActionService.a03Admission)
        return try M3AwayCoordinator(
            repository: repository,
            planSelector: ConfigurationM3AwayPlanSelector(
                repository: repository, fallbackTimeZone: M3AskFirstLabScenario.timeZone
            ),
            readClock: { self.reading(date) },
            applyRuntime: { try actions.apply($0) }
        )
    }

    func changeLock(_ coordinator: M3AwayCoordinator, active: Bool, at date: Date) throws {
        _ = try coordinator.receive(coordinator.makeLabBoundary(
            change: .reasonsChanged(added: active ? [.locked] : [], removed: active ? [] : [.locked]),
            reading: reading(date)
        ))
    }

    func close() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private struct GoalsProtectedServiceFixture {
    let root: URL
    let repository: CoreDataM3DataRepository
    let service: M3ProtectedRestRuntimeService
    private let scopeID = UUID()

    init(origin: M3ProtectedRestLabOrigin) throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a22-protected-services-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "goals.sqlite"))
        // The Idle seed supplies complete coverage from the Workday start.
        // Focus is then produced by the existing runtime service at 09:45.
        try repository.install(try M3ProtectedRestLabScenario.makeSnapshot(
            identity: UUID(), origin: .idle, resolution: .nextFocus
        ))
        if origin == .focus {
            let actions = M3RuntimeActionService(
                repository: repository, admission: M3ProtectedRestLabScenario.admission
            )
            _ = try actions.apply(actions.prepare(
                .syncTrackedState(target: .focus, plannedOccurrenceID: M3ProtectedRestLabScenario.originFocusID),
                operationID: UUID(), at: M3ProtectedRestLabScenario.start.addingTimeInterval(-15 * 60)
            ))
        }
        service = M3ProtectedRestRuntimeService(repository: repository, strategy: .autoStart)
    }

    func at(_ minutes: Double) -> Date {
        M3ProtectedRestLabScenario.start.addingTimeInterval(minutes * 60)
    }

    func reading(minutes: Double) -> ClockReading {
        ClockReading(wallTime: at(minutes), continuousTime: .init(scopeID: scopeID, seconds: minutes * 60))
    }

    func close() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}
#endif
