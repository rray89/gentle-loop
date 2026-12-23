#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native Ask episode", .serialized) @MainActor
struct M3NativeAskEpisodeTests {
    struct Block: Sendable {
        let kind: SelectedDayPlanBlockKind
        let start: Int
        let end: Int
        var policy: SelectedDayPlanStartPolicy? = .askFirst
    }
    func fixture(_ blocks: [Block], start: Int = 600) throws -> NativeSessionFixture {
        let f = try NativeSessionFixture(startMinute: start, plan: false, workdayStart: 540, workdayEnd: 1020)
        let service = f.planService()
        for day in [f.first, f.second] {
            _ = try service.save(blocks: blocks.map { .init(id: UUID(), kind: $0.kind, startMinute: $0.start,
                endMinute: $0.end, note: "private Ask contract", startPolicyOverride: $0.policy) },
                for: day, expectedRevision: 0, within: service.workday(for: day))
        }
        return f
    }
    func enroll(_ f: NativeSessionFixture) throws -> M3NativeLifecycleSource {
        _ = try f.owner.beginOrRecover()
        let source = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        _ = try f.owner.receiveLifecycle(); return source
    }
    func at(_ f: NativeSessionFixture, _ minute: Int, second: Double = 0) throws {
        let next = try SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone).addingTimeInterval(second)
        f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next
    }
    func pending(_ f: NativeSessionFixture) throws -> M3PendingPayload {
        try #require(try M3PendingPayload.current(in: f.repository.loadSnapshot().actionEvents))
    }
    func readers(_ f: NativeSessionFixture, name: String) throws {
        let s = try f.repository.loadSnapshot()
        _ = try #require(try M3NativeReceiptAuthority.audit(s))
        try CoreDataM3DataRepository.validateHistorySnapshot(s); try f.repository.validate()
        #expect(M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) == .recoveryRequired)
        try f.record(s, name: "ask-" + name)
    }
    let chain: [Block] = [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630),
        .init(kind: .focus, start: 640, end: 660)]

    @Test("Ask topology entries use real observation and bound same-type light confirmation", arguments: ["focus-rest", "rest-focus", "focus-focus", "rest-rest", "idle-focus"])
    func topology(_ mode: String) throws {
        let from: SelectedDayPlanBlockKind = mode.hasPrefix("rest-") ? .rest : .focus
        let to: SelectedDayPlanBlockKind = mode.hasSuffix("-rest") ? .rest : .focus
        let blocks: [Block] = mode == "idle-focus" ? [.init(kind: .focus, start: 610, end: 630)]
            : [.init(kind: from, start: 540, end: 610), .init(kind: to, start: 610, end: 630)]
        let f = try fixture(blocks); defer { f.close() }; _ = try enroll(f)
        let old = try f.repository.loadSnapshot().runtime!.activeExecutionID
        try at(f, 610, second: 7)
        let p = try f.owner.reconcileAskEpisode()
        if mode == "focus-rest" || mode == "idle-focus" {
            #expect(try pending(f).status == .awaitingDecision)
            #expect(try pending(f).askFirst?.initialBoundary == f.clock.now)
            #expect(p.snapshot.runtime?.activeExecutionID == old)
        } else {
            #expect(try M3PendingPayload.current(in: p.snapshot.actionEvents) == nil)
            #expect(p.snapshot.runtime?.activeExecutionID != old)
            #expect(p.snapshot.actualIntervals.first { $0.endedAt == nil }?.startedAt == f.clock.now)
        }
        #expect((p.lightConfirmation != nil) == (mode == "focus-focus" || mode == "rest-rest"))
        if let confirmation = p.lightConfirmation {
            #expect(confirmation.executionID == p.snapshot.runtime?.activeExecutionID && confirmation.at == f.clock.now)
        }
        #expect(p.proof != nil)
        try readers(f, name: "topology-" + mode)
    }

    @Test("Start, Skip, Hide retain exact Pending token and distinct outcomes", arguments: ["start", "skip", "hide"])
    func actions(_ action: String) throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let first = try pending(f), token = M3NativePendingToken(first)
        try at(f, 611)
        let result = try f.owner.applyPendingAction(action == "start" ? .start(token) : action == "skip" ? .skip(token) : .hide(token))
        let after = try pending(f)
        #expect(after.generationID == first.generationID && after.revision == first.revision + 1)
        #expect(after.status == (action == "hide" ? .awaitingDecision : .closed))
        #expect(after.askFirst?.initialBoundary == first.askFirst?.initialBoundary)
        if action == "start" { #expect(result.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest) }
        if action == "hide" { #expect(after.askFirst?.promptState == .hiddenUntilFinalRetry) }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.applyPendingAction(.start(token)) }
        try f.recordPreservation(before, bytes: bytes, name: "ask-stale-token-" + action)
        try readers(f, name: "action-" + action)
    }

    @Test("Skip then eligible Rest Now retains prior Skip audit")
    func skipRestNow() throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        try at(f, 611); _ = try f.owner.applyPendingAction(.skip(M3NativePendingToken(try pending(f))))
        let skipped = try pending(f)
        try at(f, 612); let rest = try f.owner.applyPendingAction(.restNow(M3NativePendingToken(skipped)))
        #expect(rest.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
        #expect(try pending(f) == skipped)
        #expect(try M3AskFirstOutcomeEvent.all(in: rest.snapshot.actionEvents).map { $0.1.kind } == [.skipped])
        try readers(f, name: "skip-rest-now")
    }

    @Test("Hide preserves one final retry, including hidden after retry")
    func retryDeadline() throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        try at(f, 611); _ = try f.owner.applyPendingAction(.hide(M3NativePendingToken(try pending(f))))
        try at(f, 615); let retry = try f.owner.reconcileAskEpisode()
        let p = try pending(f)
        #expect(p.askFirst?.finalRetryAt == f.clock.now)
        #expect(try M3NativeAskEpisode.claims(retry.snapshot).count == 1)
        try at(f, 616); _ = try f.owner.applyPendingAction(.hide(M3NativePendingToken(p)))
        #expect(try pending(f).askFirst?.promptState == .hiddenAfterFinalRetry)
        try readers(f, name: "one-final-retry")
    }

    @Test("Idle expires at E; continuing Focus survives E and gap then closes at next Focus", arguments: ["idle", "focus"])
    func expiry(_ mode: String) throws {
        let blocks = mode == "idle" ? [Block(kind: .focus, start: 610, end: 620), .init(kind: .focus, start: 640, end: 660)] : chain
        let f = try fixture(blocks); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let old = try f.repository.loadSnapshot().runtime!.activeExecutionID
        try at(f, mode == "idle" ? 620 : 631)
        if mode == "idle" {
            _ = try f.owner.reconcileAskEpisode()
            #expect(try pending(f).status == .closed)
            #expect(try M3AskFirstOutcomeEvent.all(in: f.repository.loadSnapshot().actionEvents).last?.1.kind == .expiredNoResponse)
        } else {
            #expect(try f.owner.currentPublication().proof != nil)
            #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == old)
        }
        try at(f, 640); let next = try f.owner.reconcileAskEpisode()
        if mode == "focus" {
            #expect(try pending(f).status == .closed)
            #expect(next.snapshot.actualIntervals.first { $0.endedAt == nil }?.plannedOccurrenceID != nil)
            #expect(next.snapshot.runtime?.activeExecutionID != old)
        } else { #expect(try pending(f).status == .awaitingDecision) }
        try readers(f, name: "expiry-" + mode)
    }

    @Test("D2 adjacent Rest replacement and unobserved chain preserve exact provenance", arguments: [false, true])
    func adjacentRest(_ unobserved: Bool) throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 620),
            .init(kind: .rest, start: 620, end: 630), .init(kind: .focus, start: 630, end: 660)])
        defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); let first = try pending(f)
        if !unobserved {
            try at(f, 620, second: 3); _ = try f.owner.reconcileAskEpisode(); let second = try pending(f)
            #expect(first.generationID != second.generationID && second.revision == first.revision + 1)
            #expect(second.askFirst?.continuingFocusExecutionID == first.askFirst?.continuingFocusExecutionID)
        }
        try at(f, 630); _ = try f.owner.reconcileAskEpisode()
        #expect(try M3AskFirstOutcomeEvent.all(in: f.repository.loadSnapshot().actionEvents).count == 2)
        try readers(f, name: "adjacent-rest-\(unobserved)")
    }

    @Test("Genuine Focus/Idle Pending is atomically cleared by Away, unproved, clean and new baseline", arguments: ["away", "unproved", "clean", "reopen", "idle-away", "idle-unproved", "idle-clean", "idle-reopen"])
    func cleanup(_ mode: String) throws {
        let action = mode.replacingOccurrences(of: "idle-", with: "")
        let f = try fixture(mode.hasPrefix("idle-") ? [.init(kind: .focus, start: 610, end: 630)] : chain)
        defer { f.close() }; var source = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); let p = try pending(f)
        try at(f, 611)
        let publication: M3NativeSessionOwner.Publication
        if action == "clean" { publication = try f.owner.cleanClose() }
        else if action == "reopen" {
            try f.reopen(); source = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
            publication = try f.owner.receiveLifecycle()
        } else {
            source.emitForTesting(added: action == "away" ? [.locked] : [], interactivity: .unproved, reading: f.clock.read())
            publication = try f.owner.receiveLifecycle()
        }
        let cleared = try pending(f), audit = try #require(try M3NativeReceiptAuthority.audit(publication.snapshot))
        #expect(cleared.generationID == p.generationID && cleared.askFirst == p.askFirst)
        #expect(cleared.status == (action == "away" ? .interruptedByAway : .closed))
        #expect(audit.pendingCleanups.count == 1)
        #expect(try M3AskFirstOutcomeEvent.all(in: publication.snapshot.actionEvents).isEmpty)
        #expect(publication.receipt?.effects.revisionOwners.count == 2)
        if action == "away" || action == "unproved" || action == "clean" { #expect(publication.proof == nil) }
        #expect(cleared.updatedAt == (action == "reopen" ? p.updatedAt : f.clock.now))
        try readers(f, name: "cleanup-" + mode)
    }

    @Test("Unsupported successor preserves whole batch and frozen failed identities", arguments: ["nil", "automatic"])
    func unsupported(_ policy: String) throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610),
            .init(kind: .rest, start: 610, end: 630, policy: policy == "nil" ? nil : .automatic)])
        defer { f.close() }; _ = try enroll(f); let held = try #require(try f.owner.currentPublication().proof)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(); try at(f, 611)
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.reconcileAskEpisode() }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(try !held.admits(snapshot: before, storeURL: f.repository.storeURL))
        try at(f, 612)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == command)
        try f.recordPreservation(before, bytes: bytes, name: "ask-unsupported-" + policy, command: command)
    }

    @Test("All save fault phases preserve bytes or recover exact ACK without resend", arguments: ["beforeMutation", "afterChild", "beforeSave", "afterCommit"])
    func faults(_ phase: String) throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); try at(f, 615)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(phase == "beforeMutation" ? .beforeMutation : phase == "afterChild" ? .afterChild : phase == "beforeSave" ? .beforeSave : .afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileAskEpisode() }
        let command = try #require(f.owner.unacknowledgedCommand)
        if phase != "afterCommit" { try f.recordPreservation(before, bytes: bytes, name: "ask-fault-" + phase, command: command) }
        let result = try f.owner.retry(), claims = try M3NativeAskEpisode.claims(result.snapshot)
        #expect(result.receipt?.operationID == command.operationID && claims.count == 1)
        var callbacks = 0
        #expect(try !f.owner.dispatchForRecording(claims[0].claimID) { _ in callbacks += 1 })
        #expect(callbacks == 0)
        try readers(f, name: "fault-" + phase)
    }

    @Test("Single wake and at-most-once callback resist stale token and reentry")
    func producer() throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640),
            .init(kind: .focus, start: 650, end: 660)])
        defer { f.close() }; _ = try enroll(f)
        let scheduler = NativeAskScheduler(); var claims: [UUID] = [], reentryRefusals = 0
        let producer = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { claim in
                claims.append(claim.claimID)
                do { _ = try f.owner.reconcileAskEpisode() } catch { reentryRefusals += 1 }
                return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
            }
        producer.reconcile(); let old = try #require(producer.nextWake)
        #expect(scheduler.activeCount == 1 && old.kind == .structural)
        try at(f, 610); producer.deadlineFired(old)
        #expect(producer.state == .ready && scheduler.activeCount == 1)
        let heads = try #require(producer.nextWake); #expect(heads.kind == .headsUp && heads.at > f.clock.now)
        try at(f, 615); producer.deadlineFired(heads)
        #expect(claims.count == 1 && reentryRefusals == 1 && scheduler.activeCount == 1)
        producer.deadlineFired(heads); #expect(claims.count == 1)
        try at(f, 620); producer.deadlineFired(try #require(producer.nextWake))
        try at(f, 625); producer.deadlineFired(try #require(producer.nextWake))
        #expect(claims.count == 2 && Set(claims).count == 2)
        #expect(try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).map(\.channel) == [.headsUp, .finalRetry])
        producer.stop(); #expect(scheduler.activeCount == 0)
        try readers(f, name: "producer")
    }

    @Test("B02 owns close and new-day Ask children in one save", arguments: [false, true])
    func boundary(_ separateClose: Bool) throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        if separateClose {
            try at(f, 1020); let terminal = try f.owner.reconcileAskEpisode()
            #expect(terminal.snapshot.runtime?.activeExecutionID == nil)
            #expect(try pending(f).status == .closed)
        }
        let next = try SelectedDayPlanTime.instant(on: f.second, minute: 550, in: f.zone)
        f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next
        let counter = NativeAskSaveCounter()
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { _ in counter.increment() }
        let result = try f.owner.reconcileAskEpisode()
        NotificationCenter.default.removeObserver(observer)
        #expect(counter.count == 1)
        #expect(try result.proof != nil && pending(f).status == .awaitingDecision)
        #expect(result.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        let root = try #require(result.receipt)
        #expect(root.effects.revisionOwners.count == (separateClose ? 1 : 2))
        let batch = try #require(root.effects.children.first { M3DayBoundaryAuthority.hasRequestFormatMarker(in: $0.requestData) })
        _ = try M3DayBoundaryAuthority.validatedResult(receipt: batch, receipts: result.snapshot.actionReceipts,
            runtimeRevision: result.snapshot.runtime?.sessionRevision)
        try readers(f, name: "boundary-\(separateClose)")
    }

    @Test("Native same-instant Start retains true predecessor and permanent point IDs")
    func actualPoint() throws {
        let f = try fixture(chain); defer { f.close() }; let source = try enroll(f)
        try at(f, 610); let manual = try f.owner.transitionActual(.manualFocus)
        let id = try #require(manual.snapshot.runtime?.activeExecutionID)
        _ = try f.owner.reconcileAskEpisode()
        let start = try f.owner.applyPendingAction(.start(M3NativePendingToken(try pending(f))))
        let audit = try #require(try M3NativeReceiptAuthority.audit(start.snapshot))
        #expect(audit.retiredPoints[id]?.original.executionID == id)
        let child = try #require(start.receipt?.effects.children.first)
        let command = try M3NativeWire.decode(M3AskFirstTransitionCommand.self, child.requestData)
        let result = try M3NativeWire.decode(M3AskFirstTransitionReceipt.self, child.resultData)
        #expect(command.expectedExecutionID == id && result.endedExecutionID == id)
        let restID = try #require(start.snapshot.runtime?.activeExecutionID)
        source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        let away = try f.owner.receiveLifecycle(), second = try #require(try M3NativeReceiptAuthority.audit(away.snapshot))
        #expect(second.retiredPoints[restID]?.openingOperationID == child.operationID)
        #expect(second.retiredPoints.count == audit.retiredPoints.count + 1)
        try readers(f, name: "actual-points")
    }

    @Test("Expiry withholds ordinary proof and source facts close the saved end before Unknown", arguments: ["normal", "away"])
    func ordinaryEnd(_ mode: String) throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .focus, start: 610, end: 620),
            .init(kind: .rest, start: 630, end: 650)])
        defer { f.close() }; let source = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let held = try #require(try f.owner.currentPublication().proof), before = try f.repository.loadSnapshot()
        try at(f, 621)
        #expect(try !held.admits(snapshot: before, storeURL: f.repository.storeURL))
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.currentPublication() }
        if mode == "away" {
            source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
            let result = try f.owner.receiveLifecycle()
            #expect(result.snapshot.actualIntervals.contains { $0.kind == .unknown && $0.startedAt == f.clock.now.addingTimeInterval(-60) && $0.endedAt == f.clock.now })
            #expect(result.proof == nil)
        } else {
            let result = try f.owner.reconcileAskEpisode()
            #expect(result.proof != nil && result.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        }
        try readers(f, name: "ordinary-end-" + mode)
    }

    @Test("Post-ACK window, source, and new owner suppress dispatch without resend", arguments: ["late", "revoked", "queued", "reopen"])
    func dispatchFence(_ mode: String) throws {
        let f = try fixture(chain); defer { f.close() }; let source = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); try at(f, 615)
        let result = try f.owner.reconcileAskEpisode(), claim = try #require(try M3NativeAskEpisode.claims(result.snapshot).first)
        if mode == "late" { try at(f, 630) }
        if mode == "revoked" { source.revokeForTesting() }
        if mode == "queued" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
        if mode == "reopen" {
            try f.reopen(); _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
            _ = try f.owner.receiveLifecycle()
        }
        var callbacks = 0
        do { #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }) } catch {}
        #expect(callbacks == 0)
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        #expect(try !f.repository.loadSnapshot().actionEvents.contains { $0.kind == M3NativeDeliveryResult.eventKind })
        try readers(f, name: "dispatch-fence-" + mode)
    }

    @Test("Delivery diagnostics preserve denied/failure state and cannot reset claim", arguments: M3NativeDeliveryResult.Notification.allCasesForTesting)
    func diagnostic(_ notification: M3NativeDeliveryResult.Notification) throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); try at(f, 615)
        let result = try f.owner.reconcileAskEpisode(), claim = try #require(try M3NativeAskEpisode.claims(result.snapshot).first)
        var callbacks = 0
        #expect(try f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        _ = try f.owner.recordDeliveryResult(.init(claimID: claim.claimID, notification: notification, companion: .unavailable))
        #expect(try callbacks == 1 && pending(f).askFirst?.finalRetryAt == claim.at)
        try readers(f, name: "diagnostic-" + notification.rawValue)
    }

    @Test("All common readers reject forged Pending, cleanup, child, outcome, delivery and profile", arguments: ["pending", "cleanup", "child", "outcome", "delivery", "profile"])
    func forged(_ mode: String) throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); try at(f, 615)
        _ = try f.owner.reconcileAskEpisode()
        if mode == "cleanup" { try at(f, 616); _ = try f.owner.cleanClose() }
        if mode == "outcome" { try at(f, 616); _ = try f.owner.applyPendingAction(.skip(M3NativePendingToken(try pending(f)))) }
        let original = try f.repository.loadSnapshot(), bytes = try f.bytes()
        var events = original.actionEvents, receipts = original.actionReceipts
        if mode == "child" {
            let audit = try #require(try M3NativeReceiptAuthority.audit(original))
            let childID = try #require(audit.receipts[audit.latest.command.operationID]?.effects.children.last?.operationID)
            receipts.removeAll { $0.operationID == childID }
        }
        else {
            let kind = mode == "pending" || mode == "cleanup" ? M3PendingPayload.eventKind : mode == "outcome" ? M3AskFirstOutcomeEvent.eventKind
                : mode == "delivery" ? M3NativeDeliveryClaim.eventKind : M3NativeWire.commitKind
            let index = try #require(events.lastIndex { $0.kind == kind }), event = events[index]
            let payload = try #require(event.payload)
            var json = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
            if mode == "profile" { json["askProfile"] = "caller-invented" }
            else if mode == "delivery" { json["lineageID"] = UUID().uuidString }
            else if mode == "outcome" { json["resolvedAt"] = 0 }
            else { json["revision"] = 0 }
            events[index] = .init(eventID: event.eventID, idempotencyKey: event.idempotencyKey,
                occurredAt: event.occurredAt, kind: event.kind, payload: try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
        }
        let bad = M3NativeReceiptAuthority.changing(original, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: f.clock.read()) {} else { Issue.record("Forged native state admitted") }
        try f.record(bad, name: "ask-bad-" + mode)
        try f.recordPreservation(original, bytes: bytes, name: "ask-forged-readonly-" + mode)
    }

    @Test("V1 absent extension preserves exact old state digest and receipt bytes")
    func absence() throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        let snapshot = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        struct OldState: Encodable {
            let configuration: Data; let revision: Int; let active: UUID?
            let plans: [SelectedDayPlan]; let occurrences: [M3PlannedOccurrence]
            let actuals: [M3ActualInterval]; let lifecycle: [M3LifecycleInterval]; let devices: [M3DeviceIdentity]
        }
        let r = snapshot.runtime!
        let old = OldState(configuration: r.configuration, revision: r.sessionRevision, active: r.activeExecutionID,
            plans: try M3NativeReceiptAuthority.plans(snapshot, keepingLocks: true),
            occurrences: snapshot.plannedOccurrences.sorted { $0.occurrenceID.uuidString < $1.occurrenceID.uuidString },
            actuals: snapshot.actualIntervals.sorted { $0.executionID.uuidString < $1.executionID.uuidString },
            lifecycle: snapshot.lifecycleIntervals.sorted { $0.intervalID.uuidString < $1.intervalID.uuidString },
            devices: snapshot.deviceIdentities.sorted { $0.deviceID.uuidString < $1.deviceID.uuidString })
        #expect(try M3NativeWire.digest(old) == M3NativeReceiptAuthority.stateDigest(snapshot))
        #expect(audit.latest.askProfile == nil)
        for receipt in snapshot.actionReceipts where (try? M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)) != nil {
            let result = try M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)
            #expect(try result.effects.askEpisode == nil && M3NativeWire.encode(result) == receipt.resultData)
        }
        try readers(f, name: "v1-absence")
    }

    @Test("Unrelated manual Pending action refuses unchanged; fresh no-write reconciliation can requalify")
    func manualRefusal() throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.transitionActual(.manualRest) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "ask-manual-refusal")
        let refreshed = try f.owner.reconcileAskEpisode()
        #expect(refreshed.proof != nil && refreshed.receipt == nil)
        try f.recordPreservation(before, bytes: bytes, name: "ask-no-write-refresh")
        _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(try pending(f))))
        try readers(f, name: "manual-refusal-refresh")
    }

    @Test("A retry at E is excluded for both Idle and continuing Focus", arguments: ["idle", "focus"])
    func retryAtExpiry(_ mode: String) throws {
        let blocks: [Block] = mode == "idle" ? [.init(kind: .focus, start: 610, end: 615)]
            : [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 615), .init(kind: .focus, start: 620, end: 660)]
        let f = try fixture(blocks); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let snapshot = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let wake = try #require(try M3NativeAskEpisode.nextWake(snapshot, audit: audit, at: f.clock.now, generation: 1))
        #expect(wake.kind != .retry)
        try at(f, mode == "idle" ? 615 : 620); _ = try f.owner.reconcileAskEpisode()
        #expect(try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).isEmpty)
        try readers(f, name: "retry-at-E-" + mode)
    }

    @Test("A real save delay requalifies post-ACK ordinary execution and effect windows", arguments: ["start", "retry", "headsUp"])
    func saveClock(_ mode: String) throws {
        let f = try fixture(mode == "headsUp" ? [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)] : chain)
        defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode()
        try at(f, mode == "start" ? 611 : 615)
        let original = f.clock.read()
        let expiredAt = try SelectedDayPlanTime.instant(on: f.first, minute: mode == "headsUp" ? 620 : 630, in: f.zone)
        let after = ClockReading(wallTime: expiredAt, continuousTime: .init(scopeID: original.continuousTime.scopeID,
            seconds: original.continuousTime.seconds + expiredAt.timeIntervalSince(original.wallTime)))
        let captured = NativeAskCaptureClock(original, after: after)
        f.owner.holdClockForTesting { captured.read() }
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextWillSave, object: nil, queue: nil) { _ in captured.advance() }
        let publication: M3NativeSessionOwner.Publication
        if mode == "start" { publication = try f.owner.applyPendingAction(.start(M3NativePendingToken(try pending(f)))) }
        else if mode == "retry" { publication = try f.owner.reconcileAskEpisode() }
        else {
            let s = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(s))
            publication = try f.owner.claimHeadsUp(#require(try M3NativeAskEpisode.reminder(s, audit: audit, at: f.clock.now, generation: 1)))
        }
        NotificationCenter.default.removeObserver(observer)
        #expect(captured.changes == 1)
        let audit = try #require(try M3NativeReceiptAuthority.audit(publication.snapshot))
        #expect(audit.latest.command.reading == original && publication.receipt != nil)
        if mode != "retry" { #expect(publication.proof == nil) }
        var callbacks = 0
        for claim in try M3NativeAskEpisode.claims(publication.snapshot) {
            do { #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }) } catch {}
            #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 })
        }
        #expect(callbacks == 0)
        struct Evidence: Encodable { let mode: String; let operationID: UUID; let captured: ClockReading; let fresh: ClockReading; let saves: Int; let hasProof: Bool; let callbacks: Int }
        let evidence = Evidence(mode: mode, operationID: audit.latest.command.operationID, captured: original,
            fresh: captured.read(), saves: captured.changes, hasProof: publication.proof != nil, callbacks: callbacks)
        let path = f.scope.directory.appending(path: "ask-post-save-\(mode).json")
        try M3NativeWire.encode(evidence).write(to: path)
        print("NATIVE_ASK_SAVE_CLOCK:\(path.path)")
        try readers(f, name: "save-clock-" + mode)
    }

    @Test("Natural exit and genuine new process recover Pending/claim without resend", arguments: [false, true])
    func crossProcess(_ clean: Bool) throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        let bundle = try #require(Bundle(for: NativeAskTestBundle.self).executableURL)
        func run(_ mode: String) throws -> NativeAskProcessEvidence {
            let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
                "--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeAskProcessEntry/run"
            ], environment: ["GL_NATIVE_ASK_SCOPE": scope.directory.path, "GL_NATIVE_ASK_MODE": mode],
                log: scope.directory.appending(path: "ask-process-\(mode).log"))
            try #require(child.join()); let output = try child.capturedOutput(), errors = try child.capturedErrors()
            #expect(child.status == 0, "\(String(decoding: output, as: UTF8.self)) \(String(decoding: errors, as: UTF8.self))")
            return try M3NativeWire.decode(NativeAskProcessEvidence.self,
                Data(contentsOf: scope.directory.appending(path: "ask-process-\(mode).json")))
        }
        let original = try run(clean ? "clean" : "begin"), recovered = try run("recover")
        #expect(original.process != recovered.process && original.sessionID != recovered.sessionID)
        #expect(original.root == recovered.root && original.lineageID == recovered.lineageID && original.inode == recovered.inode)
        #expect(recovered.pendingStatus == .closed && recovered.classification == (clean ? "unavailable" : "unknown"))
        #expect(recovered.claimIDs == original.claimIDs && recovered.callbackCount == 0)
        #expect(original.receiptHashes.allSatisfy { recovered.receiptHashes[$0.key] == $0.value })
        print("NATIVE_ASK_PROCESS_EVIDENCE:\(scope.directory.path)")
    }

    @Test("A borrowed or reentrant result has no recorder completion admission")
    func borrowedResult() throws {
        let f = try fixture(chain); defer { f.close() }; _ = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); try at(f, 615)
        let publication = try f.owner.reconcileAskEpisode()
        let claim = try #require(try M3NativeAskEpisode.claims(publication.snapshot).first)
        let result = M3NativeDeliveryResult(claimID: claim.claimID, notification: .accepted, companion: .recorded)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.recordDeliveryResult(result) }
        try f.recordPreservation(before, bytes: bytes, name: "ask-borrowed-result")
        var refused = false
        #expect(try f.owner.dispatchForRecording(claim.claimID) { _ in
            do { _ = try f.owner.recordDeliveryResult(result) } catch M3NativeSessionError.unsupportedMutation { refused = true } catch { Issue.record("Unexpected callback error") }
        })
        #expect(refused)
        _ = try f.owner.recordDeliveryResult(result)
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.recordDeliveryResult(result) }
        try readers(f, name: "borrowed-result-refusal")
    }

    @Test("Pending cleanup participates in every root rollback/ACK phase", arguments: [
        "away-beforeMutation", "away-afterChild", "away-beforeSave", "away-afterCommit",
        "clean-beforeMutation", "clean-afterChild", "clean-beforeSave", "clean-afterCommit"
    ])
    func cleanupFault(_ name: String) throws {
        let parts = name.split(separator: "-"), phase = String(parts[1])
        let f = try fixture(chain); defer { f.close() }; let source = try enroll(f)
        try at(f, 610); _ = try f.owner.reconcileAskEpisode(); try at(f, 611)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if parts[0] == "away" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
        f.repository.failNativeSessionForTesting(phase == "beforeMutation" ? .beforeMutation : phase == "afterChild" ? .afterChild : phase == "beforeSave" ? .beforeSave : .afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) {
            _ = try parts[0] == "away" ? f.owner.receiveLifecycle() : f.owner.cleanClose()
        }
        let frozen = try #require(f.owner.unacknowledgedCommand)
        if phase != "afterCommit" { try f.recordPreservation(before, bytes: bytes, name: "ask-cleanup-fault-" + name, command: frozen) }
        let result = try f.owner.retry(), audit = try #require(try M3NativeReceiptAuthority.audit(result.snapshot))
        #expect(result.receipt?.operationID == frozen.operationID && audit.pendingCleanups.count == 1)
        #expect(try pending(f).generationID == M3PendingPayload.current(in: before.actionEvents)?.generationID)
        try readers(f, name: "cleanup-fault-" + name)
    }

    @Test("A source event during recorder callback is serialized before further wake or result")
    func callbackSource() throws {
        let f = try fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; let source = try enroll(f), scheduler = NativeAskScheduler()
        var producer: M3NativeAskProducer?, callbacks = 0
        producer = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { claim in
                callbacks += 1
                if claim.channel == .finalRetry {
                    source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
                    producer?.sourceDidChange()
                }
                return .init(claimID: claim.claimID, notification: .accepted, companion: .recorded)
            }
        let p = try #require(producer); p.reconcile()
        for minute in [610, 615, 620, 625] { try at(f, minute); p.deadlineFired(try #require(p.nextWake)) }
        #expect(callbacks == 2 && p.state == .noninteractive && scheduler.activeCount == 0)
        #expect(try pending(f).status == .interruptedByAway)
        #expect(try f.repository.loadSnapshot().actionEvents.filter { $0.kind == M3NativeDeliveryResult.eventKind }.count == 1)
        try readers(f, name: "callback-source")
        p.stop(); producer = nil
    }
}

private final class NativeAskTestBundle: NSObject {}
private struct NativeAskProcessEvidence: Codable {
    let process: String; let sessionID: UUID; let root: M3NativeRootIdentity; let lineageID: UUID
    let inode: UInt64; let pendingStatus: M3PendingPayload.Status; let classification: String?
    let claimIDs: [UUID]; let callbackCount: Int; let receiptHashes: [String: String]
}
@Suite("Private native Ask natural-exit helper", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_ASK_SCOPE"] != nil)) @MainActor
struct NativeAskProcessEntry {
    @Test func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_ASK_SCOPE"], let mode = env["GL_NATIVE_ASK_MODE"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot), date = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
        let zone = TimeZone(identifier: "America/Vancouver")!
        let start = try SelectedDayPlanTime.instant(on: date, minute: mode == "recover" ? 617 : 600, in: zone)
        let rootAdmission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: start, fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        defer { try? repository.shutdown(); try? rootAdmission.close() }
        if mode != "recover" {
            let authored = start.addingTimeInterval(-3 * 86400)
            try NativeSessionFixture.seed(repository, first: date, zone: zone, authoredAt: authored,
                plan: false, workdayStart: 540, workdayEnd: 1020)
            let service = NativeSessionFixture.service(repository, zone: zone, authoredAt: authored)
            for day in [date, try WorkdayCalendar.day(after: date)] {
                _ = try service.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 610, note: "private helper", startPolicyOverride: .askFirst),
                    .init(id: UUID(), kind: .rest, startMinute: 610, endMinute: 630, note: "private helper", startPolicyOverride: .askFirst)],
                    for: day, expectedRevision: 0, within: service.workday(for: day))
            }
        }
        let clock = NativeSessionClock(start), owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        owner.holdClockForTesting { clock.read() }
        if mode != "recover" { _ = try owner.beginOrRecover() }
        _ = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        _ = try owner.receiveLifecycle()
        if mode != "recover" {
            clock.now.addTimeInterval(10 * 60); clock.seconds += 10 * 60
            _ = try owner.reconcileAskEpisode()
            clock.now.addTimeInterval(5 * 60); clock.seconds += 5 * 60
            _ = try owner.reconcileAskEpisode()
            if mode == "clean" { clock.now.addTimeInterval(60); clock.seconds += 60; _ = try owner.cleanClose() }
        }
        let snapshot = try repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let claims = try M3NativeAskEpisode.claims(snapshot); var callbacks = 0
        if mode == "recover" {
            for claim in claims { #expect(try !owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 }) }
        }
        try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        let attrs = try FileManager.default.attributesOfItem(atPath: repository.storeURL.path)
        let pending = try #require(try M3PendingPayload.current(in: snapshot.actionEvents))
        let evidence = NativeAskProcessEvidence(process: audit.latest.command.process, sessionID: audit.latest.marker.sessionID,
            root: audit.origin.root, lineageID: audit.origin.lineageID,
            inode: (attrs[.systemFileNumber] as! NSNumber).uint64Value, pendingStatus: pending.status,
            classification: snapshot.actualIntervals.first { $0.kind == .unknown || $0.kind == .unavailable }?.kind.rawValue,
            claimIDs: claims.map(\.claimID), callbackCount: callbacks,
            receiptHashes: try Dictionary(uniqueKeysWithValues: snapshot.actionReceipts.map { ($0.operationID.uuidString, try M3NativeWire.digest($0)) }))
        try M3NativeWire.encode(evidence).write(to: scope.directory.appending(path: "ask-process-\(mode).json"))
        try M3NativeWire.encode(snapshot).write(to: scope.directory.appending(path: "ask-process-\(mode)-snapshot.json"))
        print("NATIVE_ASK_HELPER_NATURAL_EXIT:\(mode):\(audit.latest.command.process)")
    }
}

private extension M3NativeDeliveryResult.Notification {
    static let allCasesForTesting: [Self] = [.accepted, .denied, .permissionNotRequested, .failed]
}
private final class NativeAskSaveCounter: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
private final class NativeAskCaptureClock: @unchecked Sendable {
    private let lock = NSLock(); private var current: ClockReading; private let after: ClockReading
    private var changeCount = 0
    init(_ current: ClockReading, after: ClockReading) { self.current = current; self.after = after }
    func read() -> ClockReading { lock.withLock { current } }
    func advance() { lock.withLock { current = after; changeCount += 1 } }
    var changes: Int { lock.withLock { changeCount } }
}

@MainActor private final class NativeAskScheduler: RuntimeWakeScheduling {
    final class Cancellation: RuntimeWakeCancellation {
        var cancelled = false
        func cancel() { cancelled = true }
    }
    var cancellations: [Cancellation] = []
    var activeCount: Int { cancellations.filter { !$0.cancelled }.count }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let cancellation = Cancellation(); cancellations.append(cancellation); return cancellation
    }
}
#endif
