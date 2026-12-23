#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

/// Journals written by earlier builds still replay after an upgrade.
@Suite("Native journal compatibility")
struct M3NativeJournalCompatibilityTests {
    /// `Resources/LegacyJournals/61425a9-*.json` are run snapshots written by
    /// the 61425a9 build's own executor and kernel, encoded with JSONEncoder:
    /// reminders paused at 550 and resumed inside the next block (its startup
    /// command skips that block), then the screen locked 5 minutes later and
    /// unlocked 5 minutes after that, before the block ended. That build
    /// replayed the skip for the startup command only, so the unlock entered
    /// the block, and it committed that receipt.
    @Test("A run the 61425a9 build wrote, a block skipped on resume and then entered at an unlock, still replays with its own records",
          arguments: [("61425a9-resume-skip-focus", M3ActualKind.focus), ("61425a9-resume-skip-rest", .rest)])
    func resumeSkipJournalFrom61425a9Replays(name: String, entered kind: M3ActualKind) throws {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "LegacyJournals"))
        let snapshot = try JSONDecoder().decode(M3DataSnapshot.self, from: Data(contentsOf: url))
        // What that build recorded: Away while locked, then the skipped block
        // entered at the unlock.
        let away = try #require(snapshot.actualIntervals.first { $0.kind == .away })
        let unlockedAt = try #require(away.endedAt)
        let entered = snapshot.actualIntervals.first { $0.plannedOccurrenceID != nil && $0.startedAt == unlockedAt }
        #expect(entered?.kind == kind, "entered at the unlock: \(String(describing: entered))")

        let audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        // Its unmarked startup skip applies to the startup command only, as
        // that build replayed it.
        #expect(audit.context.startupSkippedOccurrenceID == nil)
    }
}
#endif
