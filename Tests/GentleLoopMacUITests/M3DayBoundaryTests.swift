#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B02 native atomic daily ownership") @MainActor
struct M3DayBoundaryTests {
    @Test("real same-type daily entry applies Ask or Auto independently", arguments: [SelectedDayPlanBlockKind.focus, .rest], [SelectedDayPlanStartPolicy.askFirst, .automatic])
    func adjacent(kind: SelectedDayPlanBlockKind, policy: SelectedDayPlanStartPolicy) throws {
        let f = try M3DayBoundaryLabAuthority(kind: kind, policy: policy)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let before = try f.repository.loadSnapshot()
        let old = try #require(before.actualIntervals.first)
        let rollover = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: policy == .automatic ? .askFirst : .automatic))
        let receipt = try service.apply(rollover)
        let after = try f.repository.loadSnapshot()
        let current = try #require(after.actualIntervals.first { $0.endedAt == nil })
        #expect(after.actualIntervals.count == 2)
        #expect(after.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == f.midnight)
        #expect(current.startedAt == f.midnight)
        #expect(current.executionID != old.executionID)
        #expect(current.workdaySnapshot?.localDayKey == f.nextDay.storageKey)
        #expect(after.plannedOccurrences == before.plannedOccurrences)
        if policy == .askFirst {
            #expect(current.kind == .idle)
            let pending = try #require(try M3PendingPayload.current(in: after.actionEvents))
            #expect(pending.status == .awaitingDecision)
            #expect(pending.askFirst?.continuingFocusExecutionID == nil)
            #expect(pending.askFirst?.initialBoundary == f.midnight)
            #expect(pending.occurrenceID != old.plannedOccurrenceID)
        } else {
            #expect(current.kind == (kind == .focus ? .focus : .rest))
            #expect(current.plannedOccurrenceID != old.plannedOccurrenceID)
        }
        #expect(try service.apply(rollover) == receipt)
        #expect(try f.repository.loadSnapshot() == after)
        try f.reopen()
        #expect(try M3DayBoundaryService(repository: f.repository).apply(rollover) == receipt)
        #expect(try f.repository.loadSnapshot() == after)
        let now = f.midnight.addingTimeInterval(600)
        let oldDay = try day(f.day, in: after)
        let newDay = try day(f.nextDay, in: after)
        let oldGoals = try M3TodayGoalsProjector.project(snapshot: after, day: oldDay, observedAt: now)
        let newGoals = try M3TodayGoalsProjector.project(snapshot: after, day: newDay, observedAt: now)
        #expect(oldGoals.plannedFocusSeconds + oldGoals.plannedRestSeconds == 1_800)
        #expect(newGoals.plannedFocusSeconds + newGoals.plannedRestSeconds == 3_600)
        #expect(oldGoals.actualFocusSeconds + oldGoals.guidedRestSeconds == 1_800)
        #expect(newGoals.actualFocusSeconds + newGoals.guidedRestSeconds == (policy == .automatic ? 600 : 0))
        let oldTimeline = try M3TodayTimelineProjector.project(snapshot: after, day: oldDay, observedAt: now)
        let newTimeline = try M3TodayTimelineProjector.project(snapshot: after, day: newDay, observedAt: now)
        #expect(oldTimeline.openActual == nil)
        #expect(newTimeline.openActual?.interval.executionID == current.executionID)
        #expect(oldTimeline.completedActual.count == 1)
        #expect(newTimeline.completedActual.isEmpty)
        // Named anchor ownership differs from the simulated device date.
        let device = TimeZone(identifier: "Pacific/Kiritimati")!
        #expect(WorkdayCalendar.date(at: f.start, in: device) != f.day)
    }

    @Test("Focus + Pending closes with missed outcome before fresh new-day Pending")
    func focusPending() throws {
        let blocks = [
            SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 1410, endMinute: 1420, note: "Focus", startPolicyOverride: .automatic),
            SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 1420, endMinute: 1440, note: "Unanswered", startPolicyOverride: .askFirst)
        ]
        let f = try M3DayBoundaryLabAuthority(kind: .rest, policy: .askFirst, oldBlocks: blocks)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let ask = M3AskFirstRuntimeService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        _ = try ask.advance(at: reading(f.start.addingTimeInterval(600)), topology: .asymmetric, retryDelay: .oneMinute)
        let oldPending = try #require(try M3PendingPayload.current(in: f.repository.loadSnapshot().actionEvents))
        #expect(oldPending.askFirst?.continuingFocusExecutionID != nil)
        let token = M3AskFirstPendingToken(oldPending)
        // Exercise the real Ask caller's day-first dispatch, not only the batch API.
        guard case .dayBoundary = try ask.advance(at: reading(f.midnight), topology: .asymmetric, retryDelay: .oneMinute) else {
            Issue.record("Expected atomic day boundary"); return
        }
        let after = try f.repository.loadSnapshot()
        let nextPending = try #require(try M3PendingPayload.current(in: after.actionEvents))
        #expect(nextPending.generationID != oldPending.generationID)
        #expect(nextPending.askFirst?.continuingFocusExecutionID == nil)
        #expect(nextPending.status == .awaitingDecision)
        let outcome = try #require(try M3AskFirstOutcomeEvent.all(in: after.actionEvents).map(\.1).first)
        #expect(outcome.kind == .missedNoResponse)
        #expect(outcome.generationID == oldPending.generationID)
        #expect(outcome.resolvedAt == f.midnight)
        #expect(throws: M3DataRepositoryError.staleAskFirstTransition) { try ask.startPending(expected: token, at: reading(f.midnight)) }
        #expect(throws: M3DataRepositoryError.staleAskFirstTransition) { try ask.hidePending(expected: token, at: reading(f.midnight)) }
        #expect(try f.repository.loadSnapshot() == after)
        try f.repository.validate()
    }

    @Test("Idle Pending expiry closes old Idle and atomic failures retain exact retry identities")
    func idlePendingAndFaults() throws {
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 1410, endMinute: 1440, note: "Ask", startPolicyOverride: .askFirst)
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst, oldBlocks: [block])
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .askFirst)))
        let before = try f.repository.loadSnapshot()
        let pending = try #require(try M3PendingPayload.current(in: before.actionEvents))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        f.repository.failNextDayBoundaryForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try service.apply(command) }
        #expect(try f.repository.loadSnapshot() == before)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == before)
        f.repository.failNextDayBoundaryForTesting(afterCommit: true)
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try M3DayBoundaryService(repository: f.repository).apply(command) }
        let committed = try f.repository.loadSnapshot()
        #expect(committed.actualIntervals.count == 2)
        #expect(committed.actualIntervals.first { $0.executionID == before.runtime?.activeExecutionID }?.endedAt == f.midnight)
        #expect(committed.actualIntervals.first { $0.endedAt == nil }?.workdaySnapshot?.localDayKey == f.nextDay.storageKey)
        #expect(try M3AskFirstOutcomeEvent.all(in: committed.actionEvents).map(\.1.kind) == [.expiredNoResponse])
        #expect(try M3PendingPayload.current(in: committed.actionEvents)?.generationID != pending.generationID)
        let retried = try M3DayBoundaryService(repository: f.repository).apply(command)
        #expect(retried.childReceipts.count == 3)
        #expect(try f.repository.loadSnapshot() == committed)
        try f.reopen()
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == retried)
        #expect(try f.repository.loadSnapshot() == committed)
    }

    @Test("positive gap and absent next Workday close precisely without carry-over", arguments: [Optional(15), nil])
    func gap(nextStart: Int?) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic, nextStartMinute: nextStart)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        _ = try service.apply(#require(try service.prepare(at: reading(f.midnight), globalPolicy: .automatic)))
        let closed = try f.repository.loadSnapshot()
        #expect(closed.actualIntervals.count == 1)
        #expect(closed.actualIntervals.first?.endedAt == f.midnight)
        #expect(closed.runtime?.activeExecutionID == nil)
        #expect(try M3PendingPayload.current(in: closed.actionEvents)?.status != .awaitingDecision)
        if let nextStart {
            let starts = f.midnight.addingTimeInterval(TimeInterval(nextStart * 60))
            _ = try service.apply(#require(try service.prepare(at: reading(starts), globalPolicy: .automatic)))
            #expect(try f.repository.loadSnapshot().actualIntervals.first { $0.endedAt == nil }?.startedAt == starts)
        } else {
            #expect(try service.prepare(at: reading(f.midnight.addingTimeInterval(3600)), globalPolicy: .automatic) == nil)
        }
    }

    @Test("temporary Focus closes and Rest extension cannot spill into next Workday")
    func temporaryAndExtension() throws {
        let f = try M3DayBoundaryLabAuthority(kind: .rest, policy: .automatic,
            oldBlocks: [.init(id: UUID(), kind: .rest, startMinute: 1410, endMinute: 1435, note: "Extend", startPolicyOverride: .automatic)])
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let actions = M3RuntimeActionService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        _ = try actions.extendRest(by: 300, operationID: UUID(), at: f.start.addingTimeInterval(60))
        #expect(try actions.restExtensionDeadline(at: f.midnight.addingTimeInterval(-1)) == f.midnight)
        #expect(actions.availableRestExtensionSeconds(at: f.midnight.addingTimeInterval(-1)).isEmpty)
        let before = try f.repository.loadSnapshot()
        _ = try service.apply(#require(try service.prepare(at: reading(f.midnight), globalPolicy: .automatic)))
        #expect(try f.repository.loadSnapshot().actualIntervals.first { $0.executionID == before.runtime?.activeExecutionID }?.endedAt == f.midnight)
        #expect(try f.repository.loadSnapshot().plannedOccurrences == before.plannedOccurrences)
        let t = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? t.close() }
        let ts = M3DayBoundaryService(repository: t.repository)
        _ = try ts.apply(#require(try ts.prepare(at: reading(t.start), globalPolicy: .automatic)))
        let ta = M3RuntimeActionService(repository: t.repository, admission: M3DayBoundaryLabAuthority.admission)
        _ = try ta.apply(ta.prepare(.manualSwitch(target: .focus, plannedOccurrenceID: nil), operationID: UUID(), at: t.start.addingTimeInterval(60)))
        let temporary = try #require(try t.repository.loadSnapshot().actualIntervals.first { $0.endedAt == nil })
        #expect(temporary.plannedOccurrenceID == nil)
        _ = try ts.apply(#require(try ts.prepare(at: reading(t.midnight), globalPolicy: .automatic)))
        #expect(try t.repository.loadSnapshot().actualIntervals.first { $0.executionID == temporary.executionID }?.endedAt == t.midnight)
    }

    @Test("predecessor-specific leaveTracking chooses old coverage at common end/start")
    func predecessorCoverage() throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let actions = M3RuntimeActionService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        let command = try actions.prepare(.leaveTracking, operationID: UUID(), at: f.midnight)
        #expect(command.transition.runtimeContext?.dateKey == f.day.storageKey)
        _ = try actions.apply(command)
        #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == nil)
    }

    @Test("two repository handles serialize whole boundary batches")
    func twoHandles() async throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst)
        defer { try? f.close() }
        let first = M3DayBoundaryService(repository: f.repository)
        _ = try first.apply(#require(try first.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let peer = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? peer.shutdown() }
        let second = M3DayBoundaryService(repository: peer)
        let command = try #require(try first.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        let competing = try #require(try second.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        async let a: Result<M3DayBoundaryReceipt, Error> = Result { try first.apply(command) }
        async let b: Result<M3DayBoundaryReceipt, Error> = Result { try second.apply(competing) }
        let results = await [a, b]
        #expect(results.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(results.contains { if case let .failure(error) = $0 {
            return (error as? M3DataRepositoryError) == .staleRuntimeRevision
        }; return false })
        let snapshot = try peer.loadSnapshot()
        #expect(snapshot.actualIntervals.count == 2)
        #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.count == 1)
        #expect(try M3PendingPayload.all(in: snapshot.actionEvents).count == 1)
        try peer.validate()
    }

    @Test("late observation closes only old day and never executes an already missed occurrence")
    func lateObservation() throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let late = f.midnight.addingTimeInterval(7_200)
        _ = try service.apply(#require(try service.prepare(at: reading(late), globalPolicy: .automatic)))
        let snapshot = try f.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.count == 1)
        #expect(snapshot.actualIntervals.first?.endedAt == f.midnight)
        #expect(snapshot.runtime?.activeExecutionID == nil)
        #expect(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).isEmpty)
    }

    @Test("Ask owner retains exact boundary after child failure and lost acknowledgement")
    func askOwnerRetries() throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let before = try f.repository.loadSnapshot()
        let ask = M3AskFirstRuntimeService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        f.repository.failNextAskFirstTransitionForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try ask.advance(at: reading(f.midnight), topology: .asymmetric, retryDelay: .oneMinute)
        }
        #expect(try f.repository.loadSnapshot() == before)
        f.repository.failNextDayBoundaryForTesting(afterCommit: true)
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try ask.advance(at: reading(f.midnight), topology: .asymmetric, retryDelay: .oneMinute)
        }
        let committed = try f.repository.loadSnapshot()
        guard case .dayBoundary = try ask.advance(at: reading(f.midnight.addingTimeInterval(1)),
            topology: .asymmetric, retryDelay: .oneMinute) else { Issue.record("Expected retained batch"); return }
        #expect(try f.repository.loadSnapshot() == committed)
    }

    @Test("new-day global policy applies when the block has no override", arguments: [SelectedDayPlanStartPolicy.askFirst, .automatic])
    func globalPolicy(policy: SelectedDayPlanStartPolicy) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .rest, policy: .automatic)
        defer { try? f.close() }
        let authoredAt = f.start.addingTimeInterval(-172_800)
        let plans = PlanCommandService(store: M3SelectedDayPlanStore(repository: f.repository, timeZone: f.zone,
            observationClock: { authoredAt }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                configurationStore: M3GentleLoopConfigurationStore(repository: f.repository)),
            editPolicy: .unstarted(now: { authoredAt }, timeZoneIdentifier: f.zone.identifier))
        let plan = try plans.load(for: f.nextDay)
        let old = try #require(plan.blocks.first)
        _ = try plans.save(blocks: [.init(id: old.id, kind: old.kind, startMinute: old.startMinute,
            endMinute: old.endMinute, note: old.note)], for: f.nextDay,
            expectedRevision: plan.revision, within: plans.workday(for: f.nextDay))
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        _ = try service.apply(#require(try service.prepare(at: reading(f.midnight), globalPolicy: policy)))
        let snapshot = try f.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == (policy == .automatic ? .rest : .idle))
        #expect((try M3PendingPayload.current(in: snapshot.actionEvents)?.status == .awaitingDecision) == (policy == .askFirst))
    }

    @Test("prepared boundary refuses changed configuration, plan, Pending or predecessor", arguments: ["configuration", "plan", "pending", "predecessor"])
    func stalePreparedBoundary(mutation: String) throws {
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 1410, endMinute: 1440,
            note: "Old day", startPolicyOverride: mutation == "pending" ? .askFirst : .automatic)
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst, oldBlocks: [block])
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        let observedAt = f.start
        switch mutation {
        case "configuration":
            let workdays = FutureWorkdayService(repository: f.repository, clock: { observedAt }, timeZone: f.zone)
            try workdays.save(.init(isEnabled: true, startMinute: 0, endMinute: 120), replacing: workdays.load(for: f.nextDay))
        case "plan":
            let plans = PlanCommandService(store: M3SelectedDayPlanStore(repository: f.repository,
                timeZone: f.zone, observationClock: { observedAt }),
                workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                    configurationStore: M3GentleLoopConfigurationStore(repository: f.repository)),
                editPolicy: .unstarted(now: { observedAt }, timeZoneIdentifier: f.zone.identifier))
            let plan = try plans.load(for: f.nextDay)
            let next = try #require(plan.blocks.first)
            _ = try plans.save(blocks: [.init(id: next.id, kind: next.kind, startMinute: next.startMinute,
                endMinute: next.endMinute, note: "Changed after prepare", startPolicyOverride: .askFirst)],
                for: f.nextDay, expectedRevision: plan.revision, within: plans.workday(for: f.nextDay))
        case "pending":
            let pending = try #require(try M3PendingPayload.current(in: f.repository.loadSnapshot().actionEvents))
            _ = try M3AskFirstRuntimeService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
                .hidePending(expected: .init(pending), at: reading(f.start.addingTimeInterval(1)))
        default:
            let actions = M3RuntimeActionService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
            _ = try actions.apply(actions.prepare(.manualSwitch(target: .rest, plannedOccurrenceID: nil),
                operationID: UUID(), at: f.start.addingTimeInterval(1)))
        }
        let changed = try f.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) { try service.apply(command) }
        #expect(try f.repository.loadSnapshot() == changed)
    }

    @Test("partial child receipts cannot be adopted as a complete boundary")
    func partialChildReceipts() throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        guard case let .actual(close) = command.steps.first else { Issue.record("Expected exact old-day close"); return }
        // Simulate independently committed child evidence from another caller.
        _ = try f.repository.transitionActual(close)
        let partial = try f.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try service.apply(command) }
        #expect(try f.repository.loadSnapshot() == partial)
        #expect(partial.runtime?.activeExecutionID == nil)
        #expect(try M3PendingPayload.current(in: partial.actionEvents) == nil)
    }

    @Test("strict snapshot reader rejects unknown or missing boundary child authority", arguments: ["unknown", "missingEntry"])
    func strictChildAuthority(corruption: String) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        _ = try service.apply(command)
        let valid = try f.repository.loadSnapshot()
        let receipts = valid.actionReceipts.compactMap { receipt -> M3ActionReceipt? in
            guard receipt.operationID == command.identities.enter else { return receipt }
            if corruption == "missingEntry" { return nil }
            return .init(operationID: receipt.operationID,
                requestData: Data("{\"format\":\"unknown.dayBoundary\",\"steps\":[]}".utf8),
                resultData: receipt.resultData)
        }
        let invalid = M3DataSnapshot(plannedOccurrences: valid.plannedOccurrences,
            actualIntervals: valid.actualIntervals, runtime: valid.runtime, quarantine: valid.quarantine,
            planDocuments: valid.planDocuments, reminderDocuments: valid.reminderDocuments,
            actionReceipts: receipts, lifecycleIntervals: valid.lifecycleIntervals, actionEvents: valid.actionEvents,
            deviceIdentities: valid.deviceIdentities, retentionState: valid.retentionState, planProposals: valid.planProposals)
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try f.repository.install(invalid) }
        #expect(try f.repository.loadSnapshot() == valid)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == valid)
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command).childReceipts.count == 2)
    }

    private func reading(_ date: Date) -> ClockReading {
        .init(wallTime: date, continuousTime: .init(scopeID: UUID(), seconds: 1))
    }
    private func day(_ date: SelectedDayPlanDate, in snapshot: M3DataSnapshot) throws -> M3TodayTimelineDay {
        let runtime = try #require(snapshot.runtime)
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        let zone = TimeZone(identifier: try #require(configuration.workdayCalendar?.anchorTimeZoneIdentifier))!
        let window = try #require(try configuration.workWindow(on: date, fallbackTimeZone: zone))
        return try .init(dateKey: date.storageKey, timeZoneIdentifier: zone.identifier, workday: M3DayBoundaryService.workday(window))
    }
}
#endif
