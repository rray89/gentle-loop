#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@Suite("A13 isolated coordinator Lab")
@MainActor
struct M3DisplayOwnershipLabTests {
    @Test("The Lab uses production ownership, fresh fallback evidence, and shared Rest state")
    func labRunsTheCoordinator() throws {
        let session = M3DisplayOwnershipLabSession()
        session.load(.pointerSecondary)
        let state = try #require(session.viewState())
        let oldOwner = try #require(session.controlWindow)
        #expect(oldOwner.displayID == 2)
        #expect(session.openWindows.count == 2)
        #expect(state.remainingSeconds == 179)
        session.sendEscape(toDisplayID: 1)
        #expect(session.openWindows.allSatisfy { !$0.escapeSession.showsConfirmationCard })
        session.sendEscape(toDisplayID: 2)
        #expect(oldOwner.escapeSession.showsConfirmationCard)
        session.movePointerToPrimary()
        session.addDisplay()
        #expect(session.controlWindow === oldOwner)
        #expect(session.evidenceSampleCount == 1)
        #expect(session.openWindows.count == 3)
        session.removeControlDisplay()
        #expect(session.controlWindow?.displayID == 1)
        #expect(session.evidenceSampleCount == 2)
        #expect(session.phaseID == state.phaseID)
        #expect(session.viewState()?.remainingSeconds == state.remainingSeconds)
        #expect(oldOwner.isClosed)
        #expect(!oldOwner.escapeSession.showsConfirmationCard)
        #expect(session.closedCardCount == 0)
        session.sendEscape(toDisplayID: 1)
        #expect(session.openWindows.filter { $0.escapeSession.showsConfirmationCard }.count == 1)
        session.startNextRest()
        #expect(session.phaseID != state.phaseID)
        #expect(session.evidenceSampleCount == 3)
        #expect(session.openWindows.allSatisfy { !$0.escapeSession.showsConfirmationCard })
        session.close()
        #expect(session.openWindows.isEmpty)
        #expect(session.viewState() == nil)
        #expect(session.closedCardCount == 0)
    }

    @Test("Fallback examples inject absent evidence into the real coordinator",
          arguments: [M3DisplayOwnershipLabSession.Example.frontmostFallback, .primaryFallback])
    func labFallbacks(example: M3DisplayOwnershipLabSession.Example) {
        let session = M3DisplayOwnershipLabSession()
        session.load(example)
        #expect(session.controlWindow?.displayID == (example == .frontmostFallback ? 2 : 1))
        #expect(session.evidenceSampleCount == 1)
        session.close()
    }
}
#endif
