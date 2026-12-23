#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A08 Lab panel loading") @MainActor
struct M3AskFirstLabPanelTests {
    @Test("Loading notifies the parent with the loaded date and leaves later picker edits alone")
    func loadNotifiesParentOnlyAtLoad() throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a08-picker-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try TemporalLabStorage(root: root)
        let originalJumpDate = Date(timeIntervalSince1970: 1_790_067_600) // 2026-09-22 09:00 UTC
        let reading = ClockReading(
            wallTime: originalJumpDate,
            continuousTime: ContinuousClockReading(scopeID: UUID(), seconds: 0)
        )
        let repository = try CoreDataM3DataRepository.open(storeURL: storage.repositoryURL)
        defer { try? repository.shutdown() }
        let session = try TemporalLabSession(
            storage: storage,
            repository: repository,
            clock: TemporalLabClock(source: { reading })
        )
        var jumpDate = originalJumpDate
        var loadCallbackCount = 0
        let panel = M3AskFirstLabPanel(session: session) { loadedAt in
            jumpDate = loadedAt
            loadCallbackCount += 1
        }

        try panel.loadScenarioAndNotifyParent()

        #expect(session.clock.read().wallTime == M3AskFirstLabScenario.start)
        #expect(jumpDate == M3AskFirstLabScenario.start)
        #expect(loadCallbackCount == 1)

        let userSelectedDate = M3AskFirstLabScenario.start.addingTimeInterval(86_400)
        jumpDate = userSelectedDate
        try session.stepClock(seconds: 1)
        #expect(session.clock.read().wallTime == M3AskFirstLabScenario.start.addingTimeInterval(1))
        #expect(jumpDate == userSelectedDate)
        #expect(loadCallbackCount == 1)
    }
}
#endif
