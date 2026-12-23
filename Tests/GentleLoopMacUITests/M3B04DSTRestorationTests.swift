#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B04 exact old-block Undo", .serialized)
@MainActor
struct M3B04DSTRestorationTests {
    @Test("current exact deletion receipt restores old short elapsed identity, UTC and evidence")
    func exactUndo() throws {
        let f = try Fixture(); defer { f.close() }
        let deletion = try f.delete()
        #expect(deletion.plan.blocks.isEmpty)
        #expect(deletion.plan.resolutionEvidence == f.plan.resolutionEvidence)
        #expect(deletion.plan.tombstonedBlockIDs == [f.block.id])
        let restored = try f.session.planService.restore(deletion.receipt, expectedRevision: deletion.plan.revision,
                                                        within: f.workday())
        #expect(restored.blocks == [f.block])
        #expect(restored.revision == deletion.plan.revision + 1)
        #expect(restored.tombstonedBlockIDs.isEmpty)
        #expect(restored.resolutionEvidence == f.plan.resolutionEvidence)
        let snapshot = try f.session.repository.loadSnapshot()
        let row = try #require(snapshot.plannedOccurrences.first)
        #expect(snapshot.plannedOccurrences.count == 1)
        #expect(row.occurrenceID == f.row.occurrenceID)
        #expect(row.startsAt == f.row.startsAt && row.endsAt == f.row.endsAt)
        #expect(row.endsAt.timeIntervalSince(row.startsAt) == 120)
        #expect(row.anchorTimeZoneIdentifier == f.row.anchorTimeZoneIdentifier)
        #expect(row.planRevision == restored.revision)
        #expect(try f.session.planService.save(blocks: restored.blocks, for: restored.date,
            expectedRevision: restored.revision, within: f.workday()) == restored)
        #expect(try f.session.repository.loadSnapshot() == snapshot)
        #expect(throws: PlanCommandServiceError.staleRevision(expected: deletion.plan.revision, actual: restored.revision)) {
            try f.session.planService.restore(deletion.receipt, expectedRevision: deletion.plan.revision, within: f.workday())
        }
        #expect(try f.session.repository.loadSnapshot() == snapshot)
        try f.session.close()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.session.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == snapshot)
        print("B04 Undo: tzdb=\(TimeZone.timeZoneDataVersion) 119→181/120s restored exact ID/UTC/evidence; one row; duplicate refused; reopened unchanged")
    }

    @Test("tombstone alone, altered resurrection and fresh short authoring cannot gain the exemption")
    func unauthorized() throws {
        let f = try Fixture(); defer { f.close() }
        let deletion = try f.delete()
        let before = try f.session.repository.loadSnapshot()
        let altered = SelectedDayPlanBlock(id: f.block.id, kind: f.block.kind, startMinute: f.block.startMinute,
                                           endMinute: f.block.endMinute, note: "Altered after deletion")
        for block in [f.block, altered] {
            #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
                try f.session.planService.save(blocks: [block], for: f.plan.date,
                    expectedRevision: deletion.plan.revision, within: f.workday())
            }
            #expect(try f.session.repository.loadSnapshot() == before)
        }
        let fresh = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: f.block.startMinute,
                                        endMinute: f.block.endMinute, note: "Fresh short block")
        #expect(throws: PlanCommandServiceError.invalidPlan(.durationBelowMinimum(fresh.id))) {
            try f.session.planService.save(blocks: [fresh], for: f.plan.date,
                expectedRevision: deletion.plan.revision, within: f.workday())
        }
        #expect(try f.session.repository.loadSnapshot() == before)
        let direct = SelectedDayPlan(date: f.plan.date, revision: deletion.plan.revision + 1, blocks: [f.block],
                                     resolutionEvidence: deletion.plan.resolutionEvidence)
        let now = f.session.sample.now
        let adapter = M3SelectedDayPlanStore(repository: f.session.repository, timeZone: f.session.sample.zone,
                                             observationClock: { now })
        #expect(throws: PlanCommandServiceError.invalidPlan(.durationBelowMinimum(f.block.id))) {
            try adapter.replace(direct, expectedRevision: deletion.plan.revision, validating: { _ in })
        }
        #expect(try f.session.repository.loadSnapshot() == before)
    }

    @Test("wrong revision, stale receipt and elapsed restoration refuse without a write")
    func staleAndElapsed() throws {
        let f = try Fixture(); defer { f.close() }
        let deletion = try f.delete()
        let before = try f.session.repository.loadSnapshot()
        #expect(throws: PlanCommandServiceError.staleRevision(expected: f.plan.revision, actual: deletion.plan.revision)) {
            try f.session.planService.restore(deletion.receipt, expectedRevision: f.plan.revision, within: f.workday())
        }
        #expect(try f.session.repository.loadSnapshot() == before)
        let startedAt = f.row.startsAt
        let past = PlanCommandService(store: M3SelectedDayPlanStore(repository: f.session.repository, timeZone: f.session.sample.zone),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                configurationStore: M3GentleLoopConfigurationStore(repository: f.session.repository)),
            editPolicy: .unstarted(now: { startedAt }, timeZoneIdentifier: f.session.sample.zone.identifier))
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try past.restore(deletion.receipt, expectedRevision: deletion.plan.revision, within: f.workday())
        }
        #expect(try f.session.repository.loadSnapshot() == before)
        let next = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: f.session.sample.upperMinute + 30,
                                       endMinute: f.session.sample.upperMinute + 40, note: "Concurrent winner")
        let winner = try f.session.planService.save(blocks: [next], for: f.plan.date,
                                                    expectedRevision: deletion.plan.revision, within: f.workday())
        let after = try f.session.repository.loadSnapshot()
        for expected in [deletion.plan.revision, winner.revision] {
            #expect(throws: (any Error).self) {
                try f.session.planService.restore(deletion.receipt, expectedRevision: expected, within: f.workday())
            }
            #expect(try f.session.repository.loadSnapshot() == after)
        }
    }

    @Test("a genuine locked validation result cannot authorize a changed proposal or current plan")
    func exactValidationBinding() throws {
        let f = try Fixture(); defer { f.close() }
        let deletion = try f.delete()
        let before = try f.session.repository.loadSnapshot()
        let now = f.session.sample.now
        let capture = CapturingStore(base: M3SelectedDayPlanStore(repository: f.session.repository,
            timeZone: f.session.sample.zone, observationClock: { now }))
        let command = PlanCommandService(store: capture,
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                configurationStore: M3GentleLoopConfigurationStore(repository: f.session.repository)),
            editPolicy: .unstarted(now: { now }, timeZoneIdentifier: f.session.sample.zone.identifier))
        #expect(throws: CaptureError.captured) {
            try command.restore(deletion.receipt, expectedRevision: deletion.plan.revision, within: f.workday())
        }
        let proof = try #require(capture.proof)
        #expect(try f.session.repository.loadSnapshot() == before)
        for change in ["note", "time", "identity"] {
            let block = SelectedDayPlanBlock(id: change == "identity" ? UUID() : f.block.id, kind: f.block.kind,
                startMinute: change == "time" ? f.block.startMinute - 1 : f.block.startMinute,
                endMinute: f.block.endMinute, note: change == "note" ? "Changed proposal" : f.block.note)
            let proposed = SelectedDayPlan(date: f.plan.date, revision: proof.proposedPlan.revision, blocks: [block],
                                            resolutionEvidence: proof.proposedPlan.resolutionEvidence)
            let context = try f.session.repository.selectedDayResolutionContext(for: f.plan.date,
                expectedRevision: deletion.plan.revision, timeZone: f.session.sample.zone)
            #expect(throws: M3SelectedDayResolutionError.staleContext) {
                try f.session.repository.replacePlanDocument(.init(proposedPlan: proposed, expectedContext: context),
                                                               validatingRestoration: { _ in proof })
            }
            #expect(try f.session.repository.loadSnapshot() == before)
        }
        let changedCurrent = SelectedDayPlan(date: f.plan.date, revision: deletion.plan.revision, blocks: [],
            tombstonedBlockIDs: [f.block.id, UUID()], resolutionEvidence: deletion.plan.resolutionEvidence)
        try f.session.repository.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: before.runtime,
            quarantine: [], planDocuments: [.init(dateKey: f.plan.date.storageKey, payload: try JSONEncoder().encode(changedCurrent))],
            deviceIdentities: before.deviceIdentities))
        let changed = try f.session.repository.loadSnapshot()
        let context = try f.session.repository.selectedDayResolutionContext(for: f.plan.date,
            expectedRevision: deletion.plan.revision, timeZone: f.session.sample.zone)
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.session.repository.replacePlanDocument(.init(proposedPlan: proof.proposedPlan, expectedContext: context),
                                                           validatingRestoration: { _ in proof })
        }
        #expect(try f.session.repository.loadSnapshot() == changed)
    }

    @MainActor
    private struct Fixture {
        let session: M3B04DSTLabSession
        let block: SelectedDayPlanBlock
        let plan: SelectedDayPlan
        let row: M3PlannedOccurrence
        init() throws {
            session = try M3B04DSTLabSession(scenario: .spanningGap)
            block = .init(id: UUID(), kind: .focus, startMinute: session.sample.lowerMinute - 1,
                          endMinute: session.sample.upperMinute + 1, note: "Supported existing short interval")
            plan = .init(date: session.sample.date, revision: 1, blocks: [block],
                resolutionEvidence: .init(anchorTimeZoneIdentifier: session.sample.zone.identifier,
                                         timeZoneDatabaseVersion: TimeZone.timeZoneDataVersion))
            row = .init(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: plan.revision, kind: .focus,
                startsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: session.sample.zone),
                endsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: session.sample.zone),
                anchorTimeZoneIdentifier: session.sample.zone.identifier)
            try session.repository.install(.init(plannedOccurrences: [row], actualIntervals: [], runtime: session.snapshot.runtime,
                quarantine: [], planDocuments: [.init(dateKey: plan.date.storageKey, payload: try JSONEncoder().encode(plan))],
                deviceIdentities: session.snapshot.deviceIdentities))
        }
        func workday() throws -> SelectedDayPlanWorkday { try session.planService.workday(for: plan.date) }
        func delete() throws -> SelectedDayPlanDeletion {
            try session.planService.delete(block, for: plan.date, expectedRevision: plan.revision, within: workday())
        }
        func close() { try? session.close(); try? FileManager.default.removeItem(at: session.rootURL) }
    }

    private enum CaptureError: Error { case captured }
    /// Captures only a real PlanCommandService result, then deliberately aborts
    /// that private transaction. Tests cannot construct the opaque result.
    private final class CapturingStore: SelectedDayPlanStoring, @unchecked Sendable {
        let base: M3SelectedDayPlanStore
        private(set) var proof: SelectedDayPlanValidatedRestoration?
        init(base: M3SelectedDayPlanStore) { self.base = base }
        func load(for date: SelectedDayPlanDate) throws -> SelectedDayPlan? { try base.load(for: date) }
        func replace(_ plan: SelectedDayPlan, expectedRevision: Int,
                     validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void) throws -> SelectedDayPlan {
            try base.replace(plan, expectedRevision: expectedRevision, validating: validate)
        }
        func replace(_ plan: SelectedDayPlan, expectedRevision: Int,
                     validatingRestoration validate: @escaping @Sendable (SelectedDayPlan) throws -> SelectedDayPlanValidatedRestoration?) throws -> SelectedDayPlan {
            try base.replace(plan, expectedRevision: expectedRevision, validatingRestoration: { current in
                if let proof = try validate(current) { self.proof = proof; throw CaptureError.captured }
                return nil
            })
        }
    }
}
#endif
