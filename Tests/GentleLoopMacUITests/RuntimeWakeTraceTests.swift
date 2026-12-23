#if DEBUG
import Testing
@testable import GentleLoopMacUI

@Suite("Runtime wake trace gate")
struct RuntimeWakeTraceTests {
    @Test("The trace is off unless the process opts in with exactly 1")
    func optIn() {
        #expect(!RuntimeWakeTrace.enabled(in: [:]))
        for value in ["0", "", "true", "yes", " 1"] {
            #expect(!RuntimeWakeTrace.enabled(in: [RuntimeWakeTrace.environmentKey: value]), "\(value)")
        }
        #expect(RuntimeWakeTrace.enabled(in: [RuntimeWakeTrace.environmentKey: "1"]))
        // The test process itself does not opt in.
        #expect(!RuntimeWakeTrace.isEnabled)
    }
}
#endif
