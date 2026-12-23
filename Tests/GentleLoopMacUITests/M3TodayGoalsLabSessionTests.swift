#if DEBUG
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("M3-A22 detached goals Lab", .serialized) @MainActor
struct M3TodayGoalsLabSessionTests {
    @Test("Three hand-calculated totals retain raw split and independently cap only Rest percentage")
    func totalsAndCap() throws {
        let balanced = try projection(.balanced)
        #expect(balanced.actualFocusSeconds == 45 * 60)
        #expect(balanced.guidedRestSeconds == 10 * 60)
        #expect(balanced.awaySeconds == 5 * 60)
        #expect(balanced.focusPercentage == 75)
        #expect(balanced.restPercentage == 75)
        let over = try projection(.overGoals)
        #expect(over.actualFocusSeconds == 75 * 60)
        #expect(over.focusPercentage == 125)
        #expect(over.guidedRestSeconds == 10 * 60)
        #expect(over.awaySeconds == 25 * 60)
        #expect(over.restCreditSeconds == 35 * 60)
        #expect(over.restPercentage == 100)
    }

    @Test("Each zero plan omits only its own percentage and retains actual durations")
    func independentZeroPlans() throws {
        let focus = try projection(.zeroFocus)
        #expect(focus.focusPercentage == nil)
        #expect(focus.actualFocusSeconds == 4500)
        #expect(focus.restPercentage == 100)
        let rest = try projection(.zeroRest)
        #expect(rest.focusPercentage == 125)
        #expect(rest.restPercentage == nil)
        #expect(rest.guidedRestSeconds == 600)
        #expect(rest.awaySeconds == 1500)
        let both = try projection(.zeroBoth)
        #expect(both.focusPercentage == nil)
        #expect(both.restPercentage == nil)
        #expect(both.actualFocusSeconds == 4500)
        #expect(both.restCreditSeconds == 2100)
    }

    @Test("Qualification uses individual executions and keeps positive short Away")
    func preciseShortExamples() throws {
        let short = try projection(.shortExecutions)
        #expect(short.excludedExecutionIDs.count == 2)
        #expect(short.actualFocusSeconds == 5)
        #expect(short.guidedRestSeconds == 5)
        #expect(short.awaySeconds == 0.25)
        let away = try projection(.shortAway)
        #expect(abs(away.awaySeconds - 4.999) < 0.000_001)
        #expect(away.restPercentage! > 0)
        #expect(away.actualFocusSeconds == 0)
        #expect(away.guidedRestSeconds == 0)
        #expect(try projection(.openBelowThreshold).actualFocusSeconds == 0)
        #expect(try projection(.openAtThreshold).actualFocusSeconds == 5)
    }

    @Test("Service-produced Pending interruption retains prior missed evidence and credits Away once")
    func pendingAndAwayReasons() throws {
        let session = try M3TodayGoalsLabSession.openIsolated(example: .pendingAway)
        let result = try #require(session.projection, Comment(rawValue: session.errorMessage ?? "Missing projection"))
        #expect(result.actualFocusSeconds == 30 * 60)
        #expect(result.guidedRestSeconds == 0)
        #expect(result.awaySeconds == 60)
        #expect(session.snapshot.lifecycleIntervals.count == 1)
        #expect(session.snapshot.actualIntervals.filter { $0.kind == .away }.count == 1)
        let reasons = result.summaryReasons
        #expect(reasons.contains { $0.kind == .missedNoResponse && $0.occurrenceID == M3AskFirstLabScenario.restB })
        #expect(reasons.contains { $0.kind == .awayInterruption && $0.occurrenceID == M3AskFirstLabScenario.restC })
        #expect(!reasons.contains { $0.kind == .missedNoResponse && $0.occurrenceID == M3AskFirstLabScenario.restC })
        let unanswered = try projection(.noResponse)
        #expect(unanswered.actualFocusSeconds == 50 * 60)
        #expect(unanswered.summaryReasons.contains { $0.kind == .missedNoResponse })
    }

    @Test("Protected service examples distinguish Focus from Idle with no invented Rest")
    func protectedOrigins() throws {
        let focus = try projection(.protectedFocus)
        #expect(focus.actualFocusSeconds == 50 * 60)
        #expect(focus.guidedRestSeconds == 0)
        #expect(focus.summaryReasons.contains { $0.kind == .protectedFocus })
        #expect(focus.summaryReasons.contains { $0.kind == .protectedSuppression })
        let idle = try projection(.protectedIdle)
        #expect(idle.actualFocusSeconds == 0)
        #expect(idle.guidedRestSeconds == 0)
        #expect(idle.summaryReasons.contains { $0.kind == .protectedIdle })
        #expect(!idle.summaryReasons.contains { $0.kind == .protectedFocus })
        #expect(idle.summaryReasons.contains { $0.kind == .protectedSuppression })
    }

    @Test("All examples detach immutable snapshots; unavailable evidence never becomes zero")
    func detachedExamples() throws {
        for example in M3TodayGoalsLabSession.Example.allCases {
            let session = try M3TodayGoalsLabSession.openIsolated(example: example)
            let before = session.snapshot
            if example == .missingEvidence {
                #expect(session.projection == nil)
                #expect(session.errorMessage != nil)
                continue
            }
            let result = try #require(session.projection, Comment(rawValue: "\(example.rawValue): \(session.errorMessage ?? "Missing projection")"))
            for _ in 0..<3 {
                #expect(try M3TodayGoalsProjector.project(snapshot: session.snapshot,
                    day: session.day, observedAt: session.observedAt) == result)
            }
            #expect(session.snapshot == before)
            if example == .nontracked {
                #expect(result.day.workday == nil)
                #expect(result.focusPercentage == nil)
                #expect(result.restPercentage == nil)
            }
        }
    }

    private func projection(_ example: M3TodayGoalsLabSession.Example) throws -> M3TodayGoalsProjection {
        let session = try M3TodayGoalsLabSession.openIsolated(example: example)
        return try #require(session.projection, Comment(rawValue: "\(example.rawValue): \(session.errorMessage ?? "Missing projection")"))
    }
}
#endif
