#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native day-boundary producer", .serialized) @MainActor
struct M3NativeDayBoundaryProducerTests {
    @Test("explicit normal context enters and rolls over with one wake and fresh policy", arguments: [false, true])
    func entryAndRollover(automatic: Bool) async throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start.addingTimeInterval(-60))
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        #expect(producer.publication.state == .deferred(.contextUnavailable))
        #expect(scheduler.activeCount == 0)
        let context = try f.context(policy: automatic ? .authorizedAutomatic(UUID()) : .askFirst)
        producer.reconcile(context: context)
        let first = try #require(producer.publication.nextDeadline)
        #expect(first.edge.at == f.start)
        #expect(first.edge.kind == .workdayStart)
        #expect(try f.snapshot().actualIntervals.isEmpty)
        clock.now = f.start
        await scheduler.fire(0)
        let initial = try f.snapshot()
        let old = try #require(initial.actualIntervals.first)
        #expect(old.kind == (automatic ? .focus : .idle))
        #expect(old.startedAt == f.start)
        #expect(scheduler.activeCount == 1)
        #expect(producer.publication.nextDeadline?.edge.at == f.midnight)
        await scheduler.fire(0) // A cancelled/duplicate callback really arrives.
        #expect(try f.snapshot() == initial)
        clock.now = f.midnight
        await scheduler.fire(1)
        let rolled = try f.snapshot()
        let current = try #require(rolled.actualIntervals.first { $0.endedAt == nil })
        #expect(rolled.actualIntervals.count == 2)
        #expect(rolled.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == f.midnight)
        #expect(current.executionID != old.executionID)
        #expect(current.startedAt == f.midnight)
        #expect(current.workdaySnapshot?.localDayKey == f.second.storageKey)
        #expect(rolled.plannedOccurrences == initial.plannedOccurrences)
        for document in initial.planDocuments {
            let beforePlan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            let afterDocument = try #require(rolled.planDocuments.first { $0.dateKey == document.dateKey })
            let afterPlan = try JSONDecoder().decode(SelectedDayPlan.self, from: afterDocument.payload)
            #expect(afterPlan.blocks == beforePlan.blocks)
            #expect(afterPlan.revision == beforePlan.revision)
            // Production execution legitimately latches immutableBlockIDs.
        }
        if !automatic {
            #expect(try M3PendingPayload.current(in: rolled.actionEvents)?.status == .awaitingDecision)
        }
        clock.now = f.end
        await scheduler.fire(2)
        let closed = try f.snapshot()
        #expect(closed.actualIntervals.filter { $0.endedAt == nil }.isEmpty)
        #expect(closed.runtime?.activeExecutionID == nil)
        #expect(producer.publication.state == .needsCoverage)
        #expect(scheduler.activeCount == 0)
        try f.repository.validate()
        try f.reopen()
        #expect(try f.snapshot() == closed)
        let reopened = f.producer(clock, NativeBoundaryScheduler())
        reopened.reconcile(context: try f.context(mode: .recoveryRequired))
        #expect(reopened.publication.state == .deferred(.recoveryRequired))
        #expect(try f.snapshot() == closed)
    }

    @Test("same-type Rest creates separate daily executions without a fixture ID")
    func restAndOverride() async throws {
        let f = try NativeBoundaryAuthority(kind: .rest, override: .automatic)
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context(policy: .askFirst))
        let old = try #require(try f.snapshot().actualIntervals.first)
        #expect(old.kind == .rest) // Saved block override wins over global Ask.
        clock.now = f.midnight
        await scheduler.fire(0)
        let snapshot = try f.snapshot()
        #expect(snapshot.actualIntervals.count == 2)
        #expect(snapshot.actualIntervals.allSatisfy { $0.kind == .rest })
        #expect(snapshot.actualIntervals.last?.executionID != old.executionID)
        #expect(snapshot.actualIntervals.last?.plannedOccurrenceID != old.plannedOccurrenceID)
    }

    @Test("gap/disabled next day and empty first plan use only Workday edges", arguments: [false, true])
    func gapsAndDisabled(disabled: Bool) async throws {
        let f = try NativeBoundaryAuthority(nextStart: disabled ? nil : 60, nextEnd: 120, emptyFirstPlan: true)
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context())
        #expect(try f.snapshot().actualIntervals.first?.kind == .idle)
        clock.now = f.midnight
        await scheduler.fire(0)
        let closed = try f.snapshot()
        #expect(closed.runtime?.activeExecutionID == nil)
        #expect(closed.actualIntervals.first?.endedAt == f.midnight)
        if disabled {
            #expect(producer.publication.state == .needsCoverage)
            #expect(scheduler.activeCount == 0)
        } else {
            let token = try #require(producer.publication.nextDeadline)
            #expect(token.edge.at == f.midnight.addingTimeInterval(3600))
            clock.now = token.edge.at
            await scheduler.fire(1)
            #expect(try f.snapshot().actualIntervals.first { $0.endedAt == nil }?.startedAt == clock.now)
        }
        #expect(try f.snapshot().actualIntervals.allSatisfy { ($0.endedAt ?? clock.now) > $0.startedAt || $0.endedAt == nil })
    }

    @Test("late callback uses now, skips missed blocks, and clock reversal never writes", arguments: [30, 90])
    func delayedAndReversed(minutes: Int) async throws {
        let f = try NativeBoundaryAuthority(nextEnd: 120, nextBlockEnd: 60)
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context())
        clock.now = f.midnight.addingTimeInterval(TimeInterval(minutes * 60))
        await scheduler.fire(0)
        let after = try f.snapshot()
        let current = try #require(after.actualIntervals.first { $0.endedAt == nil })
        #expect(current.startedAt == clock.now)
        #expect(current.kind == (minutes == 30 ? .focus : .idle))
        #expect(after.actualIntervals.first?.endedAt == f.midnight)
        clock.now = f.start.addingTimeInterval(-1)
        producer.clockDidChange()
        #expect(producer.publication.state == .deferred(.clockBeforeEvidence))
        #expect(scheduler.activeCount == 0)
        #expect(try f.snapshot() == after)
    }

    @Test("civil-day deadlines honor Vancouver DST and ignore an unrelated device zone", arguments: [true, false])
    func daylightSaving(spring: Bool) async throws {
        let day = SelectedDayPlanDate(year: 2024, month: spring ? 3 : 11, day: spring ? 10 : 3)
        let f = try NativeBoundaryAuthority(first: day, firstStart: 0, firstEnd: 1440)
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context())
        let token = try #require(producer.publication.nextDeadline)
        #expect(token.edge.at == f.midnight)
        #expect(token.edge.at.timeIntervalSince(f.start) == TimeInterval((spring ? 23 : 25) * 3600))
        #expect(token.edge.workday.timeZoneIdentifier == f.zone.identifier)
        #expect(WorkdayCalendar.date(at: f.start, in: TimeZone(identifier: "America/Adak")!) != f.first)
        clock.now = f.midnight
        await scheduler.fire(0)
        #expect(try f.snapshot().actualIntervals.first?.endedAt == f.midnight)
    }

    @Test("rollback command is retained while normal qualification is revoked", arguments: [false, true])
    func rollbackAndRevocation(lifecycle: Bool) throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let normal = try f.context()
        let before = try f.snapshot()
        f.repository.failNextDayBoundaryForTesting()
        producer.reconcile(context: normal)
        let original = try #require(producer.unacknowledgedCommand)
        #expect(producer.publication.state == .blocked(.repositoryUnavailable))
        #expect(try f.snapshot() == before)
        producer.contextDidChange(try f.context(mode: lifecycle ? .lifecycleOwned : .recoveryRequired))
        producer.retry()
        #expect(producer.unacknowledgedCommand == original)
        #expect(producer.publication.hasUnacknowledgedOperation)
        #expect(try f.snapshot() == before)
        #expect(scheduler.activeCount == 0)
        producer.contextDidChange(normal)
        #expect(producer.unacknowledgedCommand == original) // No implicit retry.
        producer.retry()
        #expect(producer.unacknowledgedCommand == nil)
        let after = try f.snapshot()
        let authority = try #require(after.actionReceipts.first { $0.operationID == original.identities.boundary })
        #expect(try JSONDecoder().decode(M3DayBoundaryAuthority.self, from: authority.requestData).command == original)
        #expect(after.actualIntervals.first?.executionID == original.identities.execution)
    }

    @Test("expired uncommitted entry stays retained and never backfills a prior day", arguments: [false, true])
    func expiredRollbackEntry(automatic: Bool) throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let before = try f.snapshot()
        f.repository.failNextDayBoundaryForTesting()
        producer.reconcile(context: try f.context(policy: automatic ? .authorizedAutomatic(UUID()) : .askFirst))
        let original = try #require(producer.unacknowledgedCommand)
        #expect(try f.snapshot() == before)
        clock.now = f.midnight
        producer.retry()
        #expect(producer.publication.state == .blocked(.stalePendingQualification))
        #expect(producer.unacknowledgedCommand == original)
        #expect(try f.snapshot() == before)
        #expect(scheduler.activeCount == 0)
    }

    @Test("ACK retry returns original result but publishes peer-progressed present authority")
    func lostAcknowledgement() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        f.repository.failNextDayBoundaryForTesting(afterCommit: true)
        producer.reconcile(context: try f.context())
        let original = try #require(producer.unacknowledgedCommand)
        let committed = try f.snapshot()
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { try? peer.shutdown() }
        let admission = try f.context().coverage.windows
        let actions = M3RuntimeActionService(repository: peer, admission: { _ in .init(coverages: admission) })
        let action = try actions.prepare(.manualSwitch(target: .rest, plannedOccurrenceID: nil),
            operationID: UUID(), at: f.start.addingTimeInterval(60))
        _ = try actions.apply(action)
        let progressed = try peer.loadSnapshot()
        clock.now = f.start.addingTimeInterval(120)
        producer.retry()
        #expect(producer.unacknowledgedCommand == nil)
        #expect(producer.lastCompletedReceipt?.activeExecutionID == original.identities.execution)
        #expect(producer.publication.snapshot == progressed)
        #expect(producer.publication.snapshot?.runtime?.activeExecutionID != producer.lastCompletedReceipt?.activeExecutionID)
        #expect(try f.snapshot() == progressed)
        #expect(progressed.actionReceipts.count == committed.actionReceipts.count + 1)
        #expect(scheduler.activeCount == 1)
    }

    @Test("ACK recovery reconciles an already-due current day after replaying the old batch")
    func lostAcknowledgementAcrossBoundary() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        f.repository.failNextDayBoundaryForTesting(afterCommit: true)
        producer.reconcile(context: try f.context())
        let original = try #require(producer.unacknowledgedCommand)
        clock.now = f.midnight
        producer.retry()
        let snapshot = try f.snapshot()
        #expect(producer.unacknowledgedCommand == nil)
        #expect(snapshot.actualIntervals.count == 2)
        #expect(snapshot.actualIntervals.first { $0.executionID == original.identities.execution }?.endedAt == f.midnight)
        #expect(snapshot.actualIntervals.first { $0.endedAt == nil }?.workdaySnapshot?.localDayKey == f.second.storageKey)
        #expect(snapshot.actionReceipts.filter { M3DayBoundaryAuthority.hasRequestFormatMarker(in: $0.requestData) }.count == 2)
        #expect(producer.publication.snapshot == snapshot)
        #expect(scheduler.activeCount == 1)
    }

    @Test("qualified snapshot is used at prepare; intervening canonical protection update CAS-rejects")
    func observeCommitRace() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let context = try f.context()
        let observed = try M3NativeDayBoundarySource.observe(snapshot: f.snapshot(), reading: f.reading(f.start),
            storeURL: f.repository.storeURL, context: context)
        #expect(observed.shouldAdvance)
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { try? peer.shutdown() }
        try f.selectProtection(using: peer)
        let changed = try f.snapshot()
        let owner = M3DayBoundaryOperationOwner()
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) {
            try owner.advance(repository: f.repository, observedSnapshot: observed.snapshot, at: observed.reading,
                globalPolicy: .automatic, topology: .asymmetric, retryDelay: .fiveMinutes)
        }
        #expect(try f.snapshot() == changed)
        #expect(owner.hasUnacknowledgedOperation)
        #expect(owner.unacknowledgedCommand?.configuration == observed.snapshot.runtime?.configuration)
        let current = try M3NativeDayBoundarySource.observe(snapshot: changed, reading: observed.reading,
            storeURL: f.repository.storeURL, context: f.context())
        #expect(current.deferral == .protectionUnavailable)
    }

    @Test("selected protection blocks a retained uncommitted batch; stop keeps evidence")
    func protectionAndStop() throws {
        let f = try NativeBoundaryAuthority(kind: .rest)
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        f.repository.failNextDayBoundaryForTesting()
        producer.reconcile(context: try f.context())
        let original = try #require(producer.unacknowledgedCommand)
        try f.selectProtection(using: f.repository)
        let changed = try f.snapshot()
        producer.contextDidChange(try f.context())
        producer.retry()
        #expect(producer.publication.state == .deferred(.protectionUnavailable))
        #expect(producer.unacknowledgedCommand == original)
        #expect(try f.snapshot() == changed)
        producer.stop()
        producer.retry()
        producer.reconcile(context: try f.context())
        #expect(producer.publication.state == .stopped)
        #expect(producer.unacknowledgedCommand == original)
        #expect(scheduler.activeCount == 0)
        #expect(try f.snapshot() == changed)
    }

    @Test("context, policy, coverage, native payload and store identity fail closed")
    func admission() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let before = try f.snapshot()
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context(mode: .unknown))
        #expect(producer.publication.state == .deferred(.contextUnavailable))
        producer.reconcile(context: try f.context(policy: .unknown))
        #expect(producer.publication.state == .deferred(.policyUnavailable))
        producer.reconcile(context: try f.context(storeURL: f.root.appending(path: "other.sqlite")))
        #expect(producer.publication.state == .blocked(.storeIdentityMismatch))
        let original = try f.context()
        try f.selectProtection(using: f.repository)
        producer.reconcile(context: original)
        #expect(producer.publication.state == .blocked(.invalidCoverage))
        let runtime = try #require(before.runtime)
        let compatibility = M3DataSnapshot(plannedOccurrences: before.plannedOccurrences, actualIntervals: [],
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration,
                session: Data([1]), onboarding: nil, activeExecutionID: nil), quarantine: [], planDocuments: before.planDocuments)
        #expect(throws: M3NativeDayBoundaryError.invalidContext) {
            try M3NativeDayBoundarySource.observe(snapshot: compatibility, reading: f.reading(f.start),
                storeURL: f.repository.storeURL, context: original)
        }
        #expect(scheduler.activeCount == 0)
        #expect(try f.snapshot().actualIntervals.isEmpty)
    }

    @Test("cancelled generation and unannounced plan changes cannot execute an old wake")
    func staleCallbacks() async throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start.addingTimeInterval(-60))
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context())
        producer.clockDidChange()
        clock.now = f.start
        await scheduler.fire(0)
        #expect(try f.snapshot().actualIntervals.isEmpty)
        try f.addSecondBlock()
        let changed = try f.snapshot()
        await scheduler.fire(1)
        #expect(producer.publication.state == .blocked(.authorityChanged))
        #expect(try f.snapshot() == changed)
        #expect(scheduler.activeCount == 0)
        producer.authorityDidChange()
        #expect(try f.snapshot().actualIntervals.count == 1)
        let active = try f.snapshot()
        producer.contextDidChange(nil)
        await scheduler.fire(2)
        #expect(producer.publication.state == .deferred(.contextUnavailable))
        #expect(try f.snapshot() == active)
    }

    @Test("publication reentry coalesces without another batch or wake")
    func reentrancy() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        var changes = 0
        var producer: M3NativeDayBoundaryProducer!
        producer = f.producer(clock, scheduler) {
            changes += 1
            producer.reconcile()
        }
        producer.reconcile(context: try f.context())
        #expect(changes == 1)
        #expect(scheduler.entries.count == 1)
        #expect(try f.snapshot().actualIntervals.count == 1)
        producer.reconcile()
        #expect(changes == 1)
        #expect(scheduler.activeCount == 1)
    }

    @Test("a publication callback can revoke qualification without reentering mutation")
    func reentrantStop() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        var producer: M3NativeDayBoundaryProducer!
        producer = f.producer(clock, scheduler) { producer.stop() }
        producer.reconcile(context: try f.context())
        #expect(producer.publication.state == .stopped)
        #expect(scheduler.activeCount == 0)
        #expect(try f.snapshot().actualIntervals.count == 1) // Stop only cancels the producer.
        #expect(try f.snapshot().actualIntervals.first?.endedAt == nil)
    }

    @Test("persisted Away ownership wins even if the injected context says normalRunning")
    func persistedLifecycle() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let context = try f.context()
        producer.reconcile(context: context)
        let windows = context.coverage.windows
        let actions = M3RuntimeActionService(repository: f.repository, admission: { _ in .init(coverages: windows) })
        let away = try M3AwayCoordinator(repository: f.repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: f.repository, fallbackTimeZone: .gmt),
            readClock: { clock.reading() }, applyRuntime: { try actions.apply($0) })
        clock.now = f.start.addingTimeInterval(60)
        _ = try away.receive(.init(reading: clock.reading(), eventID: UUID(), eventStreamID: UUID(),
            eventOrder: 1, change: .reasonsChanged(added: [.locked], removed: []), activeReasons: [.locked]))
        let owned = try f.snapshot()
        #expect(owned.lifecycleIntervals.contains { $0.endedAt == nil })
        producer.authorityDidChange()
        producer.retry()
        #expect(producer.publication.state == .deferred(.lifecycleOwned))
        #expect(scheduler.activeCount == 0)
        #expect(try f.snapshot() == owned)
    }

    @Test("an early wake reschedules the same edge without writing or accumulating timers")
    func earlyWake() async throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.start.addingTimeInterval(-60))
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        producer.reconcile(context: try f.context())
        let before = try f.snapshot()
        clock.now = f.start.addingTimeInterval(-30)
        await scheduler.fire(0)
        #expect(try f.snapshot() == before)
        #expect(scheduler.activeCount == 1)
        #expect(scheduler.entries.last?.delay == 30)
        #expect(producer.publication.nextDeadline?.edge.at == f.start)
        clock.now = f.start
        await scheduler.fire(1)
        #expect(try f.snapshot().actualIntervals.count == 1)
        #expect(scheduler.activeCount == 1)
    }

    @Test("second-day 1440 hard stop closes at exact/late observation without entering authored third day",
          arguments: [false, true], [0.0, 300.0])
    func terminalClose(automatic: Bool, lateness: TimeInterval) async throws {
        let f = try NativeBoundaryAuthority(nextEnd: 1440)
        defer { f.close() }
        let third = try f.enableThirdDay()
        let clock = NativeBoundaryClock(f.midnight)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let context = try f.context(policy: automatic ? .authorizedAutomatic(UUID()) : .askFirst)
        producer.reconcile(context: context)
        let before = try f.snapshot()
        let predecessor = try #require(before.actualIntervals.first { $0.endedAt == nil })
        #expect(predecessor.workdaySnapshot == context.coverage.terminalWorkday)
        #expect(producer.publication.nextDeadline?.edge.at == context.coverage.endsAt)
        #expect(before.plannedOccurrences.contains { $0.dateKey == third.storageKey })
        clock.now = f.end.addingTimeInterval(lateness)
        await scheduler.fire(0)
        let closed = try f.snapshot()
        let oldReceiptIDs = Set(before.actionReceipts.map(\.operationID))
        let receipt = try #require(closed.actionReceipts.first {
            !oldReceiptIDs.contains($0.operationID) && M3DayBoundaryAuthority.hasRequestFormatMarker(in: $0.requestData)
        })
        let command = try JSONDecoder().decode(M3DayBoundaryAuthority.self, from: receipt.requestData).command
        #expect(command.reading.wallTime == clock.now) // Real observed time, not a synthetic earlier edge.
        #expect(command.predecessorWorkday == predecessor.workdaySnapshot)
        #expect(command.expectedSessionRevision == before.runtime?.sessionRevision)
        #expect(command.steps.count == (automatic ? 1 : 2))
        #expect(command.steps.allSatisfy { step in
            switch step { case let .actual(child): child.start == nil
            case let .ask(child): child.openingActual == nil }
        })
        #expect(closed.actualIntervals.count == 1)
        #expect(closed.actualIntervals.first?.endedAt == f.end)
        #expect(closed.runtime?.activeExecutionID == nil)
        #expect(try M3PendingPayload.current(in: closed.actionEvents)?.status != .awaitingDecision)
        #expect(closed.plannedOccurrences == before.plannedOccurrences)
        for document in before.planDocuments {
            let oldPlan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            let newDocument = try #require(closed.planDocuments.first { $0.dateKey == document.dateKey })
            let newPlan = try JSONDecoder().decode(SelectedDayPlan.self, from: newDocument.payload)
            #expect(newPlan.blocks == oldPlan.blocks)
            #expect(newPlan.revision == oldPlan.revision)
            #expect(newPlan.resolutionEvidence == oldPlan.resolutionEvidence)
            // Canonical writes can latch elapsed immutableBlockIDs even outside
            // this producer's execution horizon; no third-day execution is authorized.
        }
        #expect(producer.publication.state == .deferred(.needsCoverage))
        #expect(producer.publication.snapshot == closed)
        #expect(scheduler.activeCount == 0)
        producer.reconcile()
        producer.retry()
        #expect(try f.snapshot() == closed)
        try f.reopen()
        #expect(try f.snapshot() == closed)
        _ = try M3NativeDayBoundarySource.observe(snapshot: f.snapshot(), reading: clock.reading(),
            storeURL: f.repository.storeURL, context: context)
        // Exact durable replay remains legal through the unchanged public reader.
        #expect(try f.repository.applyDayBoundary(command: command).activeExecutionID == nil)
        #expect(try f.snapshot() == closed)
    }

    @Test("terminal rollback/ACK retains complete intent and IDs while qualification is revoked",
          arguments: [false, true], [false, true])
    func terminalFailure(automatic: Bool, afterCommit: Bool) throws {
        let f = try NativeBoundaryAuthority(nextEnd: 1440)
        defer { f.close() }
        _ = try f.enableThirdDay()
        let clock = NativeBoundaryClock(f.midnight)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let context = try f.context(policy: automatic ? .authorizedAutomatic(UUID()) : .askFirst)
        producer.reconcile(context: context)
        let before = try f.snapshot()
        clock.now = f.end.addingTimeInterval(120)
        f.repository.failNextDayBoundaryForTesting(afterCommit: afterCommit)
        producer.clockDidChange()
        let original = try #require(producer.unacknowledgedCommand)
        let failed = try f.snapshot()
        #expect(producer.publication.state == .blocked(.repositoryUnavailable))
        #expect(afterCommit ? failed.runtime?.activeExecutionID == nil : failed == before)
        #expect(scheduler.activeCount == 0)
        for mode: M3NativeDayBoundaryContext.Mode in [.recoveryRequired, .lifecycleOwned, .unknown] {
            producer.contextDidChange(try f.context(mode: mode, policy: context.policy))
            producer.retry()
            #expect(producer.unacknowledgedCommand == original)
            #expect(try f.snapshot() == failed)
            #expect(scheduler.activeCount == 0)
        }
        producer.contextDidChange(try f.context(policy: .unknown))
        producer.retry()
        #expect(producer.publication.state == .deferred(.policyUnavailable))
        #expect(producer.unacknowledgedCommand == original)
        producer.contextDidChange(context)
        #expect(producer.unacknowledgedCommand == original) // No implicit retry, even after durable close.
        clock.now = f.end.addingTimeInterval(300)
        producer.retry()
        let closed = try f.snapshot()
        #expect(producer.unacknowledgedCommand == nil)
        #expect(closed.actualIntervals.count == 1)
        #expect(closed.actualIntervals.first?.endedAt == f.end)
        #expect(closed.runtime?.activeExecutionID == nil)
        #expect(try M3PendingPayload.current(in: closed.actionEvents)?.status != .awaitingDecision)
        #expect(closed.actionReceipts.count == before.actionReceipts.count + original.steps.count + 1)
        #expect(!afterCommit || closed == failed) // Durable terminal ACK is a read, never a third-day write.
        let receipt = try #require(closed.actionReceipts.first { $0.operationID == original.identities.boundary })
        #expect(try JSONDecoder().decode(M3DayBoundaryAuthority.self, from: receipt.requestData).command == original)
        #expect(producer.lastCompletedReceipt?.activeExecutionID == nil)
        #expect(producer.publication.state == .deferred(.needsCoverage))
        #expect(scheduler.activeCount == 0)
        try f.reopen()
        #expect(try f.snapshot() == closed)
    }

    @Test("selected protection gates both terminal rollback and no-open durable ACK", arguments: [false, true])
    func terminalProtection(afterCommit: Bool) throws {
        let f = try NativeBoundaryAuthority(nextEnd: 1440)
        defer { f.close() }
        _ = try f.enableThirdDay()
        let clock = NativeBoundaryClock(f.midnight)
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let context = try f.context(policy: .askFirst)
        producer.reconcile(context: context)
        clock.now = f.end
        f.repository.failNextDayBoundaryForTesting(afterCommit: afterCommit)
        producer.clockDidChange()
        let original = try #require(producer.unacknowledgedCommand)
        try f.selectProtection(using: f.repository)
        let changed = try f.snapshot()
        producer.contextDidChange(try f.context(policy: context.policy))
        producer.retry()
        #expect(producer.publication.state == .deferred(.protectionUnavailable))
        #expect(producer.unacknowledgedCommand == original)
        #expect(try f.snapshot() == changed)
        #expect(scheduler.activeCount == 0)
    }

    @Test("explicit close-only writer rejects truncation, reordered closures and changed outer authority",
          arguments: [false, true])
    func terminalCanonicalIntegrity(automatic: Bool) throws {
        let f = try NativeBoundaryAuthority(nextEnd: 1440)
        defer { f.close() }
        _ = try f.enableThirdDay()
        let policy: SelectedDayPlanStartPolicy = automatic ? .automatic : .askFirst
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: f.reading(f.midnight), globalPolicy: policy)))
        let before = try f.snapshot()
        let reading = f.reading(f.end)
        let ids = M3DayBoundaryIdentities()
        let full = try #require(try M3DayBoundaryService.prepare(snapshot: before, reading: reading,
            globalPolicy: policy, topology: .asymmetric, retryDelay: .oneMinute, identities: ids))
        let close = try #require(try M3DayBoundaryService.prepare(snapshot: before, reading: reading,
            globalPolicy: policy, topology: .asymmetric, retryDelay: .oneMinute, identities: ids,
            intent: .closePredecessorOnly))
        #expect(full.steps.count == close.steps.count + 1)
        #expect(Array(full.steps.dropLast()) == close.steps) // Shared builder, distinct explicit intent.
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) {
            try f.repository.applyDayBoundary(command: close) // Cannot submit a prefix via the default full writer.
        }
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) {
            try f.repository.applyDayBoundary(command: full, intent: .closePredecessorOnly)
        }
        func altered(_ key: String, _ value: Any) throws -> M3DayBoundaryCommand {
            var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(close)) as? [String: Any])
            object[key] = value
            return try JSONDecoder().decode(M3DayBoundaryCommand.self, from: JSONSerialization.data(withJSONObject: object))
        }
        var attacks = [
            try altered("expectedSessionRevision", close.expectedSessionRevision + 1),
            try altered("configuration", Data([0]).base64EncodedString()),
            try altered("expectedExecutionID", UUID().uuidString),
            try altered("predecessorWorkday", NSNull()),
            try altered("steps", [])
        ]
        if !automatic {
            attacks += [try altered("expectedPending", NSNull()),
                try altered("steps", try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(close.steps.dropFirst())))),
                try altered("steps", try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(close.steps.reversed()))))]
        }
        var changedIDs = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(ids)) as? [String: Any])
        changedIDs["closeActual"] = UUID().uuidString
        attacks.append(try altered("identities", changedIDs))
        for attack in attacks {
            #expect(throws: (any Error).self) {
                try f.repository.applyDayBoundary(command: attack, intent: .closePredecessorOnly)
            }
            #expect(try f.snapshot() == before)
        }
        _ = try f.repository.applyDayBoundary(command: close, intent: .closePredecessorOnly)
        let valid = try f.snapshot()
        // Strict existing ledger readers still reject incomplete terminal provenance.
        let invalid = M3DataSnapshot(plannedOccurrences: valid.plannedOccurrences,
            actualIntervals: valid.actualIntervals, runtime: valid.runtime, quarantine: valid.quarantine,
            planDocuments: valid.planDocuments, reminderDocuments: valid.reminderDocuments,
            actionReceipts: valid.actionReceipts.filter { $0.operationID != close.identities.closeActual },
            lifecycleIntervals: valid.lifecycleIntervals, actionEvents: valid.actionEvents,
            deviceIdentities: valid.deviceIdentities, retentionState: valid.retentionState, planProposals: valid.planProposals)
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try f.repository.install(invalid) }
        #expect(try f.snapshot() == valid)
        try f.reopen()
        #expect(try f.snapshot() == valid)
        #expect(try f.repository.applyDayBoundary(command: close, intent: .closePredecessorOnly).activeExecutionID == nil)
        #expect(try f.snapshot() == valid)
    }

    @Test("exhausted horizon does not silently admit a third civil day")
    func horizon() throws {
        let f = try NativeBoundaryAuthority()
        defer { f.close() }
        let clock = NativeBoundaryClock(f.midnight.addingTimeInterval(86400))
        let scheduler = NativeBoundaryScheduler()
        let producer = f.producer(clock, scheduler)
        let before = try f.snapshot()
        producer.reconcile(context: try f.context())
        #expect(producer.publication.state == .deferred(.needsCoverage))
        #expect(scheduler.activeCount == 0)
        #expect(try f.snapshot() == before)
    }
}

@MainActor private final class NativeBoundaryClock {
    var now: Date
    let scope = UUID()
    init(_ now: Date) { self.now = now }
    func reading() -> ClockReading {
        .init(wallTime: now, continuousTime: .init(scopeID: scope, seconds: now.timeIntervalSinceReferenceDate))
    }
}

@MainActor private final class NativeBoundaryScheduler: RuntimeWakeScheduling {
    final class Entry: RuntimeWakeCancellation {
        let action: @MainActor () async -> Void
        let delay: TimeInterval
        var cancelled = false
        init(_ delay: TimeInterval, _ action: @escaping @MainActor () async -> Void) {
            self.delay = delay; self.action = action
        }
        func cancel() { cancelled = true }
    }
    var entries: [Entry] = []
    var activeCount: Int { entries.filter { !$0.cancelled }.count }
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let entry = Entry(delay, action)
        entries.append(entry)
        return entry
    }
    func fire(_ index: Int) async { await entries[index].action() }
}

/// Real UUID-private authority, authored through normal Workday/plan services.
/// No Lab snapshot, fixture admission or constructed successful receipt is used.
@MainActor private final class NativeBoundaryAuthority {
    let root: URL
    let first: SelectedDayPlanDate
    let second: SelectedDayPlanDate
    let zone = TimeZone(identifier: "America/Vancouver")!
    let start: Date
    let midnight: Date
    let end: Date
    let authoredAt: Date
    let deviceID = UUID()
    private(set) var repository: CoreDataM3DataRepository

    init(first: SelectedDayPlanDate = .init(year: 2027, month: 2, day: 11),
         firstStart: Int = 1410, firstEnd: Int = 1440, nextStart: Int? = 0,
         nextEnd: Int = 60, nextBlockEnd: Int? = nil, kind: SelectedDayPlanBlockKind = .focus,
         override: SelectedDayPlanStartPolicy? = nil, emptyFirstPlan: Bool = false) throws {
        self.first = first
        second = try WorkdayCalendar.day(after: first)
        start = try SelectedDayPlanTime.instant(on: first, minute: firstStart, in: zone)
        midnight = try SelectedDayPlanTime.instant(on: first, minute: firstEnd, in: zone)
        end = try SelectedDayPlanTime.instant(on: second, minute: nextEnd, in: zone)
        authoredAt = start.addingTimeInterval(-172800)
        root = FileManager.default.temporaryDirectory.appending(path: "native-boundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "authority.sqlite"))
        let rules = Weekday.allCases.map { WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: false,
            localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 17, minute: 0)) }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
            workdayCalendar: .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
        try repository.install(.init(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: deviceID, configuration: try JSONEncoder().encode(configuration),
                session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [],
            deviceIdentities: [.init(deviceID: deviceID, createdAt: authoredAt)]))
        let authorTime = authoredAt
        let workdays = FutureWorkdayService(repository: repository, clock: { authorTime }, timeZone: .gmt)
        try workdays.save(.init(isEnabled: true, startMinute: firstStart, endMinute: firstEnd), replacing: workdays.load(for: first))
        if let nextStart {
            try workdays.save(.init(isEnabled: true, startMinute: nextStart, endMinute: nextEnd), replacing: workdays.load(for: second))
        }
        let service = planService()
        if !emptyFirstPlan {
            _ = try service.save(blocks: [.init(id: UUID(), kind: kind, startMinute: firstStart, endMinute: firstEnd,
                note: "Native first", startPolicyOverride: override)], for: first, expectedRevision: 0, within: service.workday(for: first))
        }
        if let nextStart {
            _ = try service.save(blocks: [.init(id: UUID(), kind: kind, startMinute: nextStart, endMinute: nextBlockEnd ?? nextEnd,
                note: "Native second", startPolicyOverride: override)], for: second, expectedRevision: 0, within: service.workday(for: second))
        }
    }

    func snapshot() throws -> M3DataSnapshot { try repository.loadSnapshot() }
    func reading(_ date: Date) -> ClockReading { .init(wallTime: date, continuousTime: .init(scopeID: UUID(), seconds: 1)) }
    func context(mode: M3NativeDayBoundaryContext.Mode = .normalRunning,
                 policy: M3NativeDayBoundaryContext.Policy = .authorizedAutomatic(UUID()), storeURL: URL? = nil) throws -> M3NativeDayBoundaryContext {
        .init(storeURL: storeURL ?? repository.storeURL, deviceID: deviceID, generation: UUID(), mode: mode,
            policy: policy, topology: .asymmetric, retryDelay: .fiveMinutes,
            coverage: try .resolve(snapshot: snapshot(), firstDay: first))
    }
    func producer(_ clock: NativeBoundaryClock, _ scheduler: NativeBoundaryScheduler,
                  didChange: (() -> Void)? = nil) -> M3NativeDayBoundaryProducer {
        .init(repository: repository, clock: { clock.reading() }, scheduler: scheduler, didChange: didChange)
    }
    func selectProtection(using repository: CoreDataM3DataRepository) throws {
        let store = M3GentleLoopConfigurationStore(repository: repository)
        let current = try #require(try store.load())
        var next = current.withNextRevision(workdayCalendar: try #require(current.workdayCalendar))
        next.protectedApplications = [.init(bundleIdentifier: "com.example.private-proof", displayName: "Private Proof")]
        try store.save(next)
    }
    func planService() -> PlanCommandService {
        let authorTime = authoredAt
        return PlanCommandService(store: M3SelectedDayPlanStore(repository: repository, timeZone: zone, observationClock: { authorTime }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: M3GentleLoopConfigurationStore(repository: repository)),
            editPolicy: .unstarted(now: { authorTime }, timeZoneIdentifier: zone.identifier))
    }
    func addSecondBlock() throws {
        let service = planService()
        let plan = try #require(try M3SelectedDayPlanStore(repository: repository, timeZone: zone).load(for: second))
        _ = try service.save(blocks: [.init(id: UUID(), kind: .rest, startMinute: 0, endMinute: 30, note: "Changed"),
            .init(id: UUID(), kind: .focus, startMinute: 30, endMinute: 60, note: "Extra")],
            for: second, expectedRevision: plan.revision, within: service.workday(for: second))
    }
    @discardableResult
    func enableThirdDay() throws -> SelectedDayPlanDate {
        let third = try WorkdayCalendar.day(after: second)
        let authorTime = authoredAt
        let workdays = FutureWorkdayService(repository: repository, clock: { authorTime }, timeZone: .gmt)
        try workdays.save(.init(isEnabled: true, startMinute: 0, endMinute: 60), replacing: workdays.load(for: third))
        let service = planService()
        _ = try service.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 0, endMinute: 60, note: "Native third")],
            for: third, expectedRevision: 0, within: service.workday(for: third))
        return third
    }
    func reopen() throws {
        let url = repository.storeURL
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: url)
    }
    func close() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}
#endif
