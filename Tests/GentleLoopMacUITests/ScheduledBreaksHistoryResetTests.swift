#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Reset and Clear History cover the days scheduled breaks ran from the
/// calendar, not only the planner app's own records.
@MainActor
@Suite("Reset and Clear History include scheduled-breaks days", .serialized)
struct ScheduledBreaksHistoryResetTests {
    private func block(_ kind: SelectedDayPlanBlockKind, _ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: kind, startMinute: start, endMinute: end, note: "")
    }

    private func reader(_ h: ExecutorHarness) throws -> M3ScheduledHistoryReader {
        M3ScheduledHistoryReader(calendarDirectory: h.admission.calendarDirectory,
            calendar: try #require(h.store.scheduledExecutionRepository?.rootAdmission?.stamp), historyCutoff: { nil },
            executingRun: { h.runner?.executingRun })
    }

    /// Day stores, their links, and days renamed out but not yet removed.
    private func dayNames(_ h: ExecutorHarness) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: h.admission.calendarDirectory.path)
            .filter { $0.hasPrefix("native-day-") || $0.hasPrefix("native-link-") || $0.hasPrefix("retired-history-") }
            .sorted()
    }

    /// Runs Focus 9:00–10:00 and Rest 10:00–10:15 on the harness day, to 10:20.
    private func runDay(_ h: ExecutorHarness) async throws {
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 620)
    }

    @Test("Reset removes every scheduled-breaks day, and the executor starts again after setup")
    func resetRemovesScheduledDays() async throws {
        let h = try ExecutorHarness()
        try await runDay(h)
        let before = try reader(h)
        #expect(before.day(h.day.storageKey, observedAt: h.clock.now)?.hasRecords == true)
        #expect(!(try dayNames(h)).isEmpty)

        #expect(await h.store.send(.resetGentleLoop) == [.openOnboarding])
        #expect(try dayNames(h).isEmpty)
        let after = try reader(h)
        #expect(after.recordedDayKeys().isEmpty)
        #expect(after.day(h.day.storageKey, observedAt: h.clock.now)?.hasRecords != true)

        var progress = h.store.onboardingProgress
        while progress.currentStep != .ready { progress.moveForward() }
        try await h.store.completeOnboarding(progress)
        // Setup after Reset saves a workday for today and a plan: the executor opens a new run.
        let calendar = try #require(h.store.futureWorkdayService)
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 1020), replacing: calendar.load(for: h.day))
        _ = h.store.refreshPlanAuthority()
        let plans = try #require(h.store.planCommandService)
        _ = try plans.save(blocks: [block(.focus, 660, 700)], for: h.day, expectedRevision: 0,
                           within: plans.workday(for: h.day))
        h.runner.calendarMayHaveChanged()
        await h.advance(to: h.clock.now.addingTimeInterval(60))
        #expect(h.runner.phaseForTesting == .running, "phase: \(h.runner.phaseForTesting)")
        #expect(h.runner.leaseForTesting != nil)
        await h.close()
    }

    @Test("Reset leaves the day of a run whose store has not detached")
    func resetKeepsUndetachedRun() async throws {
        let h = try ExecutorHarness()
        try await runDay(h)
        let open = try #require(h.runner.leaseForTesting)
        open.shutdownFailuresForTesting = 5
        let before = try dayNames(h)
        #expect(await h.store.send(.resetGentleLoop) == [.openOnboarding])
        #expect(h.runner.closingLeaseForTesting === open)
        #expect(try dayNames(h) == before)
        open.shutdownFailuresForTesting = 0
        await h.close()
    }

    @Test("Clear History's confirmation counts the scheduled-breaks records it removes")
    func clearPreviewCountsScheduledRecords() async throws {
        let h = try ExecutorHarness()
        try await runDay(h)
        h.runner.shutdown()
        // The next Tuesday: the cutoff is that week's Monday, after the run's day.
        await h.advance(to: try h.instant(600, on: SelectedDayPlanDate(year: 2027, month: 2, day: 16)))
        let recorded = try reader(h).day(h.day.storageKey, observedAt: h.clock.now)?.intervals ?? []
        try #require(!recorded.isEmpty)

        let model = h.store.makeHistorySettingsModel()
        await model.openPreview()
        let preview = try #require(model.preview, Comment(rawValue: model.error ?? model.unavailableReason))
        #expect(preview.scheduledBreaksEligibleCount == recorded.count)
        #expect(preview.scheduledBreaksRetainedCount == 0)
        #expect(preview.totalEligibleCount == preview.eligibleCount + recorded.count)
        model.cancel()
        await h.close()
    }
}
#endif
