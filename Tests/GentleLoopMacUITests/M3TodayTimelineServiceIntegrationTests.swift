#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A21 timeline service integration") @MainActor
struct M3TodayTimelineServiceIntegrationTests {
    @Test("Unanswered adjacent Rests and a gap preserve Focus until a fresh next-Focus identity")
    func pendingReplacementGapAndNextFocus() throws {
        let fixture = try TimelineServiceFixture()
        defer { fixture.remove() }
        let authored = try fixture.repository.loadSnapshot().plannedOccurrences
        let focusID = try fixture.startFocus()

        _ = try fixture.advance(minutes: 20)
        let atB = try fixture.repository.loadSnapshot()
        let pendingB = try #require(try M3PendingPayload.current(in: atB.actionEvents))
        #expect(pendingB.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(pendingB.askFirst?.continuingFocusExecutionID == focusID)
        let projectionB = try fixture.project(atB, at: fixture.at(20))
        let visibleB = try #require(projectionB.presentation(at: fixture.at(20)).openSegment)
        #expect(visibleB.recordID == focusID)
        #expect(visibleB.start == fixture.at(1))
        #expect(visibleB.sourceEnd == nil)
        #expect(visibleB.explanation.contains("awaited a response"))

        _ = try fixture.advance(minutes: 30)
        let atC = try fixture.repository.loadSnapshot()
        let pendingC = try #require(try M3PendingPayload.current(in: atC.actionEvents))
        #expect(pendingC.occurrenceID == M3AskFirstLabScenario.restC)
        #expect(pendingC.generationID != pendingB.generationID)
        #expect(pendingC.askFirst?.continuingFocusExecutionID == focusID)
        let projectionC = try fixture.project(atC, at: fixture.at(30))
        let visibleC = try #require(projectionC.presentation(at: fixture.at(30)).openSegment)
        #expect(visibleC.id == visibleB.id)
        #expect(visibleC.start == visibleB.start)
        #expect(visibleC.kind == .focus)
        #expect(projectionC.completedActual == projectionB.completedActual)
        #expect(atC.plannedOccurrences == authored)

        #expect(try fixture.advance(minutes: 45) == .unchanged)
        let inGap = try fixture.repository.loadSnapshot()
        let gapProjection = try fixture.project(inGap, at: fixture.at(45))
        let gapFocus = try #require(gapProjection.presentation(at: fixture.at(45)).openSegment)
        #expect(gapFocus.id == visibleB.id)
        #expect(gapFocus.end == fixture.at(45))
        #expect(gapProjection.completedActual.allSatisfy { $0.kind == .idle })
        #expect(gapProjection.planned.map(\.source) == projectionC.planned.map(\.source))
        let ticked = try #require(gapProjection.presentation(at: fixture.at(45).addingTimeInterval(1)).openSegment)
        #expect(ticked.id == gapFocus.id)
        #expect(ticked.source == gapFocus.source)
        #expect(ticked.start == gapFocus.start)
        #expect(ticked.end == gapFocus.end.addingTimeInterval(1))
        #expect(gapProjection.completedActual == projectionC.completedActual)
        #expect(try fixture.repository.loadSnapshot() == inGap)

        _ = try fixture.advance(minutes: 50)
        let atD = try fixture.repository.loadSnapshot()
        let nextProjection = try fixture.project(atD, at: fixture.at(50))
        let previous = try #require(nextProjection.completedActual.first { $0.recordID == focusID })
        #expect(previous.start == fixture.at(1))
        #expect(previous.end == fixture.at(50))
        #expect(previous.sourceEnd == fixture.at(50))
        let next = try #require(nextProjection.openActual)
        #expect(next.interval.kind == .focus)
        #expect(next.interval.executionID != focusID)
        #expect(next.interval.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        #expect(next.interval.startedAt == fixture.at(50))
        #expect(nextProjection.presentation(at: fixture.at(50)).openSegment == nil)
        #expect(nextProjection.presentation(at: fixture.at(50).addingTimeInterval(5)).openSegment?.recordID
                == next.interval.executionID)
        let missed = try M3AskFirstOutcomeEvent.all(in: atD.actionEvents).map(\.1)
            .filter { $0.kind == .missedNoResponse }
        #expect(Set(missed.map(\.occurrenceID))
                == Set([M3AskFirstLabScenario.restB, M3AskFirstLabScenario.restC]))
        #expect(missed.allSatisfy { $0.continuingFocusExecutionID == focusID })
        #expect(nextProjection.completedActual.allSatisfy { $0.kind == .idle || $0.kind == .focus })
        #expect(nextProjection.planned.map(\.source) == projectionB.planned.map(\.source))
        #expect(atD.plannedOccurrences == authored)

        // Adjacent Focus E remains a separate execution even though its kind
        // matches D and there is no elapsed gap between the two executions.
        _ = try fixture.advance(minutes: 60)
        let atE = try fixture.repository.loadSnapshot()
        let adjacent = try fixture.project(atE, at: fixture.at(60))
        let closedD = try #require(adjacent.completedActual.first {
            $0.recordID == next.interval.executionID
        })
        let openE = try #require(adjacent.openActual)
        #expect(closedD.end == fixture.at(60))
        #expect(openE.interval.startedAt == closedD.end)
        #expect(openE.interval.plannedOccurrenceID == M3AskFirstLabScenario.focusE)
        #expect(openE.interval.executionID != closedD.recordID)
        #expect(adjacent.completedActual.first { $0.recordID == focusID } == previous)
        #expect(adjacent.completedActual.filter { $0.kind == .focus }.count == 2)
        #expect(atE.plannedOccurrences == authored)
    }

    @Test("Delayed tracking-end uses the recorded cutoff while retaining observation-time audit")
    func trackingEndCutoffAndObservationTime() throws {
        let fixture = try TimelineServiceFixture()
        defer { fixture.remove() }
        let authored = try fixture.repository.loadSnapshot().plannedOccurrences
        let focusID = try fixture.startFocus()
        _ = try fixture.advance(minutes: 20)
        let observedAt = M3AskFirstLabScenario.workdayEnd.addingTimeInterval(60)
        _ = try fixture.service.advance(
            at: fixture.reading(observedAt), topology: .asymmetric, retryDelay: .off
        )
        let snapshot = try fixture.repository.loadSnapshot()
        let projection = try fixture.project(snapshot, at: observedAt)
        let focus = try #require(projection.completedActual.first { $0.recordID == focusID })
        #expect(focus.end == M3AskFirstLabScenario.workdayEnd)
        #expect(focus.sourceEnd == M3AskFirstLabScenario.workdayEnd)
        #expect(projection.openActual == nil)
        #expect(projection.presentation(at: observedAt.addingTimeInterval(60)).openSegment == nil)
        #expect(snapshot.runtime?.activeExecutionID == nil)
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)
        #expect(projection.completedActual.map(\.kind) == [.idle, .focus])
        #expect(snapshot.plannedOccurrences == authored)
        let outcomes = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
        let missedC = try #require(outcomes.first {
            $0.1.occurrenceID == M3AskFirstLabScenario.restC
        })
        #expect(missedC.1.kind == .missedNoResponse)
        #expect(missedC.1.continuingFocusExecutionID == focusID)
        #expect(missedC.1.resolvedAt == fixture.at(50))
        #expect(missedC.0.occurredAt == observedAt)
        #expect(focus.explanation.contains("Missed"))
    }

    @Test("Away interrupts Pending once and returns into the current occurrence without a duplicate Away lane")
    func awayInterruptsPendingWithoutDuplicateActual() throws {
        let fixture = try TimelineServiceFixture()
        defer { fixture.remove() }
        let focusID = try fixture.startFocus()
        _ = try fixture.advance(minutes: 20)
        let away = try fixture.awayCoordinator(at: fixture.at(21))
        try fixture.changeLock(away, active: true, at: fixture.at(21))
        let interrupted = try fixture.repository.loadSnapshot()
        let interruptedProjection = try fixture.project(interrupted, at: fixture.at(21).addingTimeInterval(5))
        let interruptedPending = try #require(try M3PendingPayload.current(in: interrupted.actionEvents))
        #expect(interruptedPending.status == .interruptedByAway)
        #expect(interruptedPending.askFirst?.continuingFocusExecutionID == focusID)
        #expect(interrupted.lifecycleIntervals.count == 1)
        #expect(interrupted.actualIntervals.filter { $0.kind == .away }.count == 1)
        #expect(interruptedProjection.completedActual.filter { $0.kind == .away }.isEmpty)
        let awaySegment = try #require(interruptedProjection.presentation(
            at: fixture.at(21).addingTimeInterval(5)
        ).openSegment)
        #expect(awaySegment.kind == .away)
        #expect(awaySegment.start == fixture.at(21))
        #expect(awaySegment.explanation.contains("screen locked"))
        let priorFocus = try #require(interruptedProjection.completedActual.first { $0.recordID == focusID })
        #expect(priorFocus.end == fixture.at(21))
        #expect(priorFocus.explanation.contains("interrupted by Away"))

        try fixture.changeLock(away, active: false, at: fixture.at(22))
        let returned = try fixture.repository.loadSnapshot()
        let returnedProjection = try fixture.project(returned, at: fixture.at(22).addingTimeInterval(5))
        let closedAway = returnedProjection.completedActual.filter { $0.kind == .away }
        #expect(closedAway.count == 1)
        #expect(closedAway.first?.recordID == awaySegment.recordID)
        #expect(closedAway.first?.end == fixture.at(22))
        #expect(returned.lifecycleIntervals.count == 1)
        #expect(returned.lifecycleIntervals.first?.endedAt == fixture.at(22))
        let current = try #require(returnedProjection.presentation(
            at: fixture.at(22).addingTimeInterval(5)
        ).openSegment)
        #expect(current.kind == .rest)
        #expect(current.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(current.recordID != focusID)
        #expect(current.recordID != awaySegment.recordID)
        #expect(current.sourceStart == fixture.at(22))
        #expect(try M3PendingPayload.current(in: returned.actionEvents)?.status == .interruptedByAway)
        let missed = try M3AskFirstOutcomeEvent.all(in: returned.actionEvents).map(\.1)
            .filter { $0.kind == .missedNoResponse }
        #expect(missed.isEmpty)
        #expect(returnedProjection.completedActual.first { $0.recordID == focusID } == priorFocus)
        #expect(returnedProjection.planned == interruptedProjection.planned)
    }

    @Test("Away reentry into the same planned Focus retains two distinct execution identities")
    func sameOccurrenceAwayReentryKeepsIdentity() throws {
        let fixture = try TimelineServiceFixture()
        defer { fixture.remove() }
        let originalID = try fixture.startFocus()
        let away = try fixture.awayCoordinator(at: fixture.at(10))
        try fixture.changeLock(away, active: true, at: fixture.at(10))
        try fixture.changeLock(away, active: false, at: fixture.at(11))
        let snapshot = try fixture.repository.loadSnapshot()
        let projection = try fixture.project(snapshot, at: fixture.at(11).addingTimeInterval(5))
        let original = try #require(projection.completedActual.first { $0.recordID == originalID })
        let reentry = try #require(projection.presentation(
            at: fixture.at(11).addingTimeInterval(5)
        ).openSegment)
        #expect(original.kind == .focus)
        #expect(reentry.kind == .focus)
        #expect(original.occurrenceID == M3AskFirstLabScenario.focusA)
        #expect(reentry.occurrenceID == original.occurrenceID)
        #expect(reentry.recordID != original.recordID)
        #expect(original.end == fixture.at(10))
        #expect(reentry.start == fixture.at(11))
        #expect(projection.completedActual.filter { $0.kind == .away }.count == 1)
        #expect(snapshot.actualIntervals.filter { $0.kind == .focus }.count == 2)
    }

    @Test("Starting the service late leaves an honest missing-coverage failure")
    func lateFirstObservationDoesNotInventEarlierActual() throws {
        let fixture = try TimelineServiceFixture()
        defer { fixture.remove() }
        _ = try fixture.advance(minutes: 170)
        _ = try fixture.service.startPending(
            expected: M3AskFirstPendingToken(try fixture.currentPending()),
            at: fixture.reading(fixture.at(171))
        )
        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.first?.startedAt == fixture.at(170))
        #expect(snapshot.actualIntervals.allSatisfy { $0.kind == .idle || $0.kind == .focus })
        #expect(throws: M3TodayTimelineError.incompleteCoverage) {
            try fixture.project(snapshot, at: fixture.at(172))
        }
        #expect(try fixture.repository.loadSnapshot() == snapshot)
    }
}

@MainActor
private struct TimelineServiceFixture {
    let root: URL
    let repository: CoreDataM3DataRepository
    let service: M3AskFirstRuntimeService
    private let scopeID = UUID()

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a21-services-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "timeline.sqlite"))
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

    func currentPending() throws -> M3PendingPayload {
        try #require(try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents))
    }

    func startFocus() throws -> UUID {
        _ = try advance(minutes: 0)
        _ = try service.startPending(
            expected: M3AskFirstPendingToken(try currentPending()), at: reading(at(1))
        )
        return try #require(repository.loadSnapshot().runtime?.activeExecutionID)
    }

    func project(_ snapshot: M3DataSnapshot, at observedAt: Date) throws -> M3TodayTimelineProjection {
        let workday = try #require(snapshot.actualIntervals.first?.workdaySnapshot)
        let day = try M3TodayTimelineDay(
            dateKey: workday.localDayKey,
            timeZoneIdentifier: workday.timeZoneIdentifier,
            workday: workday
        )
        return try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: observedAt)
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

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}
#endif
