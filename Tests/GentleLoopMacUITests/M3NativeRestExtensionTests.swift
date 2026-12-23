#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native timed-Rest extension service", .serialized) @MainActor
struct M3NativeRestExtensionTests {
    let base = M3NativeAskEpisodeTests(), auto = M3NativeAutomaticTests()
    func fixture(_ blocks: [M3NativeAskEpisodeTests.Block]? = nil) throws -> NativeSessionFixture {
        try auto.fixture(blocks ?? [.init(kind: .rest, start: 540, end: 610), .init(kind: .focus, start: 610, end: 650)])
    }
    func enrolled(_ f: NativeSessionFixture) throws -> M3NativeAskProducer {
        _ = try base.enroll(f)
        let p = try auto.producer(f); p.reconcile(); #expect(p.state == .ready); return p
    }
    func audit(_ f: NativeSessionFixture) throws -> M3NativeReceiptAuthority { try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())) }
    func record(_ f: NativeSessionFixture, _ name: String) throws {
        try auto.readers(f, "rest-extension-" + name)
        let s = try f.repository.loadSnapshot(), a = try audit(f)
        let observation = try M3NativeDayBoundarySource.observe(snapshot: s, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(s))
        #expect(!observation.shouldAdvance)
        #expect(a.context.active(s)?.executionID == M3NativeAskEpisode.current(s).flatMap { a.context.progress($0.executionID)?.executionID })
    }
    @Test("One retained U wake suppresses covered blocks and closes to current target", arguments: ["focus", "rest", "gap", "late", "missed"])
    func loop(_ mode: String) throws {
        var blocks: [M3NativeAskEpisodeTests.Block] = [.init(kind: .rest, start: 540, end: 610), .init(kind: .focus, start: 610, end: 614), .init(kind: .focus, start: 615, end: 619)]
        if mode == "rest" { blocks.append(.init(kind: .rest, start: 625, end: 640)) }
        else if mode == "gap" { blocks.append(.init(kind: .focus, start: 635, end: 650)) }
        else { blocks.append(.init(kind: .focus, start: 620, end: mode == "missed" ? 626 : 650)); if mode == "missed" { blocks.append(.init(kind: .rest, start: 640, end: 650)) } }
        let f = try fixture(blocks); defer { f.close() }; _ = try base.enroll(f)
        let scheduler = AutomaticScheduler(); var callbacks: [M3NativeDeliveryChannel] = []
        let p = try auto.producer(f, scheduler: scheduler) { c in callbacks.append(c.channel); return .init(claimID: c.claimID, notification: .denied, companion: .recorded) }; defer { p.stop() }; p.reconcile()
        let initial = try f.repository.loadSnapshot(), old = try #require(M3NativeAskEpisode.current(initial)), plans = initial.planDocuments
        for _ in 0..<3 { try p.extendRest(by: 300) }
        let extended = try f.repository.loadSnapshot(), a = try audit(f), numbers = try #require(try a.restNumbers(for: old.executionID)), bytes = try f.bytes()
        #expect(numbers.totalSeconds == 900 && scheduler.activeCount == 1 && p.nextWake?.at == numbers.effectiveEndAt)
        #expect(extended.actualIntervals == initial.actualIntervals && extended.planDocuments == plans && callbacks.isEmpty)
        #expect(try p.restControls()?.availableSeconds.isEmpty == true && p.countdownValue() == nil)
        for minute in [610, 615, 620, 624] { try base.at(f, minute); p.reconcile(); #expect(p.nextWake?.at == numbers.effectiveEndAt && p.state == .ready) }
        try f.recordPreservation(extended, bytes: bytes, name: "extension-covered-" + mode)
        try record(f, "covered-" + mode)
        try base.at(f, mode == "late" ? 628 : mode == "missed" ? 641 : 625); p.deadlineFired(try #require(p.nextWake))
        let s = try f.repository.loadSnapshot(), current = try #require(M3NativeAskEpisode.current(s))
        #expect(s.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == numbers.effectiveEndAt)
        #expect(current.startedAt == f.clock.now && current.executionID != old.executionID && p.state == .ready)
        #expect(current.kind == (mode == "gap" ? .idle : mode == "rest" || mode == "missed" ? .rest : .focus))
        let oldPlan = try M3NativeReceiptAuthority.planDigest(initial, keepingLocks: false), currentPlan = try M3NativeReceiptAuthority.planDigest(s, keepingLocks: false)
        #expect(currentPlan == oldPlan && s.plannedOccurrences == initial.plannedOccurrences)
        #expect(callbacks.filter { $0 == .started }.count == (mode == "gap" ? 0 : 1))
        #expect(!s.actualIntervals.contains { $0.executionID != old.executionID && $0.startedAt < f.clock.now && $0.startedAt > old.startedAt })
        try record(f, "completion-" + mode)
    }
    @Test("Recovered, normal, early and temporary openings have canonical extension bases", arguments: ["recovered", "normal", "early", "temporary"])
    func openings(_ mode: String) throws {
        let f = try mode == "recovered" ? fixture() : auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; let p = try enrolled(f); defer { p.stop() }
        if mode == "normal" { try base.at(f, 620); p.reconcile() }
        if mode == "early" { try base.at(f, 610); p.reconcile(); try base.at(f, 619, second: 56); try p.manual(.manualRest) }
        if mode == "temporary" { try base.at(f, 601); try p.manual(.manualRest) }
        let s = try f.repository.loadSnapshot(), current = try #require(M3NativeAskEpisode.current(s)), before = try audit(f), opening = try #require(before.context.opening(current.executionID))
        if mode == "recovered" { #expect(before.validatedOpenings[current.executionID] == nil && s.actionReceipts.contains { $0.operationID == opening.operationID && M3NativeWire.isRoot($0.requestData) }) }
        try p.extendRest(by: 60); try p.extendRest(by: 300)
        let a = try audit(f), progress = try #require(a.context.progress(current.executionID))
        #expect(progress.totalSeconds == 360 && progress.openingOperationID == opening.operationID)
        #expect(progress.baseEndAt == (try SelectedDayPlanTime.instant(on: f.first, minute: mode == "temporary" ? 620 : mode == "recovered" ? 610 : 640, in: f.zone)))
        #expect(progress.previousEventID != nil && progress.at == f.clock.now)
        try record(f, "opening-" + mode)
    }
    @Test("Same-time increment checkpoint retains original opening during point retirement", arguments: ["focus", "away", "exit"])
    func points(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot())), opening = try #require(try audit(f).context.opening(old.executionID))
        try p.extendRest(by: 60); let extensionCommit = try audit(f).latest.command.frameID
        if mode == "focus" { try p.manual(.manualFocus) }
        else if mode == "exit" { _ = try f.owner.cleanClose() }
        else { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()); p.sourceDidChange() }
        let a = try audit(f), point = try #require(a.retiredPoints[old.executionID])
        #expect(point.original == old && point.at == old.startedAt && point.openingOperationID == opening.operationID && point.checkpointCommitID == extensionCommit)
        let finalSnapshot = try f.repository.loadSnapshot()
        #expect(a.context.progress(old.executionID)?.totalSeconds == 60 && a.context.active(finalSnapshot) == nil)
        try record(f, "point-" + mode)
    }
    @Test("Extension and multi-child late completion retain rollback bytes and exact frozen ACK", arguments: ["increment", "completion", "manual"])
    func rollback(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let p = try enrolled(f); defer { p.stop() }
        if mode != "increment" { try p.extendRest(by: 300); try base.at(f, mode == "completion" ? 617 : 611) }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), a = try audit(f)
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) {
            if mode == "increment" { _ = try f.owner.automaticExtendRest(by: 300) }
            else if mode == "manual" { _ = try f.owner.automaticManual(.manualFocus) }
            else { _ = try f.owner.reconcileAutomaticEpisode() }
        }
        let c = try #require(f.owner.unacknowledgedCommand), d = try M3NativeReceiptAuthority.derive(c, origin: a.origin, before: before, prior: a.latest, context: a.context)
        try f.recordPreservation(before, bytes: bytes, name: "extension-fault-" + mode + "-before", command: c)
        for child in d.receipt.effects.children {
            f.repository.failNativeSessionForTesting(.afterOwnedChild(child.operationID))
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
            #expect(f.owner.unacknowledgedCommand == c)
            try f.recordPreservation(before, bytes: bytes, name: "extension-fault-" + mode + "-" + child.operationID.uuidString, command: c)
        }
        f.repository.failNativeSessionForTesting(.beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
        try f.recordPreservation(before, bytes: bytes, name: "extension-fault-" + mode + "-save", command: c)
        #expect(try f.owner.retry().receipt == d.receipt && f.owner.unacknowledgedCommand == nil)
        for claim in try M3NativeAskEpisode.claims(f.repository.loadSnapshot()) { #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("retry dispatched") }) }
        try record(f, "rollback-" + mode)
    }
    @Test("Committed lost increment ACK deduplicates and rearms one U without a new write")
    func lostACK() throws {
        let f = try fixture(); defer { f.close() }; let p = try enrolled(f); defer { p.stop() }
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { try p.extendRest(by: 300) }
        let c = try #require(f.owner.unacknowledgedCommand), committed = try f.repository.loadSnapshot(), bytes = try f.bytes()
        try base.at(f, 601); p.retry(); #expect(p.state == .ready && f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(committed, bytes: bytes, name: "extension-lost-ACK", command: c)
        #expect(p.nextWake?.at == (try audit(f).context.progress(M3NativeAskEpisode.current(committed)!.executionID)?.effectiveEndAt))
        try record(f, "lost-ACK")
    }
    @Test("Covered and exact-U unsupported policies reject entire increment with original IDs", arguments: ["nil", "ask", "exact"])
    func unsupported(_ mode: String) throws {
        let f = try base.fixture([.init(kind: .rest, start: 540, end: 610, policy: .automatic), .init(kind: .focus, start: 610, end: mode == "exact" ? 615 : 613, policy: .automatic), .init(kind: .rest, start: mode == "exact" ? 615 : 613, end: 630, policy: mode == "ask" ? .askFirst : nil)])
        defer { f.close() }; let p = try enrolled(f); defer { p.stop() }; let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.unsupportedMutation) { try p.extendRest(by: 300) }
        let c = try #require(f.owner.unacknowledgedCommand); try base.at(f, 601)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == c)
        try f.recordPreservation(before, bytes: bytes, name: "extension-unsupported-" + mode, command: c)
    }
    @Test("Native numerical truth is shared and legacy mutation/availability is explicitly refused")
    func numerical() throws {
        let f = try fixture(); defer { f.close() }; let p = try enrolled(f); defer { p.stop() }; try p.extendRest(by: 300)
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot())), a = try audit(f), service = M3RuntimeActionService(repository: f.repository, admission: { _ in throw M3NativeSessionError.unsupportedMutation })
        #expect(try service.nativeRestNumbers(for: old.executionID) == a.restNumbers(for: old.executionID))
        #expect(try service.restExtensionDeadline(at: f.clock.now) == a.restNumbers(for: old.executionID)?.effectiveEndAt)
        #expect(service.availableRestExtensionSeconds(at: f.clock.now).isEmpty)
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try service.restExtensionProgress(for: old.executionID) }
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try service.prepareRestExtension(by: 60, operationID: UUID(), at: f.clock.now) }
        try base.at(f, 601); try p.manual(.manualFocus)
        #expect(try service.nativeRestNumbers(for: old.executionID)?.totalSeconds == 300)
        #expect(try p.restControls() == nil)
        try record(f, "numeric-closed")
    }
    @Test("Actual U or early manual closure reconstructs future reminder lower bound", arguments: ["U", "manual"])
    func cut(_ mode: String) throws {
        let f = try auto.fixture(mode == "U" ? [.init(kind: .rest, start: 540, end: 610), .init(kind: .focus, start: 618, end: 640)] : [.init(kind: .focus, start: 540, end: 610), .init(kind: .focus, start: 620, end: 640)])
        defer { f.close() }; let p = try enrolled(f); defer { p.stop() }
        if mode == "manual" { try base.at(f, 601); try p.manual(.manualRest) }
        try p.extendRest(by: 300)
        try base.at(f, mode == "U" ? 615 : 617)
        if mode == "manual" { try p.manual(.endTemporary) } else { p.reconcile() }
        let s = try f.repository.loadSnapshot(), a = try audit(f), next = try #require(M3NativeAutomaticEpisode.nextOccurrence(s, at: f.clock.now))
        #expect(a.context.closureCut(for: next) == f.clock.now)
        #expect(M3NativeAutomaticEpisode.previousEnd(s, for: next, context: a.context) == f.clock.now)
        let heads = try M3NativeAskEpisode.claims(s).filter { $0.channel == .headsUp }
        #expect(heads.count == 1 && heads[0].at == f.clock.now && heads[0].occurrenceID == next.occurrenceID)
        #expect(M3NativeAskEpisode.current(s)?.kind == .idle)
        try record(f, "closure-cut-" + mode)
    }
    @Test("Old eligible claim and completed result stay fenced after override cancellation", arguments: [false, true])
    func claims(_ completed: Bool) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .focus, start: 620, end: 640)])
        defer { f.close() }; let p = try enrolled(f); defer { p.stop() }; try base.at(f, 601); try p.manual(.manualRest); try base.at(f, 615)
        let before = try f.repository.loadSnapshot(), a = try audit(f), token = try #require(try M3NativeAutomaticEpisode.reminder(before, audit: a, at: f.clock.now, generation: 0))
        _ = try f.owner.claimAutomaticHeadsUp(token)
        let claim = try #require(try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).first { $0.channel == .headsUp })
        if completed { #expect(try f.owner.dispatchForRecording(claim.claimID) { _ in }) }
        _ = try f.owner.automaticExtendRest(by: 300); try base.at(f, 616); try p.manual(.endTemporary)
        let frozen = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("revived claim") })
        #expect(try f.owner.recordDeliveryResult(.init(claimID: claim.claimID, notification: .denied, companion: .recorded)).receipt == nil)
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(frozen, bytes: bytes, name: "extension-claim-fence-\(completed)")
        try record(f, "claim-fence-\(completed)")
    }
}
#endif
