import Foundation
import Testing
@testable import GentleLoopCore

@Suite("Selected-day reminder revision rebasing")
struct SelectedDayPlanReminderRebaseTests {
    @Test("only unchanged transition topology carries delivery evidence into another authored revision")
    func topologyValidation() throws {
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let source = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 780, endMinute: 840, note: "Focus")
        let next = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 870, endMinute: 885, note: "Rest")
        let before = SelectedDayPlan(date: day, revision: 1, blocks: [source, next])
        var runtime = try SelectedDayPlanReminderRuntime(plan: before, currentBlockID: source.id)
        runtime.advance(to: 865)
        let evidence = try #require(runtime.occurrence)
        func replacement(_ blocks: [SelectedDayPlanBlock]) -> SelectedDayPlan { .init(date: day, revision: 2, blocks: blocks) }
        let later = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 960, endMinute: 990, note: "Unrelated")
        let renamed = SelectedDayPlanBlock(id: next.id, kind: next.kind, startMinute: next.startMinute, endMinute: next.endMinute, note: "New display title")
        let retained = try #require(evidence.rebased(from: before, to: replacement([source, renamed, later])))
        #expect(retained.planRevision == 2)
        #expect(retained.phase == .headsUpDelivered)
        #expect(retained.latestMinute == 865)
        let inserted = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 840, endMinute: 850, note: "New immediate successor")
        let changed: [[SelectedDayPlanBlock]] = [
            [source, inserted, next], [source, later],
            [source, .init(id: next.id, kind: .focus, startMinute: 870, endMinute: 885, note: "")],
            [source, .init(id: next.id, kind: .rest, startMinute: 871, endMinute: 885, note: "")],
            [source, .init(id: next.id, kind: .rest, startMinute: 870, endMinute: 886, note: "")],
            [.init(id: source.id, kind: .focus, startMinute: 780, endMinute: 841, note: ""), next],
            [source, .init(id: next.id, kind: .rest, startMinute: 870, endMinute: 885, note: "", startPolicyOverride: .askFirst)],
        ]
        for blocks in changed {
            try replacement(blocks).validate()
            #expect(evidence.rebased(from: before, to: replacement(blocks)) == nil)
        }
        #expect(evidence.rebased(from: replacement(before.blocks), to: replacement(before.blocks)) == nil,
                "Matching IDs cannot substitute for evidence at the previous revision")
    }
}
