#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@Suite("A Debug acceptance launch never changes the real login item")
@MainActor
struct LaunchAtLoginIsolationTests {
    @Test func anAcceptanceRootGetsAVolatileManager() throws {
        let requested = VolatileLaunchAtLoginManager(isEnabled: true)
        let ordinary = LaunchAtLogin.live(requested, arguments: ["Gentle Loop"])
        #expect(ordinary === requested)
        let check = LaunchAtLogin.live(requested, arguments: [
            "Gentle Loop", "--gl-history-production-check-root",
            "/private/tmp/gentle-loop-history-production-check-\(UUID().uuidString)",
        ])
        #expect(check !== requested)
        #expect(check is VolatileLaunchAtLoginManager)
        try check.setEnabled(false)
        #expect(requested.isEnabled)
    }
}
#endif
