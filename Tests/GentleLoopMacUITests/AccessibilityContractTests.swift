import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Accessibility automation contract")
struct AccessibilityContractTests {
    @Test("The fixed V1 identifier contract is globally unique")
    func fixedContractIsUnique() {
        let identifiers = AccessibilityID.v1AutomationContract

        #expect(identifiers.count == Set(identifiers).count)
        #expect(identifiers.contains(AccessibilityID.statusItem))
        #expect(identifiers.contains(AccessibilityID.popoverOpenMain))
        #expect(identifiers.contains(AccessibilityID.navToday))
        #expect(identifiers.contains(AccessibilityID.navSchedule))
        #expect(identifiers.contains(AccessibilityID.navInsights))
        #expect(identifiers.contains(AccessibilityID.navSettings))
        #expect(identifiers.contains(AccessibilityID.breakEnd))
        #expect(
            identifiers.contains(AccessibilityID.breakEmergencyEnd)
        )
        #expect(
            Set(StatusControl.allCases.map(
                AccessibilityID.popoverControl
            )).isSubset(of: Set(identifiers))
        )
        #expect(
            Set(StatusControl.allCases.map(
                AccessibilityID.todayControl
            )).isSubset(of: Set(identifiers))
        )
    }
}
