#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A09 isolated Auto Start Lab") @MainActor
struct M3AutoStartLabTests {
    @Test("Ask First stays the Lab default until explicit opt-in")
    func askFirstDefaultDoesNotStart() throws {
        let fixture = try AutoStartFixture()
        defer { fixture.remove() }

        #expect(!fixture.session.autoStartEnabled)
        #expect(fixture.session.countdown == nil)
        try fixture.session.stepClock(seconds: 5)
        #expect(fixture.session.now == TemporalLabFoundationSample.start)
        #expect(fixture.session.snapshot.actualIntervals.isEmpty)
        #expect(fixture.session.nextScheduledBlock?.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID)
    }

    @Test("first block and positive-gap same-type path use receipt-backed atomic transitions")
    func firstBlockAndPositiveGapSameType() throws {
        let fixture = try AutoStartFixture()
        defer { fixture.remove() }
        let session = fixture.session
        let start = TemporalLabFoundationSample.start

        #expect(session.nextScheduledBlockTitle == "First Focus")
        session.setAutoStartEnabled(true)
        #expect(session.countdown?.secondsRemaining == 5)
        let firstStartToken = try #require(session.activeDeadlineToken)
        let firstOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.firstOccurrenceID
        })
        let secondOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })

        for remaining in [4, 3, 2, 1] {
            try session.stepClock(seconds: 1)
            #expect(session.countdown?.secondsRemaining == remaining)
        }
        try session.stepClock(seconds: 1)

        let first = try #require(session.currentActual)
        #expect(first.kind == .focus)
        #expect(first.plannedOccurrenceID == M3AutoStartLabScenario.firstOccurrenceID)
        #expect(first.startedAt == start)
        let workday = try #require(first.workdaySnapshot)
        #expect(workday.startsAt == start)
        #expect(workday.endsAt == start.addingTimeInterval(8 * 60 * 60))
        #expect(session.snapshot.actionReceipts.count == 1)

        session.fireStaleDeadline(token: firstStartToken)
        try session.replayLastAutoStartTransition()
        #expect(session.snapshot.actualIntervals.count == 1)
        #expect(session.snapshot.actionReceipts.count == 1)
        #expect(session.currentActual?.executionID == first.executionID)

        try session.advanceToNextBoundary()
        #expect(session.now == firstOccurrence.endsAt)
        #expect(session.nextScheduledBlock?.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID)
        #expect(session.snapshot.actualIntervals.map(\.kind) == [.focus, .idle])
        #expect(session.snapshot.actualIntervals[0].endedAt == firstOccurrence.endsAt)
        #expect(session.snapshot.actualIntervals[1].startedAt == firstOccurrence.endsAt)
        #expect(session.snapshot.actualIntervals[1].workdaySnapshot == workday)
        #expect(session.snapshot.actionReceipts.count == 2)

        try session.advanceToNextCountdown()
        #expect(session.countdown?.secondsRemaining == 5)
        for remaining in [4, 3, 2, 1] {
            try session.stepClock(seconds: 1)
            #expect(session.countdown?.secondsRemaining == remaining)
        }
        try session.stepClock(seconds: 1)

        let focusExecutions = session.executionHistory.filter { $0.kind == .focus }
        #expect(focusExecutions.count == 2)
        #expect(focusExecutions[0].executionID != focusExecutions[1].executionID)
        #expect(focusExecutions.map(\.plannedOccurrenceID) == [
            M3AutoStartLabScenario.firstOccurrenceID,
            M3AutoStartLabScenario.secondOccurrenceID,
        ])
        #expect(focusExecutions[1].startedAt == secondOccurrence.startsAt)
        #expect(focusExecutions[1].workdaySnapshot == workday)
        #expect(session.snapshot.actionReceipts.count == 3)
        #expect(session.startedConfirmation?.contains("Next Focus") == true)

        try session.replayLastAutoStartTransition()
        #expect(session.executionHistory.filter { $0.kind == .focus }.count == 2)
        #expect(session.snapshot.actionReceipts.count == 3)
    }

    @Test("full, short, and back-to-back countdowns show only ticks that fit")
    func countdownTiming() throws {
        let start = TemporalLabFoundationSample.start.addingTimeInterval(120)
        let occurrence = M3PlannedOccurrence(
            occurrenceID: UUID(), dateKey: "2026-09-14", planRevision: 1,
            kind: .focus, startsAt: start, endsAt: start.addingTimeInterval(60),
            anchorTimeZoneIdentifier: "GMT"
        )

        #expect(M3AutoStartLabCountdown.state(
            for: occurrence,
            after: start.addingTimeInterval(-60),
            at: start.addingTimeInterval(-5)
        )?.secondsRemaining == 5)
        #expect(M3AutoStartLabCountdown.state(
            for: occurrence,
            after: start.addingTimeInterval(-2),
            at: start.addingTimeInterval(-3)
        ) == nil)
        #expect(M3AutoStartLabCountdown.state(
            for: occurrence,
            after: start.addingTimeInterval(-2),
            at: start.addingTimeInterval(-2)
        )?.secondsRemaining == 2)
        #expect(M3AutoStartLabCountdown.state(
            for: occurrence,
            after: start.addingTimeInterval(-2),
            at: start.addingTimeInterval(-1)
        )?.secondsRemaining == 1)
        #expect(M3AutoStartLabCountdown.state(
            for: occurrence,
            after: start,
            at: start.addingTimeInterval(-1)
        ) == nil)
        #expect(M3AutoStartLabCountdown.state(
            for: occurrence,
            after: start.addingTimeInterval(-2),
            at: start
        ) == nil)
    }

    @Test("back-to-back same-type blocks start at T without countdown or merging")
    func backToBackSameType() throws {
        let fixture = try AutoStartFixture(gapMinutes: 0)
        defer { fixture.remove() }
        let session = fixture.session

        session.setAutoStartEnabled(true)
        try session.stepClock(seconds: 5)
        #expect(session.currentActual?.plannedOccurrenceID == M3AutoStartLabScenario.firstOccurrenceID)
        #expect(session.countdown == nil)
        #expect(session.nextScheduledBlock?.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID)

        try session.advanceToNextBoundary()
        let focus = session.executionHistory.filter { $0.kind == .focus }
        let firstOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.firstOccurrenceID
        })
        #expect(focus.count == 2)
        #expect(focus[0].endedAt == firstOccurrence.endsAt)
        #expect(focus[1].startedAt == firstOccurrence.endsAt)
        #expect(focus[0].executionID != focus[1].executionID)
        #expect(focus.allSatisfy { $0.workdaySnapshot == focus[0].workdaySnapshot })
        #expect(session.snapshot.actionReceipts.count == 2)
    }

    @Test("Away evidence suppresses the countdown and next scheduled start")
    func awaySuppressesAutoStart() throws {
        let fixture = try AutoStartFixture()
        defer { fixture.remove() }
        let session = fixture.session
        session.setAutoStartEnabled(true)
        try session.stepClock(seconds: 5)
        try session.stepClock(seconds: 1)
        try session.simulateAway(isActive: true)

        #expect(session.availability == .away)
        #expect(session.currentActual?.kind == .away)
        #expect(session.countdown == nil)
        #expect(!session.canAdvanceToNextCountdown)
        let secondOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })
        try session.stepClock(seconds: secondOccurrence.startsAt.timeIntervalSince(session.now))
        #expect(session.now == secondOccurrence.startsAt)
        #expect(session.currentActual?.kind == .away)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })
    }

    @Test("returning from Away during a positive gap schedules the next future Focus")
    func awayReturnDuringGapSchedulesNextFocus() throws {
        let fixture = try AutoStartFixture()
        defer { fixture.remove() }
        let session = fixture.session
        let firstOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.firstOccurrenceID
        })
        let secondOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })

        session.setAutoStartEnabled(true)
        try session.stepClock(seconds: 5)
        try session.advanceToNextBoundary()
        #expect(session.currentActual?.kind == .idle)
        #expect(session.currentActual?.startedAt == firstOccurrence.endsAt)

        try session.stepClock(seconds: 5)
        try session.simulateAway(isActive: true)
        #expect(session.currentActual?.kind == .away)
        try session.stepClock(seconds: 20)
        let returnedAt = session.now
        try session.simulateAway(isActive: false)

        let recoveredIdle = try #require(session.currentActual)
        #expect(recoveredIdle.kind == .idle)
        #expect(recoveredIdle.startedAt == returnedAt)
        #expect(recoveredIdle.reasonCode == "currentTimeSyncAfterAway")
        #expect(recoveredIdle.workdaySnapshot?.localDayKey == M3AutoStartLabScenario.dateKey)
        #expect(session.activeDeadlineToken != nil)
        #expect(session.nextScheduledBlock?.occurrenceID == secondOccurrence.occurrenceID)
        #expect(session.canAdvanceToNextCountdown)
        let receiptsBeforeNextFocus = session.snapshot.actionReceipts.count

        try session.advanceToNextCountdown()
        #expect(session.countdown?.secondsRemaining == 5)
        try session.stepClock(seconds: 5)
        let nextFocus = try #require(session.currentActual)
        #expect(nextFocus.kind == .focus)
        #expect(nextFocus.plannedOccurrenceID == secondOccurrence.occurrenceID)
        #expect(nextFocus.startedAt == secondOccurrence.startsAt)
        #expect(nextFocus.workdaySnapshot == recoveredIdle.workdaySnapshot)
        #expect(session.snapshot.actionReceipts.count == receiptsBeforeNextFocus + 1)
    }

    @Test("Unavailable Actual evidence suppresses countdown and boundary start")
    func unavailableSuppressesAutoStart() throws {
        let fixture = try AutoStartFixture()
        defer { fixture.remove() }
        let session = fixture.session
        session.setAutoStartEnabled(true)
        try session.stepClock(seconds: 5)
        try session.stepClock(seconds: 1)
        try session.markUnavailable()

        #expect(session.availability == .unavailable)
        #expect(session.currentActual?.kind == .unavailable)
        #expect(!session.canAdvanceToNextCountdown)
        let secondOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })
        try session.stepClock(seconds: secondOccurrence.startsAt.timeIntervalSince(session.now) - 5)
        #expect(session.countdown == nil)
        try session.stepClock(seconds: 5)
        #expect(session.currentActual?.kind == .unavailable)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })
    }

    @Test("skipping the expired first block initializes Idle now and continues to the future block")
    func expiredFirstBlockContinuesToFutureFocus() throws {
        let fixture = try AutoStartFixture()
        defer { fixture.remove() }
        let session = fixture.session
        session.setAutoStartEnabled(true)
        let token = try #require(session.activeDeadlineToken)
        let first = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.firstOccurrenceID
        })

        let second = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3AutoStartLabScenario.secondOccurrenceID
        })
        let jumpedTo = first.endsAt.addingTimeInterval(1)
        let ordinaryService = M3RuntimeActionService(
            repository: fixture.repository,
            admission: M3AutoStartLabScenario.admission
        )
        #expect(throws: M3RuntimeActionServiceError.missingActiveInterval) {
            try ordinaryService.prepare(
                .syncTrackedState(target: .idle, plannedOccurrenceID: nil),
                operationID: UUID(),
                at: jumpedTo,
                executionID: UUID()
            )
        }
        try session.jumpClock(to: jumpedTo)
        session.fireStaleDeadline(token: token)
        let initializedIdle = try #require(session.currentActual)
        #expect(initializedIdle.kind == .idle)
        #expect(initializedIdle.startedAt == jumpedTo)
        #expect(initializedIdle.plannedOccurrenceID == nil)
        #expect(initializedIdle.workdaySnapshot?.localDayKey == M3AutoStartLabScenario.dateKey)
        #expect(session.snapshot.actionReceipts.count == 1)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == first.occurrenceID
        })
        #expect(session.countdown == nil)
        #expect(session.nextScheduledBlock?.occurrenceID == second.occurrenceID)
        #expect(session.activeDeadlineToken != nil)

        try session.advanceToNextCountdown()
        #expect(session.countdown?.secondsRemaining == 5)
        try session.advanceToNextBoundary()
        let futureFocus = try #require(session.currentActual)
        #expect(futureFocus.kind == .focus)
        #expect(futureFocus.plannedOccurrenceID == second.occurrenceID)
        #expect(futureFocus.startedAt == second.startsAt)
        #expect(futureFocus.workdaySnapshot == initializedIdle.workdaySnapshot)
        #expect(session.snapshot.actionReceipts.count == 2)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == first.occurrenceID
        })
    }
}

@MainActor
private struct AutoStartFixture {
    let root: URL
    let repository: CoreDataM3DataRepository
    let session: M3AutoStartLabSession

    init(gapMinutes: Int = 1) throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a09-test-\(UUID().uuidString)",
                   isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let identity = UUID()
        let storeURL = root.appending(path: "a09.sqlite")
        let snapshot = try M3AutoStartLabScenario.makeSnapshot(
            identity: identity,
            gapMinutes: gapMinutes
        )
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        try repository.install(snapshot)
        let source = AutoStartTestClockSource(at: M3AutoStartLabScenario.initialTime)
        let clock = TemporalLabClock(source: source.read)
        clock.jump(to: M3AutoStartLabScenario.initialTime)
        session = try M3AutoStartLabSession(
            identity: identity,
            storeURL: storeURL,
            snapshot: snapshot,
            repository: repository,
            clock: clock
        )
    }

    func remove() {
        session.close()
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class AutoStartTestClockSource {
    private let reading: ClockReading

    init(at date: Date) {
        reading = ClockReading(
            wallTime: date,
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        )
    }

    func read() -> ClockReading { reading }
}
#endif
