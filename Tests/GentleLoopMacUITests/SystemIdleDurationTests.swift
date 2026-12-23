import CoreGraphics
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("System idle reading")
struct SystemIdleDurationTests {
    @Test("Idle time is read from the last input event of any type")
    @MainActor
    func readsAnyInputEvent() {
        var requests: [(CGEventSourceStateID, UInt32)] = []
        let duration = SystemInterruptionProtectionMonitor
            .systemIdleDuration { stateID, eventType in
                requests.append((stateID, eventType.rawValue))
                return 42
            }

        #expect(duration == 42)
        #expect(requests.count == 1)
        #expect(requests.first?.0 == .combinedSessionState)
        // kCGAnyInputEventType is ((CGEventType)(~0)). `.null` (0) reads
        // the time since boot, which made every live reading look idle.
        #expect(requests.first?.1 == UInt32.max)
        #expect(requests.first?.1 != CGEventType.null.rawValue)
    }

    @Test(
        "An unusable reading is reported as no reading",
        arguments: [-1, Double.nan, Double.infinity]
    )
    @MainActor
    func rejectsUnusableReading(raw: Double) {
        let duration = SystemInterruptionProtectionMonitor
            .systemIdleDuration { _, _ in raw }

        #expect(duration == nil)
    }
}
