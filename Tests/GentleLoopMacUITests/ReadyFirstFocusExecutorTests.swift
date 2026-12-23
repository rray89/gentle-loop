#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Setup's Ready step with the planner app's executor present: the executor
/// runs the plan's blocks and the routine stays off, so Ready must not
/// promise a routine focus at Finish Setup.
@MainActor
@Suite("Ready step with the scheduled executor", .serialized)
struct ReadyFirstFocusExecutorTests {
    @Test("Ready promises no routine focus once the executor owns reminders")
    func readyPromisesNoRoutineFocusUnderExecutor() async throws {
        let h = try ExecutorHarness()
        // Wednesday 2027-02-10 10:00, inside the recommended workday.
        await h.advance(to: try h.instant(600, on: SelectedDayPlanDate(year: 2027, month: 2, day: 10)))
        try await h.openStore()
        var progress = h.store.onboardingProgress
        while progress.currentStep != .ready { progress.moveForward() }

        // Control: without the executor, the routine would begin it.
        #expect(await h.store.onboardingFirstFocus(for: progress) == .atFinish)

        h.makeRunner()
        #expect(h.store.scheduledExecutionOwnsReminders)
        #expect(await h.store.onboardingFirstFocus(for: progress) == nil)

        try await h.store.completeOnboarding(progress)
        #expect(h.store.onboardingProgress.isCompleted)
        #expect(h.store.sessionState.activeIntent == nil)
        await h.close()
    }


    @Test("After Reset and a relaunch before setup, Finish Setup leaves today's reminders on")
    func resetRelaunchKeepsRemindersOn() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([], mode: .automatic)
        h.makeRunner()
        h.runner.start()
        _ = await h.store.send(.resetGentleLoop)
        #expect(h.store.sessionState.automation == .paused(until: .indefinitely))
        #expect(h.store.onboardingProgress.shouldResumeAutomationOnCompletion)

        // A normal quit and relaunch before Finish Setup.
        h.runner.shutdown()
        await h.store.prepareForOrderlyShutdown()
        try await h.openStore()
        h.makeRunner()
        h.runner.start()
        await h.store.synchronizeRuntime()
        #expect(!h.store.remindersPause.isPausedToday)

        var progress = h.store.onboardingProgress
        while progress.currentStep != .ready { progress.moveForward() }
        try await h.store.completeOnboarding(progress)
        #expect(h.store.sessionState.automation == .running)
        #expect(!h.store.remindersPause.isPausedToday)
        await h.close()
    }

    @Test("A pause the user chose still becomes today's reminders pause")
    func userPauseStillRetiresIntoPauseToday() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([], mode: .automatic)
        _ = await h.store.send(.pauseReminders)
        guard case .paused = h.store.sessionState.automation else {
            Issue.record("Pause did not pause automation")
            await h.close()
            return
        }
        h.makeRunner()
        h.runner.start()
        // The migration resumes the legacy automation asynchronously; check
        // the pause only after that resume has run.
        for _ in 0..<2_000 {
            if case .running = h.store.sessionState.automation { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard case .running = h.store.sessionState.automation else {
            Issue.record("The legacy automation was not resumed")
            await h.close()
            return
        }
        #expect(h.store.remindersPause.isPausedToday)
        await h.close()
    }
}
#endif
