#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A20 current status real-service caller") @MainActor
struct M3TodayCurrentStatusServiceTests {
    @Test("Every selectable private example projects without a shared store",
          arguments: M3TodayCurrentStatusLabSession.Example.allCases)
    func examples(example: M3TodayCurrentStatusLabSession.Example) throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated(example)
        defer { session.close() }
        let status = try #require(session.status)
        #expect(session.errorMessage == nil)
        #expect(session.storePath.hasPrefix("/private/tmp/gentle-loop-a20-")
            || session.storePath.hasPrefix("/private/tmp/gentle-loop-a11-"))
        #expect(!session.storePath.contains("Application Support"))
        #expect(status.current == session.currentActual)
        if example.isReadOnly { #expect(status.actions.isEmpty) }
    }

    @Test("Real Pending Start uses displayed identity, click time, and one atomic settlement",
          arguments: [M3TodayCurrentStatusLabSession.Example.focusPendingRest, .idlePendingFocus, .idlePendingRest])
    func startPending(example: M3TodayCurrentStatusLabSession.Example) throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated(example)
        defer { session.close() }
        let original = session.snapshot
        let pending = try #require(session.status?.pending)
        let start = try action(.startPending, in: session)
        let at = session.now
        try session.perform(start)
        let current = try #require(session.currentActual)
        #expect(current.startedAt == at)
        #expect(current.plannedOccurrenceID == pending.occurrenceID)
        #expect(current.kind.rawValue == pending.askFirst?.targetKind.rawValue)
        #expect(try M3PendingPayload.current(in: session.snapshot.actionEvents)?.status == .closed)
        #expect(try M3AskFirstOutcomeEvent.all(in: session.snapshot.actionEvents).contains {
            $0.1.generationID == pending.generationID && $0.1.kind == .started
        })
        #expect(session.snapshot.plannedOccurrences == original.plannedOccurrences)
        #expect(try authoredPlans(session.snapshot) == authoredPlans(original))
        let committed = session.snapshot
        #expect(throws: M3TodayCurrentStatusLabSession.Failure.stalePresentation) {
            try session.perform(start)
        }
        #expect(session.snapshot == committed)
        #expect(session.status?.actions.isEmpty == true)
    }

    @Test("Hide preserves its decision identity and retry deadline; final hide never redraws a card")
    func hideRetry() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { session.close() }
        let original = try #require(session.status?.pending)
        let originalFocus = session.currentActual?.executionID
        try session.perform(action(.hidePending, in: session))
        let hidden = try #require(session.status?.pending)
        #expect(hidden.generationID == original.generationID)
        #expect(hidden.occurrenceID == original.occurrenceID)
        #expect(hidden.askFirst?.initialBoundary == original.askFirst?.initialBoundary)
        #expect(hidden.askFirst?.retryDelay == .fiveMinutes)
        #expect(hidden.askFirst?.promptState == .hiddenUntilFinalRetry)
        #expect(session.status?.actions.isEmpty == true)
        #expect(session.status?.next?.title == "Rest B")
        #expect(session.status?.title == "Focus A")
        #expect(session.currentActual?.executionID == originalFocus)
        try session.advance(to: M3AskFirstLabScenario.start.addingTimeInterval(25 * 60))
        let finalOffer = try #require(session.status?.pending)
        #expect(finalOffer.askFirst?.promptState == .visible)
        #expect(finalOffer.askFirst?.finalRetryAt == session.now)
        try session.perform(action(.hidePending, in: session))
        #expect(session.status?.pending?.askFirst?.promptState == .hiddenAfterFinalRetry)
        try session.advance(seconds: 1)
        #expect(session.status?.actions.isEmpty == true)
        #expect(session.status?.pending?.generationID == original.generationID)
    }

    @Test("Skip keeps continuing Focus and records its own outcome without claiming Rest began")
    func skipPending() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { session.close() }
        let focus = session.currentActual
        let pending = try #require(session.status?.pending)
        try session.perform(action(.skipPending, in: session))
        #expect(session.currentActual == focus)
        #expect(session.status?.title == "Focus A")
        #expect(session.status?.deadline == nil)
        #expect(try M3PendingPayload.current(in: session.snapshot.actionEvents)?.status == .closed)
        #expect(try M3AskFirstOutcomeEvent.all(in: session.snapshot.actionEvents).contains {
            $0.1.generationID == pending.generationID && $0.1.kind == .skipped
        })
        #expect(!session.snapshot.actualIntervals.contains { $0.plannedOccurrenceID == pending.occurrenceID })
    }

    @Test("Adjacent replacement, unresolved gap, next Focus and tracking close come from A08")
    func boundaries() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { session.close() }
        let focusID = session.currentActual?.executionID
        let staleB = try action(.startPending, in: session)
        try session.advance(to: M3AskFirstLabScenario.start.addingTimeInterval(30 * 60))
        #expect(session.currentActual?.executionID == focusID)
        #expect(session.status?.title == "Focus A")
        #expect(session.status?.next?.title == "Rest C")
        #expect(session.status?.pending?.occurrenceID == M3AskFirstLabScenario.restC)
        let beforeStale = session.snapshot
        #expect(throws: M3TodayCurrentStatusLabSession.Failure.stalePresentation) {
            try session.perform(staleB)
        }
        #expect(session.snapshot == beforeStale)
        try session.advance(to: M3AskFirstLabScenario.start.addingTimeInterval(45 * 60))
        #expect(session.currentActual?.executionID == focusID)
        #expect(session.status?.presentation(at: session.now).actions.isEmpty == true)
        #expect(session.status?.presentation(at: session.now).remainingSeconds == nil)
        #expect(try !M3AskFirstOutcomeEvent.all(in: session.snapshot.actionEvents).contains {
            $0.1.occurrenceID == M3AskFirstLabScenario.restC && $0.1.kind == .missedNoResponse
        })
        try session.advance(to: M3AskFirstLabScenario.start.addingTimeInterval(50 * 60))
        #expect(session.currentActual?.executionID != focusID)
        #expect(session.currentActual?.plannedOccurrenceID == M3AskFirstLabScenario.focusD)
        #expect(session.status?.title == "Focus D")
        #expect(session.status?.pending == nil)
        #expect(try M3AskFirstOutcomeEvent.all(in: session.snapshot.actionEvents).contains {
            $0.1.occurrenceID == M3AskFirstLabScenario.restC && $0.1.kind == .missedNoResponse
        })

        let end = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { end.close() }
        try end.advance(to: M3AskFirstLabScenario.workdayEnd.addingTimeInterval(1))
        #expect(end.currentActual == nil)
        #expect(end.snapshot.runtime?.activeExecutionID == nil)
        #expect(end.status?.title == "Today’s schedule is complete")
        #expect(end.status?.actions.isEmpty == true)
    }

    @Test("Pending-to-Away is atomic and return starts current-time On-screen Rest without a missed outcome")
    func pendingAway() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { session.close() }
        let pending = try #require(session.status?.pending)
        let stale = try action(.startPending, in: session)
        try session.enterAway()
        #expect(session.currentActual?.kind == .away)
        #expect(session.status?.actions.isEmpty == true)
        #expect(session.status?.pending == nil)
        #expect(try M3PendingPayload.current(in: session.snapshot.actionEvents)?.status == .interruptedByAway)
        try session.advance(seconds: 1)
        let returnedAt = session.now
        try session.returnFromAway()
        #expect(session.currentActual?.kind == .rest)
        #expect(session.currentActual?.startedAt == returnedAt)
        #expect(session.status?.restMode == .onScreen)
        #expect(try !M3AskFirstOutcomeEvent.all(in: session.snapshot.actionEvents).contains {
            $0.1.generationID == pending.generationID && $0.1.kind == .missedNoResponse
        })
        let returned = session.snapshot
        #expect(throws: M3TodayCurrentStatusLabSession.Failure.stalePresentation) {
            try session.perform(stale)
        }
        #expect(session.snapshot == returned)
    }

    @Test("A11 Focus/Rest manual switches and temporary End preserve authored plan content")
    func manualActions() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated(.idle)
        defer { session.close() }
        let authored = try authoredPlans(session.snapshot)
        let plans = session.snapshot.plannedOccurrences
        try session.perform(action(.focusNow, in: session))
        #expect(session.currentActual?.kind == .focus)
        #expect(session.currentActual?.plannedOccurrenceID == M3AskFirstLabScenario.focusA)
        #expect(session.status?.actions.contains { $0.intent == .focusNow } == false)
        try session.advance(seconds: 1)
        try session.perform(action(.restNow, in: session))
        #expect(session.currentActual?.kind == .rest)
        #expect(session.currentActual?.plannedOccurrenceID == nil)
        #expect(session.status?.presentation(at: session.now).isTemporary == true)
        try session.advance(seconds: 1)
        try session.perform(action(.endTemporary, in: session))
        #expect(session.currentActual?.kind == .idle)
        #expect(session.status?.actions.contains { $0.intent == .endTemporary } == false)
        #expect(session.snapshot.plannedOccurrences == plans)
        #expect(try authoredPlans(session.snapshot) == authored)
    }

    @Test("Early A11 Focus and Rest bind immediately without repeating current as Coming Next",
          arguments: [M3ActualKind.focus, .rest])
    func earlyManualBinding(target: M3ActualKind) throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated(target == .rest ? .focus : .rest)
        defer { session.close() }
        let occurrenceID = target == .rest ? M3AskFirstLabScenario.restB : M3AskFirstLabScenario.focusD
        let nextID = target == .rest ? M3AskFirstLabScenario.restC : M3AskFirstLabScenario.focusE
        let expectedTitle = target == .rest ? "Rest B" : "Focus D"
        let intent: M3TodayCurrentIntent = target == .rest ? .restNow : .focusNow
        let opposite: M3TodayCurrentIntent = target == .rest ? .focusNow : .restNow
        let occurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.occurrenceID == occurrenceID
        })
        let authored = try authoredPlans(session.snapshot)
        if target == .focus {
            // The real A08 owner closes Rest B into Idle in the gap. Give
            // Idle a positive duration before A11 binds Focus D three seconds early.
            try session.advance(to: occurrence.startsAt.addingTimeInterval(-4))
            #expect(session.currentActual?.kind == .idle)
            try session.advance(seconds: 1)
        } else {
            try session.advance(to: occurrence.startsAt.addingTimeInterval(-3))
        }
        #expect(try M3PendingPayload.current(in: session.snapshot.actionEvents)?.status != .awaitingDecision)
        let clickAt = session.now
        let predecessorID = session.currentActual?.executionID
        #expect(occurrence.startsAt.timeIntervalSince(clickAt) == 3)
        try session.perform(action(intent, in: session))

        let current = try #require(session.currentActual)
        let status = try #require(session.status)
        let immediate = status.presentation(at: clickAt)
        #expect(current.kind == target)
        #expect(current.executionID != predecessorID)
        #expect(current.plannedOccurrenceID == occurrenceID)
        #expect(current.startedAt == clickAt)
        #expect(status.current == current)
        #expect(immediate.kind == target)
        #expect(immediate.title == expectedTitle)
        #expect(!immediate.isTemporary)
        #expect(immediate.next?.occurrenceID == nextID)
        #expect(immediate.next?.occurrenceID != current.plannedOccurrenceID)
        #expect(immediate.next?.isPending == false)
        #expect(!immediate.awaitsRecordedTransition)
        #expect(status.refreshAt.map { $0 > occurrence.startsAt } ?? true)

        let recorded = session.snapshot
        let reads = session.snapshotReadCount
        let projections = session.projectionCount
        let atAuthoredStart = status.presentation(at: occurrence.startsAt)
        #expect(atAuthoredStart.kind == target)
        #expect(atAuthoredStart.title == expectedTitle)
        #expect(!atAuthoredStart.awaitsRecordedTransition)
        #expect(atAuthoredStart.actions.contains { $0.intent == opposite })
        #expect(session.snapshot == recorded)
        #expect(session.snapshotReadCount == reads)
        #expect(session.projectionCount == projections)

        // A later real service refresh at that authored start must likewise
        // retain the execution already started by the early manual action.
        try session.advance(to: occurrence.startsAt)
        #expect(session.currentActual == current)
        #expect(session.snapshot.actualIntervals.count == recorded.actualIntervals.count)
        #expect(session.status?.presentation(at: session.now).actions.contains { $0.intent == opposite } == true)
        #expect(try authoredPlans(session.snapshot) == authored)
    }

    @Test("A12 mode changes preserve execution, elapsed origin and all statistics facts")
    func restMode() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated(.restModes)
        defer { session.close() }
        let before = session.snapshot
        let current = session.currentActual
        let initial = session.status?.token
        #expect(session.status?.restMode == .offScreen)
        try session.perform(action(.onScreenRest, in: session))
        #expect(session.status?.restMode == .onScreen)
        #expect(session.currentActual == current)
        #expect(session.snapshot == before)
        #expect(session.status?.token != initial)
        try session.perform(action(.offScreenRest, in: session))
        #expect(session.status?.restMode == .offScreen)
        #expect(session.snapshot == before)
    }

    @Test("A17 same-store recovery explains historical gaps and presents current-time Rest",
          arguments: [true, false])
    func realRecovery(cleanExit: Bool) throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated(.recoveryReady)
        defer { session.close() }
        let path = session.storePath
        let oldID = session.currentActual?.executionID
        let target = M3AskFirstLabScenario.start.addingTimeInterval(65 * 60)
        try session.reopenAndRecover(at: target, cleanExit: cleanExit)
        #expect(session.storePath == path)
        #expect(session.recoveryReceipt != nil)
        #expect(session.currentActual?.kind == .rest)
        #expect(session.currentActual?.executionID != oldID)
        #expect(session.currentActual?.startedAt == target)
        #expect(session.status?.restMode == .onScreen)
        #expect(session.snapshot.actualIntervals.contains {
            $0.kind == (cleanExit ? .unavailable : .unknown) && $0.endedAt == target
        })
        #expect(session.status?.actions.isEmpty == true)
    }

    @Test("Commit failure reloads unchanged durable facts and disables the old card")
    func failedCommit() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { session.close() }
        let before = session.snapshot
        let start = try action(.startPending, in: session)
        try session.failNextPendingCommitForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try session.perform(start) }
        #expect(session.snapshot == before)
        #expect(session.status?.actions.isEmpty == true)
        #expect(session.status?.token != start.token)
        #expect(session.errorMessage != nil)
    }

    @Test("A same-execution external Pending update revokes a rendered action before commit")
    func externalUpdate() throws {
        let session = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { session.close() }
        let start = try action(.startPending, in: session)
        let pending = try #require(session.status?.pending)
        let other = try CoreDataM3DataRepository.open(storeURL: URL(fileURLWithPath: session.storePath))
        defer { try? other.shutdown() }
        _ = try M3AskFirstRuntimeService(repository: other).hidePending(expected: .init(pending),
            at: .init(wallTime: session.now, continuousTime: .init(scopeID: UUID(), seconds: 1)))
        let latest = try other.loadSnapshot()
        #expect(throws: M3TodayCurrentStatusLabSession.Failure.stalePresentation) {
            try session.perform(start)
        }
        #expect(session.snapshot == latest)
        #expect(session.status?.actions.isEmpty == true)
    }

    @Test("Display ticks do no I/O or transitions; closing and replacement revoke commands")
    func ticksAndIsolation() throws {
        let first = try M3TodayCurrentStatusLabSession.openIsolated()
        let second = try M3TodayCurrentStatusLabSession.openIsolated()
        defer { first.close(); second.close() }
        #expect(first.storePath != second.storePath)
        let stale = try action(.startPending, in: first)
        let snapshot = first.snapshot
        let reads = first.snapshotReadCount
        let projects = first.projectionCount
        let immutable = try #require(first.status)
        for seconds in [1, 60, 600, 20_000] {
            _ = immutable.presentation(at: first.now.addingTimeInterval(Double(seconds)))
        }
        #expect(first.snapshot == snapshot)
        #expect(first.snapshotReadCount == reads)
        #expect(first.projectionCount == projects)
        let secondSnapshot = second.snapshot
        #expect(throws: M3TodayCurrentStatusLabSession.Failure.stalePresentation) {
            try second.perform(stale)
        }
        #expect(second.snapshot == secondSnapshot)
        first.close()
        #expect(first.status?.actions.isEmpty == true)
        #expect(throws: M3TodayCurrentStatusLabSession.Failure.closed) { try first.perform(stale) }
    }

    private func action(_ intent: M3TodayCurrentIntent,
                        in session: M3TodayCurrentStatusLabSession) throws -> M3TodayCurrentAction {
        try #require(session.status?.presentation(at: session.now).actions.first { $0.intent == intent })
    }

    private func authoredPlans(_ snapshot: M3DataSnapshot) throws -> [String] {
        try snapshot.planDocuments.flatMap { document in
            let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            return plan.blocks.map {
                "\(document.dateKey)|\($0.id)|\($0.kind)|\($0.startMinute)|\($0.endMinute)|\($0.note)"
            }
        }.sorted()
    }
}
#endif
