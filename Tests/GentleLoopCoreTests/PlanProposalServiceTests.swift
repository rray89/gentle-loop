import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Local plan proposal safety")
struct PlanProposalServiceTests {
    @Test("A confirmed create applies once through the persisted plan authority")
    func confirmedCreateAppliesOnce() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let request = PlanChangeRequest(
            date: fixture.date,
            operation: .create,
            block: fixture.block
        )

        let proposal = try fixture.service.propose(request)
        #expect(proposal.summary.baseRevision == 0)
        #expect(proposal.summary.netAdded == 1)
        #expect(proposal.summary.netChanged == 0)
        #expect(proposal.summary.netMoved == 0)
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)

        let applied = try fixture.service.apply(
            proposalID: try #require(proposal.id),
            hash: try #require(proposal.hash),
            confirmationAcknowledged: true
        )

        #expect(applied.plan.revision == 1)
        #expect(applied.plan.blocks == [fixture.block])
        #expect(try fixture.planService.load(for: fixture.date) == applied.plan)

        let encoded = try JSONEncoder().encode(proposal.summary)
        let object = try #require(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        #expect(object["netAdded"] as? Int == 1)
        #expect(object["netChanged"] as? Int == 0)
        #expect(object["netMoved"] as? Int == 0)
        #expect((object["constraints"] as? [String: Any])?["isValid"]
            as? Bool == true)
    }

    @Test("A CLI proposal cannot bypass an unavailable Weekly interval")
    func proposalRejectsOutsideWorkdayWithoutWrite() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let unavailable = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 8 * 60 + 45, endMinute: 9 * 60 + 15,
            note: "Outside Workday"
        )

        #expect(throws: PlanProposalServiceError.invalidPlan(
            .outsideWorkday(unavailable.id)
        )) {
            try fixture.service.propose(PlanChangeRequest(
                date: fixture.date, operation: .create, block: unavailable
            ))
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)
    }

    @Test("A CLI proposal cannot cross the local 23:59 day boundary")
    func proposalRejectsBeyondLocalDayBoundaryWithoutWrite() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let crossing = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 23 * 60 + 58, endMinute: 24 * 60 + 1,
            note: "Crosses midnight"
        )

        #expect(throws: PlanProposalServiceError.invalidPlan(
            .invalidRange(crossing.id)
        )) {
            try fixture.service.propose(PlanChangeRequest(
                date: fixture.date, operation: .create, block: crossing
            ))
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)
    }

    @Test("An unconfirmed proposal cannot mutate a plan")
    func unconfirmedProposalCannotMutate() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let proposal = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date,
            operation: .create,
            block: fixture.block
        ))

        #expect(throws: PlanProposalServiceError.confirmationRequired) {
            try fixture.service.apply(
                proposalID: try #require(proposal.id),
                hash: try #require(proposal.hash),
                confirmationAcknowledged: false
            )
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)
    }

    @Test("A stale proposal is rejected without overwriting the current plan")
    func staleProposalCannotOverwritePlan() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let proposal = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date,
            operation: .create,
            block: fixture.block
        ))
        let concurrent = SelectedDayPlanBlock(
            id: UUID(), kind: .rest, startMinute: 11 * 60,
            endMinute: 11 * 60 + 15, note: "Concurrent"
        )
        _ = try fixture.planService.save(
            blocks: [concurrent], for: fixture.date, expectedRevision: 0,
            within: fixture.workday
        )

        #expect(throws: PlanProposalServiceError.staleProposal) {
            try fixture.service.apply(
                proposalID: try #require(proposal.id),
                hash: try #require(proposal.hash),
                confirmationAcknowledged: true
            )
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks == [concurrent])
    }

    @Test("Edit and move proposals preserve their M2 contract")
    func editAndMoveProposalsApply() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try fixture.planService.save(
            blocks: [fixture.block], for: fixture.date, expectedRevision: 0,
            within: fixture.workday
        )

        let edited = SelectedDayPlanBlock(
            id: fixture.block.id, kind: .focus,
            startMinute: fixture.block.startMinute,
            endMinute: fixture.block.endMinute, note: "Edited note"
        )
        let edit = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date, operation: .edit, block: edited
        ))
        let editedPlan = try fixture.service.apply(
            proposalID: try #require(edit.id), hash: try #require(edit.hash),
            confirmationAcknowledged: true
        ).plan
        #expect(editedPlan.blocks == [edited])

        let moved = SelectedDayPlanBlock(
            id: edited.id, kind: edited.kind, startMinute: 11 * 60,
            endMinute: 11 * 60 + 15, note: edited.note
        )
        let move = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date, operation: .move, block: moved
        ))
        let movedPlan = try fixture.service.apply(
            proposalID: try #require(move.id), hash: try #require(move.hash),
            confirmationAcknowledged: true
        ).plan
        #expect(move.summary.netMoved == 1)
        #expect(movedPlan.blocks == [moved])
    }

    @Test("An unchanged edit receives no apply token")
    func unchangedEditDoesNotCreateAProposal() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try fixture.planService.save(
            blocks: [fixture.block], for: fixture.date, expectedRevision: 0,
            within: fixture.workday
        )

        let proposal = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date, operation: .edit, block: fixture.block
        ))

        #expect(proposal.id == nil)
        #expect(proposal.hash == nil)
        #expect(proposal.summary.isNoChange)
        #expect(try fixture.planService.load(for: fixture.date).revision == 1)
    }

    @Test("An approved proposal cannot apply after its block becomes elapsed")
    func proposalThatBecomesElapsedBeforeApplyCannotWrite() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-proposal-elapsed-\(UUID())",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        )
        let clock = MutableProposalClock(
            Date(timeIntervalSince1970: 1_786_546_800) // 08:00 PDT
        )
        let planService = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root.appending(
                path: "plans", directoryHint: .isDirectory
            )),
            workdayProvider: FixtureWorkdayProvider(workday: workday),
            editPolicy: SelectedDayPlanEditPolicy(
                now: { clock.now },
                timeZone: try! #require(
                    TimeZone(identifier: "America/Vancouver")
                )
            )
        )
        let service = PlanProposalService(
            planService: planService,
            proposalStore: FilePlanProposalStore(rootURL: root.appending(
                path: "proposals", directoryHint: .isDirectory
            ))
        )
        let block = SelectedDayPlanBlock(
            id: UUID(), kind: .focus, startMinute: 9 * 60,
            endMinute: 9 * 60 + 15, note: "Becomes elapsed"
        )
        let proposal = try service.propose(PlanChangeRequest(
            date: date, operation: .create, block: block
        ))
        clock.now = Date(timeIntervalSince1970: 1_786_554_000) // 10:00 PDT

        #expect(throws: PlanProposalServiceError.pastTimeReadOnly) {
            try service.apply(
                proposalID: try #require(proposal.id),
                hash: try #require(proposal.hash),
                confirmationAcknowledged: true
            )
        }
        #expect(try planService.load(for: date) == .empty(for: date))
    }

    @Test("A CLI edit may change only the end of the Focus in progress, up to the next block")
    func editChangesEndOfFocusInProgress() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-proposal-in-progress-\(UUID())",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        )
        let clock = MutableProposalClock(
            Date(timeIntervalSince1970: 1_786_546_800) // 08:00 PDT
        )
        let planService = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root.appending(
                path: "plans", directoryHint: .isDirectory
            )),
            workdayProvider: FixtureWorkdayProvider(workday: workday),
            editPolicy: .unstarted(now: { clock.now }, timeZoneIdentifier: "America/Vancouver")
        )
        let service = PlanProposalService(
            planService: planService,
            proposalStore: FilePlanProposalStore(rootURL: root.appending(
                path: "proposals", directoryHint: .isDirectory
            ))
        )
        let focus = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 9 * 60,
                                         endMinute: 10 * 60, note: "Writing")
        let rest = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 10 * 60 + 30,
                                        endMinute: 10 * 60 + 45, note: "")
        _ = try planService.save(blocks: [focus, rest], for: date, expectedRevision: 0, within: workday)
        clock.now = Date(timeIntervalSince1970: 1_786_552_200) // 09:30 PDT
        func edit(_ block: SelectedDayPlanBlock) throws -> SelectedDayPlan {
            let proposal = try service.propose(PlanChangeRequest(date: date, operation: .edit, block: block))
            return try service.apply(proposalID: try #require(proposal.id), hash: try #require(proposal.hash),
                                     confirmationAcknowledged: true).plan
        }
        func ending(_ minute: Int, note: String = "Writing") -> SelectedDayPlanBlock {
            .init(id: focus.id, kind: .focus, startMinute: focus.startMinute, endMinute: minute, note: note)
        }
        #expect(try edit(ending(10 * 60 + 20)).blocks.first { $0.id == focus.id }?.endMinute == 10 * 60 + 20)
        #expect(try edit(ending(9 * 60 + 50)).blocks.first { $0.id == focus.id }?.endMinute == 9 * 60 + 50)
        #expect(throws: (any Error).self) { try edit(ending(10 * 60 + 40)) }
        #expect(throws: PlanProposalServiceError.pastTimeReadOnly) { try edit(ending(9 * 60 + 20)) }
        #expect(throws: PlanProposalServiceError.pastTimeReadOnly) { try edit(ending(10 * 60, note: "Renamed")) }
        #expect(try planService.load(for: date).blocks.first { $0.id == focus.id }?.endMinute == 9 * 60 + 50)
    }

    @Test("Hash mismatch and corrupt proposal records cannot mutate a plan")
    func invalidProposalMaterialCannotMutate() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let proposal = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date, operation: .create, block: fixture.block
        ))
        #expect(throws: PlanProposalServiceError.proposalHashMismatch) {
            try fixture.service.apply(
                proposalID: try #require(proposal.id), hash: "not-the-hash",
                confirmationAcknowledged: true
            )
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)

        let proposalID = try #require(proposal.id)
        let other = try fixture.service.propose(PlanChangeRequest(
            date: fixture.date,
            operation: .create,
            block: SelectedDayPlanBlock(
                id: UUID(), kind: .rest, startMinute: 11 * 60,
                endMinute: 11 * 60 + 15, note: "Other proposal"
            )
        ))
        let otherID = try #require(other.id)
        let storedOtherData = try fixture.proposalStore.load(id: otherID)
        let otherData = try #require(storedOtherData)
        try fixture.proposalStore.save(otherData, id: proposalID)
        #expect(throws: PlanProposalServiceError.invalidProposal) {
            try fixture.service.apply(
                proposalID: proposalID, hash: try #require(proposal.hash),
                confirmationAcknowledged: true
            )
        }

        try fixture.proposalStore.save(Data("not-json".utf8), id: proposalID)
        #expect(throws: PlanProposalServiceError.invalidProposal) {
            try fixture.service.apply(
                proposalID: proposalID, hash: try #require(proposal.hash),
                confirmationAcknowledged: true
            )
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)
    }

    @Test("A successful apply remains reported as applied if proposal cleanup fails")
    func applyReportsCleanupPendingAfterCommittedWrite() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let failingStore = RemovalFailingProposalStore(
            wrapped: fixture.proposalStore
        )
        let service = PlanProposalService(
            planService: fixture.planService,
            proposalStore: failingStore
        )
        let proposal = try service.propose(PlanChangeRequest(
            date: fixture.date, operation: .create, block: fixture.block
        ))

        let applied = try service.apply(
            proposalID: try #require(proposal.id), hash: try #require(proposal.hash),
            confirmationAcknowledged: true
        )

        #expect(applied.plan.blocks == [fixture.block])
        #expect(applied.proposalCleanupPending)
        #expect(try fixture.planService.load(for: fixture.date).blocks
            == [fixture.block])
    }

    @Test("CLI dates accept only exact real YYYY-MM-DD values")
    func localCLIDateFormatIsExact() {
        #expect(SelectedDayPlanDate(iso8601Date: "2026-08-12")
            == SelectedDayPlanDate(year: 2026, month: 8, day: 12))
        #expect(SelectedDayPlanDate(iso8601Date: "2026-x-08-12") == nil)
        #expect(SelectedDayPlanDate(iso8601Date: "2026-2-03") == nil)
        #expect(SelectedDayPlanDate(iso8601Date: "2026-02-31") == nil)
    }

    @Test("Delete and live-session operations are rejected before a proposal")
    func excludedOperationsCannotPropose() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        #expect(throws: PlanProposalServiceError.unsupportedOperation(.delete)) {
            try fixture.service.propose(PlanChangeRequest(
                date: fixture.date,
                operation: .delete,
                block: fixture.block
            ))
        }
        #expect(throws: PlanProposalServiceError.unsupportedOperation(.startSession)) {
            try fixture.service.propose(PlanChangeRequest(
                date: fixture.date,
                operation: .startSession,
                block: fixture.block
            ))
        }
        #expect(throws: PlanProposalServiceError.unsupportedOperation(.workdayChange)) {
            try fixture.service.propose(PlanChangeRequest(
                date: fixture.date,
                operation: .workdayChange,
                block: fixture.block
            ))
        }
        #expect(try fixture.planService.load(for: fixture.date).blocks.isEmpty)
    }
}

private struct Fixture {
    let root: URL
    let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
    let workday = SelectedDayPlanWorkday(
        isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
    )
    let block = SelectedDayPlanBlock(
        id: UUID(), kind: .focus, startMinute: 10 * 60,
        endMinute: 10 * 60 + 15, note: "Draft proposal"
    )
    let planService: PlanCommandService
    let proposalStore: FilePlanProposalStore
    let service: PlanProposalService

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-proposal-\(UUID())", directoryHint: .isDirectory
        )
        let planStore = FileSelectedDayPlanStore(rootURL: root.appending(
            path: "plans", directoryHint: .isDirectory
        ))
        let provider = FixtureWorkdayProvider(workday: workday)
        planService = PlanCommandService(
            store: planStore, workdayProvider: provider
        )
        proposalStore = FilePlanProposalStore(rootURL: root.appending(
            path: "proposals", directoryHint: .isDirectory
        ))
        service = PlanProposalService(
            planService: planService,
            proposalStore: proposalStore,
            makeID: UUID.init
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private struct FixtureWorkdayProvider: SelectedDayPlanWorkdayProviding {
    let workday: SelectedDayPlanWorkday

    func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
        workday
    }
}

private final class RemovalFailingProposalStore:
    PlanProposalStoring,
    @unchecked Sendable
{
    let wrapped: FilePlanProposalStore

    init(wrapped: FilePlanProposalStore) {
        self.wrapped = wrapped
    }

    func load(id: UUID) throws -> Data? {
        try wrapped.load(id: id)
    }

    func save(_ data: Data, id: UUID) throws {
        try wrapped.save(data, id: id)
    }

    func remove(id: UUID) throws {
        throw RemovalFailure.failed
    }
}

private enum RemovalFailure: Error { case failed }

private final class MutableProposalClock: @unchecked Sendable {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}
