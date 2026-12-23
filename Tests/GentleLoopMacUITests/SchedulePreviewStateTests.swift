import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M1 Schedule preview state")
struct SchedulePreviewStateTests {
    @Test("Fixture is a fixed Monday-through-Sunday next week")
    func fixtureWeekAndWorkdaysAreDeterministic() {
        let state = SchedulePreviewState.m1Fixture()

        #expect(state.days.map(\.weekday) == [
            .monday,
            .tuesday,
            .wednesday,
            .thursday,
            .friday,
            .saturday,
            .sunday,
        ])
        #expect(state.days.prefix(5).allSatisfy {
            $0.workday.enabled
                && $0.workday.startMinute == 9 * 60
                && $0.workday.endMinute == 20 * 60
        })
        #expect(state.days.suffix(2).allSatisfy {
            !$0.workday.enabled
        })
    }

    @Test("Clicking a blank enabled slot creates a selected neutral draft")
    func blankSlotCreatesDraft() {
        var state = SchedulePreviewState.m1Fixture()
        let originalCount = state.blocks.count

        let created = state.createDraft(
            on: .tuesday,
            at: 10 * 60 + 15,
            id: UUID(
                uuidString: "00000000-0000-0000-0000-0000000000d1"
            )!
        )

        #expect(created)
        #expect(state.blocks.count == originalCount + 1)
        #expect(state.selectedBlock?.weekday == .tuesday)
        #expect(state.selectedBlock?.startMinute == 10 * 60 + 15)
        #expect(state.selectedBlock?.endMinute == 10 * 60 + 45)
        #expect(state.selectedBlock?.kind == nil)
    }

    @Test("Slots outside the enabled Workday remain unavailable")
    func outsideWorkdayDoesNotCreateDraft() {
        var state = SchedulePreviewState.m1Fixture()
        let originalBlocks = state.blocks

        let beforeWorkday = state.createDraft(
            on: .monday,
            at: 8 * 60 + 45,
            id: UUID()
        )
        let weekend = state.createDraft(
            on: .saturday,
            at: 10 * 60,
            id: UUID()
        )

        #expect(!beforeWorkday)
        #expect(!weekend)
        #expect(state.blocks == originalBlocks)
    }

    @Test("The direct editor can delete the selected preview block")
    func deleteRemovesSelectedBlock() {
        var state = SchedulePreviewState.m1Fixture()
        let selectedID = state.selectedBlockID

        #expect(selectedID != nil)
        let deleted = state.deleteSelectedBlock()

        #expect(deleted)
        #expect(!state.blocks.contains { $0.id == selectedID })
        #expect(state.selectedBlockID == nil)
    }
}
