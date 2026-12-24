import Testing
@testable import GentleLoopMacUI

@Suite("Lab capability")
struct LabCapabilityTests {
    @Test("Release capability gate ignores hostile Lab and fixture arguments")
    func disabledCapability() throws {
        #expect(try AppLaunchConfiguration.resolve(arguments: [
            "Gentle Loop", "--gl-ui-testing", "--gl-temporal-lab",
            "--gl-time", "2000-01-01T00:00:00Z", "--gl-speed", "60",
            "--gl-temporary-store", "/private/tmp/gentle-loop-hostile-lab",
        ], allowsFixtures: false) == .live)
    }
}
