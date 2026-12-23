#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B01 evidence across runtime and history latch entry points")
struct M3B01LatchCompatibilityTests {
    @Test("native transition binding latches a future block without changing resolution facts")
    func nativeTransition() throws {
        let f = try B01LatchFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        let row = try #require(before.plannedOccurrences.first { $0.kind == .focus })
        let plan = try b01LatchPlan(in: before, dateKey: row.dateKey)
        #expect(plan.immutableBlockIDs.isEmpty)
        let transition = M3ActualTransition(operationID: UUID(), at: row.startsAt.addingTimeInterval(-60),
            start: .init(executionID: UUID(), kind: .focus, plannedOccurrenceID: row.occurrenceID))

        let receipt = try f.repository.transitionActual(transition)
        let committed = try f.repository.loadSnapshot()
        #expect(receipt.activeExecutionID == transition.start?.executionID)
        #expect(committed.runtime?.sessionRevision == (before.runtime?.sessionRevision ?? -1) + 1)
        #expect(committed.actualIntervals.first?.plannedOccurrenceID == row.occurrenceID)
        #expect(committed.actualIntervals.first?.startedAt == transition.at)
        #expect(Set(try b01LatchPlan(in: committed, dateKey: row.dateKey).immutableBlockIDs) == [row.occurrenceID])
        try b01AssertPlanFactsPreserved(from: before, to: committed)

        try f.reopen()
        #expect(try f.repository.loadSnapshot() == committed)
        #expect(try f.repository.transitionActual(transition) == receipt)
        #expect(try f.repository.loadSnapshot() == committed)
    }

    @Test("session adapter commit latches by greatest trusted wall time after wall-clock rollback")
    func compatibilitySessionCommit() throws {
        let f = try B01LatchFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        let first = try #require(before.plannedOccurrences.first { $0.kind == .focus })
        let observation = ClockReading(wallTime: first.startsAt.addingTimeInterval(-60),
            continuousTime: .init(scopeID: UUID(), seconds: 120))
        let session = SessionSnapshot(
            state: .init(activeIntent: nil, automation: .running, completedIntents: [],
                         routineCompletedFocusCount: 0, commandResultsByID: [:]),
            lastDurableObservation: observation, greatestTrustedWallTime: first.startsAt,
            processLifecycle: .running, timeZoneIdentifier: first.anchorTimeZoneIdentifier)
        let store = try M3SessionSnapshotStore(repository: f.repository)

        // This is the real compatibility adapter, which calls updateSession.
        try store.save(session)
        let committed = try f.repository.loadSnapshot()
        #expect(committed.runtime?.sessionRevision == (before.runtime?.sessionRevision ?? -1) + 1)
        #expect(try store.load() == session)
        #expect(committed.actualIntervals.isEmpty)
        #expect(Set(try b01LatchPlan(in: committed, dateKey: first.dateKey).immutableBlockIDs) == [first.occurrenceID])
        #expect(observation.wallTime < first.startsAt)
        try b01AssertPlanFactsPreserved(from: before, to: committed)

        try f.reopen()
        #expect(try f.repository.loadSnapshot() == committed)
        #expect(try M3SessionSnapshotStore(repository: f.repository).load() == session)
    }

    @Test("capability-owned synthetic history clear latches binding before deleting its only Actual proof")
    func ownedSyntheticHistoryClear() throws {
        let f = try B01LatchFixture(historyOwned: true); defer { f.remove() }
        let ownership = try #require(f.ownership)
        let original = try f.repository.loadSnapshot()
        let first = try #require(original.plannedOccurrences.first { $0.kind == .focus })
        let cutoff = first.startsAt.addingTimeInterval(-600)
        let actual = M3ActualInterval(executionID: UUID(), kind: .focus,
            startedAt: cutoff.addingTimeInterval(-120), endedAt: cutoff.addingTimeInterval(-60),
            plannedOccurrenceID: first.occurrenceID, reasonCode: "b01.synthetic.binding.before.clear")
        try f.repository.install(b01LatchSnapshot(original, actuals: [actual]))
        let before = try f.repository.loadSnapshot()
        #expect(try b01LatchPlan(in: before, dateKey: first.dateKey).immutableBlockIDs.isEmpty)
        let retention = M3RetentionState(historyClearedBefore: cutoff,
            sampledTimeZoneIdentifier: first.anchorTimeZoneIdentifier,
            configurationRevision: 0, resolutionCode: "iso-monday-first")

        // The ownership factory can only mint a new synthetic temporary root;
        // this invokes the actual clear mutation, without any production path.
        let result = try f.repository.clearHistoryAtomically(ownership: ownership,
            prepare: { _ in retention }, complete: { snapshot, removed in (snapshot, removed) })
        let cleared = result.0
        #expect(result.1 == 1)
        #expect(cleared.actualIntervals.isEmpty)
        #expect(cleared.retentionState == retention)
        #expect(cutoff < first.startsAt)
        #expect(Set(try b01LatchPlan(in: cleared, dateKey: first.dateKey).immutableBlockIDs) == [first.occurrenceID])
        try b01AssertPlanFactsPreserved(from: before, to: cleared)

        try f.reopen()
        #expect(try f.repository.loadSnapshot() == cleared)
        let repeated = try f.repository.clearHistoryAtomically(ownership: ownership,
            prepare: { _ in retention }, complete: { snapshot, removed in (snapshot, removed) })
        #expect(repeated.1 == 0)
        #expect(repeated.0 == cleared)
    }

    @Test("A17 commands preserve evidenced plans and A18 end latches only elapsed plan identities")
    func lifecycleCommands() throws {
        let f = try B01LatchFixture(lifecycleSeed: true); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        let running = try A17LifecycleRecoveryLabScenario.makeEvidenceCommand(from: before,
            at: A17LifecycleRecoveryLabScenario.initialTime, state: .running)
        let runningReceipt = try f.repository.recordEvidence(running)
        let checkpointed = try f.repository.loadSnapshot()
        #expect(checkpointed.actionReceipts.contains { $0.operationID == running.operationID })
        #expect(runningReceipt.checkpointID != nil)
        // A17 evidence/recovery do not call the latch. Their real strict
        // validation and command writers must preserve every original byte.
        #expect(checkpointed.planDocuments == before.planDocuments)
        try b01AssertPlanFactsPreserved(from: before, to: checkpointed)

        let end = TemporalLabFoundationSample.start.addingTimeInterval(8 * 3_600)
        let endService = A18TrackingEndService(repository: f.repository)
        let command = try endService.prepare(at: .init(wallTime: end,
            continuousTime: .init(scopeID: UUID(), seconds: 27_000)))
        let receipt = try endService.apply(command)
        let closed = try f.repository.loadSnapshot()
        #expect(receipt.closedExecutionID == checkpointed.runtime?.activeExecutionID)
        #expect(closed.runtime?.activeExecutionID == nil)
        #expect(closed.actualIntervals.first?.endedAt == end)
        #expect(closed.actionReceipts.contains { $0.operationID == command.operationID })
        try b01AssertPlanFactsPreserved(from: checkpointed, to: closed)
        for document in closed.planDocuments {
            let plan = try b01LatchPlan(in: closed, dateKey: document.dateKey)
            let elapsed = Set(closed.plannedOccurrences.filter {
                $0.dateKey == document.dateKey && $0.startsAt <= end
            }.map(\.occurrenceID))
            #expect(Set(plan.immutableBlockIDs) == elapsed)
        }
        #expect(closed.planDocuments != checkpointed.planDocuments)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == closed)
        #expect(try A18TrackingEndService(repository: f.repository).apply(command) == receipt)

        let recoveryTime = TemporalLabFoundationSample.start.addingTimeInterval(86_400 + 35 * 60)
        let recovery = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(from: closed, now: recoveryTime)
        let recoveredReceipt = try f.repository.applyRecovery(recovery)
        let recovered = try f.repository.loadSnapshot()
        #expect(recoveredReceipt.openedExecutionID != nil)
        #expect(recovered.actualIntervals.contains {
            $0.executionID == recoveredReceipt.openedExecutionID && $0.startedAt == recoveryTime
        })
        #expect(recovered.actionReceipts.contains { $0.operationID == recovery.operationID })
        #expect(recovered.planDocuments == closed.planDocuments)
        try b01AssertPlanFactsPreserved(from: closed, to: recovered)
        try f.reopen()
        #expect(try f.repository.applyRecovery(recovery) == recoveredReceipt)
        #expect(try f.repository.loadSnapshot() == recovered)
    }

    @Test("A18 pre-save failure rolls back the evidenced lock payload with its lifecycle mutations")
    func lifecycleLatchRollback() throws {
        let f = try B01LatchFixture(lifecycleSeed: true); defer { f.remove() }
        _ = try f.repository.recordEvidence(A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
            from: f.repository.loadSnapshot(), at: A17LifecycleRecoveryLabScenario.initialTime, state: .running))
        let before = try f.repository.loadSnapshot()
        let service = A18TrackingEndService(repository: f.repository)
        let end = TemporalLabFoundationSample.start.addingTimeInterval(8 * 3_600)
        let command = try service.prepare(at: .init(wallTime: end,
            continuousTime: .init(scopeID: UUID(), seconds: 27_000)))
        #expect(throws: A18CheckpointError.injectedBeforeSave) {
            try service.apply(command, fault: .beforeSave)
        }
        #expect(try f.repository.loadSnapshot() == before)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == before)
        _ = try A18TrackingEndService(repository: f.repository).apply(command)
        let committed = try f.repository.loadSnapshot()
        #expect(committed.planDocuments != before.planDocuments)
        try b01AssertPlanFactsPreserved(from: before, to: committed)
    }
}

private final class B01LatchFixture {
    let root: URL
    let ownership: M3HistoryExampleOwnership?
    var repository: CoreDataM3DataRepository

    init(historyOwned: Bool = false, lifecycleSeed: Bool = false) throws {
        let ownership: M3HistoryExampleOwnership? = historyOwned ? try .create() : nil
        let root = ownership?.root ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "gentle-loop-b01-latch-\(UUID().uuidString)", directoryHint: .isDirectory)
        let repository = try CoreDataM3DataRepository.open(
            storeURL: root.appending(path: M3DataBootstrap.storeFilename))
        if lifecycleSeed {
            // Synthetic source facts are already resolved by the existing A17
            // sample. Add matching evidence only within this new fixture, then
            // require the ordinary strict repository install to accept it.
            let seed = try A17LifecycleRecoveryLabScenario.makeSeedSnapshot(identity: UUID())
            let documents = try seed.planDocuments.map { document in
                let old = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
                let anchor = try #require(seed.plannedOccurrences.first {
                    $0.dateKey == document.dateKey
                }?.anchorTimeZoneIdentifier)
                let plan = SelectedDayPlan(date: old.date, revision: old.revision, blocks: old.blocks,
                    tombstonedBlockIDs: old.tombstonedBlockIDs, immutableBlockIDs: old.immutableBlockIDs,
                    resolutionEvidence: .init(anchorTimeZoneIdentifier: anchor,
                                              timeZoneDatabaseVersion: TimeZone.timeZoneDataVersion))
                return M3PlanDocument(dateKey: document.dateKey, payload: try JSONEncoder().encode(plan))
            }
            try repository.install(b01LatchSnapshot(seed, documents: documents))
        } else {
            let identity = UUID()
            let zone = TimeZone.gmt
            let rules = Weekday.allCases.map {
                WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                            localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 18, minute: 0))
            }
            let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
                scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
            try repository.install(.init(plannedOccurrences: [], actualIntervals: [],
                runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(configuration),
                               session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [],
                deviceIdentities: [.init(deviceID: identity, createdAt: Date(timeIntervalSince1970: 1))]))
            let service = PlanCommandService(store: M3SelectedDayPlanStore(repository: repository, timeZone: zone),
                workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                    configurationStore: M3GentleLoopConfigurationStore(repository: repository)))
            let blocks = [
                SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600, note: "Future focus"),
                SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 600, endMinute: 630, note: "Future rest"),
            ]
            let saved = try service.save(blocks: blocks, for: .init(year: 2026, month: 9, day: 16),
                expectedRevision: 0, within: .init(isEnabled: true, startMinute: 540, endMinute: 1_080))
            #expect(saved.resolutionEvidence?.timeZoneDatabaseVersion == TimeZone.timeZoneDataVersion)
        }
        self.root = root
        self.ownership = ownership
        self.repository = repository
    }

    func reopen() throws {
        let url = repository.storeURL
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: url)
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

private func b01LatchPlan(in snapshot: M3DataSnapshot, dateKey: String) throws -> SelectedDayPlan {
    let document = try #require(snapshot.planDocuments.first { $0.dateKey == dateKey })
    return try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
}

private func b01AssertPlanFactsPreserved(from before: M3DataSnapshot, to after: M3DataSnapshot) throws {
    // Whole-row equality includes UTC endpoints, anchor, kind, revision and ID.
    #expect(after.plannedOccurrences == before.plannedOccurrences)
    #expect(after.reminderDocuments == before.reminderDocuments)
    #expect(after.runtime?.configuration == before.runtime?.configuration)
    #expect(Set(after.planDocuments.map(\.dateKey)) == Set(before.planDocuments.map(\.dateKey)))
    for document in before.planDocuments {
        let original = try b01LatchPlan(in: before, dateKey: document.dateKey)
        let current = try b01LatchPlan(in: after, dateKey: document.dateKey)
        let evidence = try #require(original.resolutionEvidence)
        #expect(current.resolutionEvidence == evidence)
        #expect(current.date == original.date)
        #expect(current.revision == original.revision)
        #expect(current.blocks == original.blocks)
        #expect(current.tombstonedBlockIDs == original.tombstonedBlockIDs)
        #expect(Set(original.immutableBlockIDs).isSubset(of: Set(current.immutableBlockIDs)))
    }
}

private func b01LatchSnapshot(_ source: M3DataSnapshot, actuals: [M3ActualInterval]? = nil,
                              documents: [M3PlanDocument]? = nil) -> M3DataSnapshot {
    .init(plannedOccurrences: source.plannedOccurrences, actualIntervals: actuals ?? source.actualIntervals,
          runtime: source.runtime, quarantine: source.quarantine, planDocuments: documents ?? source.planDocuments,
          reminderDocuments: source.reminderDocuments, actionReceipts: source.actionReceipts,
          lifecycleIntervals: source.lifecycleIntervals, actionEvents: source.actionEvents,
          deviceIdentities: source.deviceIdentities, retentionState: source.retentionState,
          planProposals: source.planProposals)
}
#endif
