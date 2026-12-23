#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@Suite("M3-A21 recorded boundary examples") @MainActor
struct M3TodayTimelineRecordedExamplesTests {
    @Test("The inspectable Pending to Away example keeps one linked Actual at the Focus boundary")
    func pendingAwayExample() throws {
        let session = try M3TodayTimelineLabSession.openIsolated(example: .pendingAway)
        defer { removePrivateStore(for: session) }
        #expect(session.errorMessage == nil)
        let projection = try #require(session.projection)
        let snapshot = session.snapshot
        let boundaryAt = M3AskFirstLabScenario.start.addingTimeInterval(21 * 60)
        #expect(session.observedAt == boundaryAt.addingTimeInterval(5))
        #expect(snapshot.actualIntervals.map(\.kind) == [.idle, .focus, .away])
        let focus = try #require(snapshot.actualIntervals.first { $0.kind == .focus })
        let away = try #require(snapshot.actualIntervals.first { $0.kind == .away })
        #expect(focus.startedAt == M3AskFirstLabScenario.start.addingTimeInterval(60))
        #expect(focus.endedAt == boundaryAt)
        #expect(away.startedAt == focus.endedAt)
        #expect(away.endedAt == nil)
        #expect(snapshot.runtime?.activeExecutionID == away.executionID)
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        #expect(pending.status == .interruptedByAway)
        #expect(pending.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(pending.askFirst?.continuingFocusExecutionID == focus.executionID)
        #expect(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).allSatisfy {
            $0.1.kind != .missedNoResponse
        })

        let evidence = try JSONDecoder().decode(
            M3AwayActualEvidence.self, from: try #require(away.evidencePayload)
        )
        let lifecycle = try #require(snapshot.lifecycleIntervals.first)
        #expect(snapshot.lifecycleIntervals.count == 1)
        #expect(evidence.lifecycleIntervalID == lifecycle.intervalID)
        #expect(evidence.activeReasons == [.locked])
        #expect(evidence.signalAt == boundaryAt)
        #expect(lifecycle.startedAt == boundaryAt)
        #expect(lifecycle.endedAt == nil)
        let lifecycleEvidence = try JSONDecoder().decode(
            M3AwayLifecycleEvidence.self, from: try #require(lifecycle.evidencePayload)
        )
        #expect(lifecycleEvidence.activeReasons == [.locked])
        #expect(lifecycleEvidence.lastEvent.at == boundaryAt)

        let closedFocus = try #require(projection.completedActual.first { $0.recordID == focus.executionID })
        let visibleAway = try #require(projection.presentation(at: session.observedAt).openSegment)
        #expect(closedFocus.source == .actual(focus))
        #expect(closedFocus.explanation.contains("interrupted by Away"))
        #expect(visibleAway.source == .actual(away))
        #expect(visibleAway.explanation.contains("screen locked"))
        #expect(visibleAway.start == closedFocus.end)
        #expect(visibleAway.end == session.observedAt)
        #expect(projection.completedActual.filter { $0.kind == .away }.isEmpty)
        #expect(visibleAway.recordID == away.executionID)
        #expect(visibleAway.recordID != lifecycle.intervalID)
        #expect(projection.openActual?.interval == away)
        #expect(snapshot.actualIntervals.allSatisfy { $0.workdaySnapshot == projection.day.workday })
        try expectAuthoredPlanAndDetachedStore(session)
    }

    @Test("The inspectable tracking-end example is settled at the immutable Workday cutoff")
    func trackingEndExample() throws {
        let session = try M3TodayTimelineLabSession.openIsolated(example: .trackingEnd)
        defer { removePrivateStore(for: session) }
        #expect(session.errorMessage == nil)
        let projection = try #require(session.projection)
        let snapshot = session.snapshot
        let cutoff = M3AskFirstLabScenario.workdayEnd
        #expect(session.observedAt == cutoff.addingTimeInterval(60))
        #expect(snapshot.actualIntervals.map(\.kind) == [.idle, .focus])
        #expect(snapshot.actualIntervals.allSatisfy { $0.endedAt != nil })
        let focus = try #require(snapshot.actualIntervals.first { $0.kind == .focus })
        #expect(focus.startedAt == M3AskFirstLabScenario.start.addingTimeInterval(60))
        #expect(focus.endedAt == cutoff)
        #expect(focus.workdaySnapshot?.endsAt == cutoff)
        #expect(projection.day.workday == focus.workdaySnapshot)
        #expect(snapshot.runtime?.activeExecutionID == nil)
        #expect(projection.openActual == nil)
        let presentation = projection.presentation(at: session.observedAt.addingTimeInterval(3600))
        #expect(presentation.openSegment == nil)
        #expect(presentation.issue == nil)
        let closedFocus = try #require(projection.completedActual.first { $0.recordID == focus.executionID })
        #expect(closedFocus.end == cutoff)
        #expect(closedFocus.sourceEnd == cutoff)
        #expect(closedFocus.source == .actual(focus))
        #expect(try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .closed)
        let missed = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
            .filter { $0.1.kind == .missedNoResponse }
        #expect(Set(missed.map { $0.1.occurrenceID })
                == Set([M3AskFirstLabScenario.restB, M3AskFirstLabScenario.restC]))
        #expect(missed.allSatisfy { $0.1.continuingFocusExecutionID == focus.executionID })
        #expect(missed.allSatisfy { $0.0.occurredAt == session.observedAt })
        #expect(closedFocus.explanation.contains("Missed"))
        try expectAuthoredPlanAndDetachedStore(session)
    }

    private func expectAuthoredPlanAndDetachedStore(_ session: M3TodayTimelineLabSession) throws {
        let authored = try M3AskFirstLabScenario.make(identity: UUID()).plannedOccurrences
        let projection = try #require(session.projection)
        #expect(session.snapshot.plannedOccurrences == authored)
        #expect(projection.planned.map(\.source) == authored.map(M3TodayTimelineSource.planned))
        #expect(session.snapshotReadCount == 1)
        #expect(session.projectionCount == 1)
        #expect(session.storePath.contains("gentle-loop-a21-"))
        let reopened = try CoreDataM3DataRepository.open(storeURL: URL(fileURLWithPath: session.storePath))
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == session.snapshot)
    }

    private func removePrivateStore(for session: M3TodayTimelineLabSession) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: session.storePath).deletingLastPathComponent())
    }
}
#endif
