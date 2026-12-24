#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Ask current Rest actions", .serialized) @MainActor
struct M3NativeAskRestActionsTests {
    let h = M3NativeAskEpisodeTests()
    struct Rig {
        let f: NativeSessionFixture; let life: M3NativeLifecycleSource
        let p: M3NativeAskProducer; let scheduler: AutomaticScheduler
    }
    func prepare(target: String = "focus", policy: SelectedDayPlanStartPolicy? = .askFirst) throws -> Rig {
        let end = target == "terminal" ? 1015 : 620
        var blocks: [M3NativeAskEpisodeTests.Block] = [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: end)]
        if target != "terminal" { blocks.append(.init(kind: target == "rest" ? .rest : .focus, start: target == "gap" ? 630 : 620, end: 660, policy: policy)) }
        let f = try h.fixture(blocks)
        let life = try h.enroll(f)
        try h.at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let pending = try h.pending(f)
        try h.at(f, 611)
        _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        let scheduler = AutomaticScheduler()
        let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        p.reconcile(); #expect(p.state == .ready)
        return .init(f: f, life: life, p: p, scheduler: scheduler)
    }
    func controls(_ x: Rig) throws -> M3NativeAskRestControls { try #require(try x.p.askRestControls()) }
    func readers(_ f: NativeSessionFixture, _ name: String) throws {
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        if f.clock.now > a.origin.coverage.endsAt {
            if case .blocked = M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) {} else { Issue.record("beyond-H advice admitted") }
        } else { #expect(M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) == .recoveryRequired) }
        _ = try M3NativeTemporalFrontier.current(s, prior: a.latest, at: f.clock.now, context: a.context)
        _ = try M3NativeTemporalFrontier.boundary(s, prior: a.latest, context: a.context)
        _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(s))
        try f.record(s, name: "ask-rest-" + name)
        print("ASK_REST_PACKET:\(name):\(f.scope.directory.path)")
    }
    @Test("Frozen token and tagged cases omit old optional absence")
    func representation() throws {
        let token = M3NativeAskRestToken(executionID: UUID(), openingOperationID: UUID(), expectedPreviousExtensionEventID: nil)
        let action = M3NativeAskRestAction.extend(token: token, seconds: 60)
        let bytes = try M3NativeWire.encode(action), obj = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let payload = try #require(obj["extend"] as? [String: Any]), tokenJSON = try #require(payload["token"] as? [String: Any])
        #expect(tokenJSON.count == 2 && payload["seconds"] as? Int == 60)
        #expect(try M3NativeWire.decode(M3NativeAskRestAction.self, bytes) == action)
        let wrapped = try M3NativeWire.encode(M3NativeAskOperation.restAction(action))
        let wrapper = try #require(try JSONSerialization.jsonObject(with: wrapped) as? [String: Any])
        #expect((wrapper["restAction"] as? [String: Any])?["_0"] != nil)
        let old = try M3NativeWire.encode(M3NativeAskEffects(profile: M3NativeAskEpisode.profile, events: []))
        #expect(String(decoding: old, as: UTF8.self).contains("openings") == false)
    }
    @Test("Genuine Ask Start chains C while retaining the same Rest")
    func arithmetic() throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let initial = try controls(x), old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try x.p.restAction(.extend(token: initial.token, seconds: 60))
        let next = try controls(x)
        #expect(next.token.executionID == initial.token.executionID && next.token.expectedPreviousExtensionEventID != nil)
        #expect(next.numbers.totalSeconds == 60 && next.numbers.effectiveEndAt == initial.numbers.baseEndAt.addingTimeInterval(60))
        for increment in [300, 300, 60, 60, 60, 60] { try x.p.restAction(.extend(token: controls(x).token, seconds: increment)) }
        let capped = try controls(x); #expect(capped.numbers.totalSeconds == 900 && capped.availableSeconds.isEmpty)
        #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot()) == old)
        try h.at(f, 622); x.p.reconcile()
        #expect(try controls(x).numbers.totalSeconds == 900 && x.p.nextWake?.at == capped.numbers.effectiveEndAt)
        #expect(x.scheduler.activeCount == 1)
        let s = try f.repository.loadSnapshot(); #expect(try M3NativeAskEpisode.claims(s).filter { $0.channel == .started || $0.channel == .finalRetry }.isEmpty)
        #expect(try M3NativeReceiptAuthority.audit(s)?.latest.automaticProfile == nil)
        let preserved = try f.bytes()
        #expect(throws: (any Error).self) { try x.p.restAction(.extend(token: capped.token, seconds: 60)) }
        try f.recordPreservation(s, bytes: preserved, name: "ask-rest-cap", command: f.owner.unacknowledgedCommand)
        try readers(f, "arithmetic")
    }
    @Test("U closes exactly and directly opens only the observed current target", arguments: ["focus", "rest", "gap", "lateFocus", "lateRest", "terminal"])
    func synchronization(_ target: String) throws {
        let x = try prepare(target: target == "lateRest" ? "rest" : target == "lateFocus" ? "focus" : target), f = x.f
        defer { x.p.stop(); f.close() }
        if target == "terminal" { try h.at(f, 1014) }
        let old = try controls(x); try x.p.restAction(.extend(token: old.token, seconds: 300))
        let numbers = try controls(x).numbers, staleWake = try #require(x.p.nextWake)
        let now = numbers.effectiveEndAt.addingTimeInterval(target.hasPrefix("late") ? 121 : 0)
        f.clock.seconds += now.timeIntervalSince(f.clock.now); f.clock.now = now
        let counter = AskRestSaveCounter(), storeURL = f.repository.storeURL
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in
            guard let context = note.object as? NSManagedObjectContext, context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == storeURL }) == true else { return }; counter.increment()
        }
        _ = try f.owner.reconcileAskEpisode(); NotificationCenter.default.removeObserver(observer)
        #expect(counter.value == 1)
        x.p.reconcile()
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(s.actualIntervals.first { $0.executionID == old.token.executionID }?.endedAt == numbers.effectiveEndAt)
        #expect(try M3NativeAskEpisode.pending(s)?.status != .awaitingDecision)
        #expect(try M3NativeAskEpisode.claims(s).filter { $0.channel == .started }.isEmpty)
        if target == "terminal" { #expect(M3NativeAskEpisode.current(s) == nil && x.scheduler.activeCount == 0) }
        else {
            let current = try #require(M3NativeAskEpisode.current(s))
            #expect(current.startedAt == now && current.executionID != old.token.executionID)
            #expect(current.kind == (target.lowercased().contains("rest") ? .rest : target == "gap" ? .idle : .focus))
            #expect(a.context.active(s) == nil && x.scheduler.activeCount == 1 && x.p.state == .ready)
            if current.kind == .rest { #expect(try a.restNumbers(for: current.executionID)?.totalSeconds == 0) }
        }
        let bytes = try f.bytes(); x.p.deadlineFired(staleWake); x.p.reconcile()
        try f.recordPreservation(s, bytes: bytes, name: "ask-rest-U-repeat-\(target)")
        try readers(f, "U-\(target)")
    }
    @Test("FocusNow has a canonical bound or temporary opening and actual early closure", arguments: ["bound", "temporary"])
    func focusNow(_ binding: String) throws {
        let x = try prepare(target: binding == "temporary" ? "rest" : "focus"), f = x.f; defer { x.p.stop(); f.close() }
        let old = try controls(x); try x.p.restAction(.extend(token: old.token, seconds: 300))
        if binding == "bound" { try h.at(f, 622) }
        let token = try controls(x).token; try x.p.restAction(.focusNow(token: token))
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s)), actual = try #require(M3NativeAskEpisode.current(s))
        #expect(actual.kind == .focus && actual.startedAt == f.clock.now && actual.executionID != token.executionID)
        #expect(s.actualIntervals.first { $0.executionID == token.executionID }?.endedAt == f.clock.now || a.retiredPoints[token.executionID]?.at == f.clock.now)
        let fact = try #require(a.validatedOpenings[actual.executionID]); #expect(fact.manual)
        #expect((actual.plannedOccurrenceID == nil) == (binding == "temporary"))
        if binding == "temporary" {
            let t = try SelectedDayPlanTime.instant(on: f.first, minute: 620, in: f.zone)
            #expect(fact.temporaryEnd == t && a.context.opening(actual.executionID)?.temporaryEnd == t)
            #expect(try M3NativeTemporalFrontier.boundary(s, prior: a.latest, context: a.context) == t)
            try h.at(f, 620); x.p.reconcile()
            let next = try f.repository.loadSnapshot()
            #expect(M3NativeAskEpisode.current(next)?.executionID == actual.executionID)
            #expect(try M3NativeAskEpisode.pending(next)?.askFirst?.continuingFocusExecutionID == actual.executionID)
        }
        #expect(a.context.active(s) == nil && a.latest.askProfile == M3NativeAskEpisode.profile && a.latest.automaticProfile == nil)
        try readers(f, "focusNow-\(binding)")
    }
    @Test("Mixed/missed prefix and stale opening refuse without effects", arguments: ["mixed", "nil", "opening", "previous"])
    func invalid(_ mode: String) throws {
        let x = try prepare(policy: mode == "mixed" ? .automatic : mode == "nil" ? nil : .askFirst), f = x.f; defer { x.p.stop(); f.close() }
        let controls = try controls(x)
        if mode == "previous" { try x.p.restAction(.extend(token: controls.token, seconds: 60)) }
        let s = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let token = mode == "opening" ? M3NativeAskRestToken(executionID: controls.token.executionID, openingOperationID: UUID(), expectedPreviousExtensionEventID: nil) : controls.token
        #expect(throws: (any Error).self) { try x.p.restAction(.extend(token: token, seconds: 300)) }
        let frozen = try #require(f.owner.unacknowledgedCommand)
        #expect(throws: (any Error).self) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == frozen)
        try f.recordPreservation(s, bytes: bytes, name: "ask-rest-invalid-" + mode, command: frozen)
        try readers(f, "invalid-" + mode)
    }
    @Test("Extension/FocusNow/U failures retain exact command and response loss drains only frozen prefixes", arguments: ["extension", "focus", "U"], ["beforeMutation", "afterChild", "beforeSave", "afterCommit"])
    func atomic(_ operation: String, _ phase: String) throws {
        let x = try prepare(target: "rest"), f = x.f; defer { x.p.stop(); f.close() }
        var token = try controls(x).token
        if operation == "U" {
            try x.p.restAction(.extend(token: token, seconds: 300)); token = try controls(x).token
            try h.at(f, 625)
        }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let fault: CoreDataM3DataRepository.NativeSessionFault = phase == "beforeMutation" ? .beforeMutation : phase == "afterChild" ? .afterChild : phase == "beforeSave" ? .beforeSave : .afterCommit
        f.repository.failNativeSessionForTesting(fault)
        if operation == "U" { x.p.reconcile(); #expect(x.p.state == .blocked) }
        else { #expect(throws: M3NativeSessionError.injectedFailure) { try x.p.restAction(operation == "focus" ? .focusNow(token: token) : .extend(token: token, seconds: 60)) } }
        let frozen = try #require(f.owner.unacknowledgedCommand)
        if phase != "afterCommit" {
            try f.recordPreservation(before, bytes: bytes, name: "ask-rest-rollback-\(operation)-\(phase)", command: frozen)
            if phase == "beforeMutation" {
                let audit = try #require(try M3NativeReceiptAuthority.audit(before))
                let derived = try M3NativeReceiptAuthority.derive(frozen, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
                for child in derived.receipt.effects.children {
                    f.repository.failNativeSessionForTesting(.afterOwnedChild(child.operationID))
                    #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
                    #expect(f.owner.unacknowledgedCommand == frozen)
                    try f.recordPreservation(before, bytes: bytes, name: "ask-rest-owned-child-\(operation)-\(child.operationID)", command: frozen)
                }
            }
            #expect(try f.owner.retry().receipt?.operationID == frozen.operationID)
        } else {
            let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes()
            try h.at(f, operation == "U" ? 626 : 612)
            x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
            let lifeBefore = try x.life.freeze(includeFacts: true)
            let ack = try f.owner.retry()
            #expect(ack.receipt?.operationID == frozen.operationID && ack.proof == nil && f.owner.unacknowledgedCommand == nil)
            #expect(try x.life.freeze(includeFacts: true) == lifeBefore)
            try f.recordPreservation(committed, bytes: committedBytes, name: "ask-rest-ACK-\(operation)", command: frozen)
            try M3NativeWire.encode(lifeBefore).write(to: f.scope.directory.appending(path: "life-queued-\(operation).json"))
        }
        try readers(f, "atomic-\(operation)-\(phase)")
    }
    @Test("Final observation, ACK publication and handle return respect stop and the lifecycle lease", arguments: ["lifeFinal", "stopFinal", "stopACK", "stopHandle"])
    func fences(_ phase: String) throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let token = try controls(x).token, before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        var reads = 0
        if phase == "stopHandle" { x.scheduler.onSchedule = { _ in x.p.stop() } }
        else {
            f.owner.holdClockForTesting {
                reads += 1
                if reads == (phase == "stopACK" ? 2 : 1) {
                    if phase == "lifeFinal" { x.life.revokeForTesting() } else { x.p.stop() }
                }
                return f.clock.read()
            }
        }
        if phase == "stopHandle" { try x.p.restAction(.extend(token: token, seconds: 60)) }
        else { #expect(throws: (any Error).self) { try x.p.restAction(.extend(token: token, seconds: 60)) } }
        f.attachClock()
        #expect(x.p.state == (phase == "lifeFinal" ? .blocked : .stopped) && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        #expect(f.owner.unacknowledgedCommand == nil)
        if phase.hasSuffix("Final") { try f.recordPreservation(before, bytes: bytes, name: "ask-rest-fence-\(phase)") }
        else {
            let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
            #expect(a.context.progress(token.executionID)?.totalSeconds == 60)
            #expect(try M3NativeAskEpisode.claims(s).count == M3NativeAskEpisode.claims(before).count)
        }
        try readers(f, "fence-\(phase)")
    }
    @Test("Actual U or early exit cut clamps future reminders without using abandoned proposed U", arguments: [false, true])
    func reminderCut(_ early: Bool) throws {
        let f = try h.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 620),
            .init(kind: .focus, start: 620, end: 630), .init(kind: .focus, start: 636, end: 660)])
        defer { f.close() }; _ = try h.enroll(f)
        try h.at(f, 610); _ = try f.owner.reconcileAskEpisode(); let pending = try h.pending(f)
        try h.at(f, 611); _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        let scheduler = AutomaticScheduler(), p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile()
        for _ in 0..<3 { try p.restAction(.extend(token: #require(try p.askRestControls()).token, seconds: 300)) }
        if early { try h.at(f, 626); try p.restAction(.focusNow(token: #require(try p.askRestControls()).token)); try h.at(f, 631) }
        else { try h.at(f, 635) }
        p.reconcile()
        let snapshot = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let future = try #require(snapshot.plannedOccurrences.first { $0.startsAt == (try? SelectedDayPlanTime.instant(on: f.first, minute: 636, in: f.zone)) })
        let claim = try #require(try M3NativeAskEpisode.claims(snapshot).first { $0.occurrenceID == future.occurrenceID && $0.channel == .headsUp })
        let expected = try SelectedDayPlanTime.instant(on: f.first, minute: early ? 631 : 635, in: f.zone)
        let cut = try SelectedDayPlanTime.instant(on: f.first, minute: early ? 626 : 635, in: f.zone)
        #expect(claim.at == expected && audit.context.closureCut(for: future) == cut)
        #expect(try M3NativeAskEpisode.claims(snapshot).filter { $0.channel == .headsUp && $0.occurrenceID != future.occurrenceID }.isEmpty)
        try readers(f, "reminder-cut-\(early)")
    }
    @Test("Final clock crosses U with one consumable close and no lost timer")
    func finalU() throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let old = try controls(x); try x.p.restAction(.extend(token: old.token, seconds: 300))
        try h.at(f, 624, second: 59)
        var reads = 0
        f.owner.holdClockForTesting {
            reads += 1
            if reads == 1 { f.clock.now.addTimeInterval(1); f.clock.seconds += 1 }
            return f.clock.read()
        }
        x.p.reconcile(); f.attachClock()
        let u = try SelectedDayPlanTime.instant(on: f.first, minute: 625, in: f.zone)
        #expect(reads >= 1 && f.clock.now == u)
        let after = try f.repository.loadSnapshot(), actual = try #require(M3NativeAskEpisode.current(after))
        #expect(actual.kind == .focus && actual.startedAt == f.clock.now && x.p.state == .ready && x.scheduler.activeCount == 1)
        #expect(after.actualIntervals.first { $0.executionID == old.token.executionID }?.endedAt == f.clock.now)
        try readers(f, "final-U")
    }
    @Test("Final H closes exact terminal extension then fresh H+ reading cannot write")
    func finalH() throws {
        let f = try NativeSessionFixture(startMinute: 700, plan: false, workdayStart: 540, workdayEnd: 1440)
        defer { f.close() }
        let plans = f.planService()
        for day in [f.first, f.second] { _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 1395, note: "private terminal", startPolicyOverride: .askFirst),
            .init(id: UUID(), kind: .rest, startMinute: 1395, endMinute: 1435, note: "private terminal", startPolicyOverride: .askFirst)
        ], for: day, expectedRevision: 0, within: plans.workday(for: day)) }
        _ = try h.enroll(f)
        func at(_ minute: Int, second: Double = 0) throws {
            let instant = try SelectedDayPlanTime.instant(on: f.second, minute: minute, in: f.zone).addingTimeInterval(second)
            f.clock.seconds += instant.timeIntervalSince(f.clock.now); f.clock.now = instant
        }
        try at(1395); _ = try f.owner.reconcileAskEpisode()
        let pending = try h.pending(f); try at(1396); _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        let scheduler = AutomaticScheduler(), p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile(); try at(1434)
        let token = try #require(try p.askRestControls()).token; try p.restAction(.extend(token: token, seconds: 300))
        try at(1439, second: 59); var reads = 0
        f.owner.holdClockForTesting { reads += 1; if reads == 1 { f.clock.now.addTimeInterval(1); f.clock.seconds += 1 }; return f.clock.read() }
        p.reconcile(); f.attachClock()
        let terminal = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(terminal))
        #expect(f.clock.now == a.origin.coverage.endsAt && M3NativeAskEpisode.current(terminal) == nil && p.state == .needsCoverage && p.nextWake == nil && scheduler.activeCount == 0)
        #expect(terminal.actualIntervals.first { $0.executionID == token.executionID }?.endedAt == a.origin.coverage.endsAt)
        let bytes = try f.bytes(); f.clock.now.addTimeInterval(0.001); f.clock.seconds += 0.001
        #expect(throws: (any Error).self) { _ = try f.owner.askRestAction(.focusNow(token: token)) }
        try f.recordPreservation(terminal, bytes: bytes, name: "ask-rest-H-plus")
        try readers(f, "final-H")
    }
    /// R2-F2-C7 (L1, Ask branch): the terminal extension ends exactly at H.
    /// The Ask branch's reconcile at H closes it and exhausts coverage; the
    /// producer returns at once, before the final observation, which here
    /// would read H + 1 ms. Owner reads (diagnostic, evidence-c7):
    /// - `past-observe` (the branch where the publication is withheld):
    ///   1 publication (advances to H), 2 observation, 3 reconcile, 4 its
    ///   publish, 5 the final observation (H + 1 ms).
    /// - `exact-H`: `past-observe` with every later read at H (control).
    @Test("Terminal Ask-branch reconcile at H returns before a past-H observation", arguments: ["past-observe", "exact-H"])
    func finalHThenPastHObservation(_ sequence: String) throws {
        let f = try NativeSessionFixture(startMinute: 700, plan: false, workdayStart: 540, workdayEnd: 1440)
        defer { f.close() }
        let plans = f.planService()
        for day in [f.first, f.second] { _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 1395, note: "private terminal", startPolicyOverride: .askFirst),
            .init(id: UUID(), kind: .rest, startMinute: 1395, endMinute: 1435, note: "private terminal", startPolicyOverride: .askFirst)
        ], for: day, expectedRevision: 0, within: plans.workday(for: day)) }
        _ = try h.enroll(f)
        func at(_ minute: Int, second: Double = 0) throws {
            let instant = try SelectedDayPlanTime.instant(on: f.second, minute: minute, in: f.zone).addingTimeInterval(second)
            f.clock.seconds += instant.timeIntervalSince(f.clock.now); f.clock.now = instant
        }
        try at(1395); _ = try f.owner.reconcileAskEpisode()
        let pending = try h.pending(f); try at(1396); _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        let scheduler = AutomaticScheduler(), p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile(); try at(1434)
        let token = try #require(try p.askRestControls()).token; try p.restAction(.extend(token: token, seconds: 300))
        try at(1439, second: 59); var reads = 0
        let horizon = try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())).origin.coverage.endsAt
        let past = sequence == "past-observe" ? 5 : Int.max
        f.owner.holdClockForTesting {
            reads += 1
            if reads == 1 { f.clock.now.addTimeInterval(1); f.clock.seconds += 1 }
            if reads >= past {
                return .init(wallTime: f.clock.now.addingTimeInterval(0.001), continuousTime: .init(scopeID: f.clock.scope, seconds: f.clock.seconds + 0.001))
            }
            return f.clock.read()
        }
        p.reconcile(); f.attachClock()
        let terminal = try f.repository.loadSnapshot()
        #expect(f.clock.now == horizon && M3NativeAskEpisode.current(terminal) == nil, "\(sequence): extension not closed at H")
        #expect(terminal.actualIntervals.first { $0.executionID == token.executionID }?.endedAt == horizon, "\(sequence): extension end")
        #expect(p.state == .needsCoverage && p.nextWake == nil && scheduler.activeCount == 0, "\(sequence): producer \(p.state)")
        #expect(f.owner.unacknowledgedCommand == nil, "\(sequence): frozen command")
        #expect(throws: M3NativeSessionError.unsupportedMutation, "\(sequence): retry found a packet") { _ = try f.owner.retry() }
        if past < Int.max { #expect(reads == past - 1, "\(sequence): observed again after a terminal publication (\(reads) owner reads)") }
    }
    /// R2-F2-C7 (L1, Ask branch, current publication): the producer has its
    /// own clock. The owner's publication read (and so the proof's captured
    /// clock) stays at 23:59:59, so the publication is current; the
    /// producer's `now` is H, the terminal extension's end, so the branch with
    /// a current publication reconciles at once. Owner reads: 1 publication
    /// (23:59:59), 2 reconcile (H), 3 its publish (H), then the final
    /// observation (H + 1 ms under `split-past`, H under `split-exactH`).
    /// The withheld branch observes before it reconciles, so it cannot finish
    /// in 3 owner reads.
    @Test("Terminal Ask-branch reconcile with a current publication returns before a past-H observation", arguments: ["split-past", "split-exactH"])
    func finalHCurrentPublicationThenPastHObservation(_ sequence: String) throws {
        let f = try NativeSessionFixture(startMinute: 700, plan: false, workdayStart: 540, workdayEnd: 1440)
        defer { f.close() }
        let plans = f.planService()
        for day in [f.first, f.second] { _ = try plans.save(blocks: [
            .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 1395, note: "private terminal", startPolicyOverride: .askFirst),
            .init(id: UUID(), kind: .rest, startMinute: 1395, endMinute: 1435, note: "private terminal", startPolicyOverride: .askFirst)
        ], for: day, expectedRevision: 0, within: plans.workday(for: day)) }
        _ = try h.enroll(f)
        func at(_ minute: Int, second: Double = 0) throws {
            let instant = try SelectedDayPlanTime.instant(on: f.second, minute: minute, in: f.zone).addingTimeInterval(second)
            f.clock.seconds += instant.timeIntervalSince(f.clock.now); f.clock.now = instant
        }
        try at(1395); _ = try f.owner.reconcileAskEpisode()
        let pending = try h.pending(f); try at(1396); _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(pending)))
        var producerNow: ClockReading?
        let scheduler = AutomaticScheduler(), p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { producerNow ?? f.clock.read() }, scheduler: scheduler) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; p.reconcile(); try at(1434)
        let token = try #require(try p.askRestControls()).token; try p.restAction(.extend(token: token, seconds: 300))
        try at(1439, second: 59)
        let horizon = try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())).origin.coverage.endsAt
        let atH = ClockReading(wallTime: horizon, continuousTime: .init(scopeID: f.clock.scope, seconds: f.clock.seconds + 1))
        let pastH = ClockReading(wallTime: horizon.addingTimeInterval(0.001), continuousTime: .init(scopeID: f.clock.scope, seconds: f.clock.seconds + 1.001))
        var reads = 0
        f.owner.holdClockForTesting {
            reads += 1
            if reads == 1 { producerNow = atH; return f.clock.read() }
            return reads <= 3 || sequence == "split-exactH" ? atH : pastH
        }
        p.reconcile(); f.attachClock(); producerNow = nil
        let terminal = try f.repository.loadSnapshot()
        #expect(M3NativeAskEpisode.current(terminal) == nil, "\(sequence): extension still open")
        #expect(terminal.actualIntervals.first { $0.executionID == token.executionID }?.endedAt == horizon, "\(sequence): extension not closed at H")
        #expect(p.state == .needsCoverage && p.nextWake == nil && scheduler.activeCount == 0, "\(sequence): producer \(p.state)")
        #expect(f.owner.unacknowledgedCommand == nil, "\(sequence): frozen command")
        #expect(throws: M3NativeSessionError.unsupportedMutation, "\(sequence): retry found a packet") { _ = try f.owner.retry() }
        // split-past: exactly the publication, the reconcile and its publish.
        // split-exactH (control): the same branch; a final observation at H
        // is still admitted, so 3 or 4 reads.
        if sequence == "split-past" { #expect(reads == 3, "\(sequence): observed again after a terminal publication (\(reads) owner reads)") }
        else { #expect(reads == 3 || reads == 4, "\(sequence): not the current-publication branch (\(reads) owner reads)") }
    }
    @Test("Away before, at and after U closes truthfully and retires all old execution eligibility", arguments: ["before", "at", "after"])
    func away(_ position: String) throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let old = try controls(x); try x.p.restAction(.extend(token: old.token, seconds: 300))
        let u = try controls(x).numbers.effectiveEndAt
        let instant = u.addingTimeInterval(position == "before" ? -1 : position == "after" ? 1 : 0)
        f.clock.seconds += instant.timeIntervalSince(f.clock.now); f.clock.now = instant
        x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()); x.p.sourceDidChange()
        let after = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(after))
        #expect(after.actualIntervals.first { $0.executionID == old.token.executionID }?.endedAt == min(u, instant))
        #expect(audit.context.active(after) == nil && x.p.state == .noninteractive && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        #expect(try audit.restNumbers(for: old.token.executionID)?.totalSeconds == 300)
        #expect((try? x.p.askRestControls()) == nil)
        #expect(try M3NativeAskEpisode.claims(after).filter { $0.channel == .started }.isEmpty)
        try readers(f, "away-\(position)")
    }
    @Test("Awaiting Focus/Idle Pending and non-Rest cannot supply Rest controls or consent", arguments: [false, true])
    func pendingFence(_ idle: Bool) throws {
        let f = try h.fixture(idle ? [.init(kind: .focus, start: 610, end: 630)] : [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630)])
        defer { f.close() }; _ = try h.enroll(f); try h.at(f, 610); _ = try f.owner.reconcileAskEpisode()
        let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: AutomaticScheduler()) { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        defer { p.stop() }; #expect(try p.askRestControls() == nil)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), actual = try #require(M3NativeAskEpisode.current(before))
        let token = M3NativeAskRestToken(executionID: actual.executionID, openingOperationID: try #require(M3NativeReceiptAuthority.openingOwner(actual.executionID, in: before)), expectedPreviousExtensionEventID: nil)
        #expect(throws: (any Error).self) { try p.restAction(.focusNow(token: token)) }
        try f.recordPreservation(before, bytes: bytes, name: "ask-rest-pending-fence-\(idle)", command: f.owner.unacknowledgedCommand)
        try readers(f, "pending-fence-\(idle)")
    }
    @Test("Strict readers reject forged extension/temporary facts while preserving committed originals", arguments: ["event", "opening", "profile", "child"])
    func forged(_ mutation: String) throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        try x.p.restAction(.extend(token: controls(x).token, seconds: 300))
        if mutation == "opening" { try x.p.restAction(.focusNow(token: controls(x).token)) }
        let valid = try f.repository.loadSnapshot(), bytes = try f.bytes()
        var events = valid.actionEvents, receipts = valid.actionReceipts
        if mutation == "event" {
            let i = try #require(events.firstIndex { $0.kind == M3NativeRestExtension.eventKind }), e = events[i]
            var json = try #require(try JSONSerialization.jsonObject(with: e.payload!) as? [String: Any]); json["previousTotalSeconds"] = 900
            events[i] = .init(eventID: e.eventID, idempotencyKey: e.idempotencyKey, occurredAt: e.occurredAt, kind: e.kind, payload: try JSONSerialization.data(withJSONObject: json, options: .sortedKeys))
        } else {
            let a = try #require(try M3NativeReceiptAuthority.audit(valid)), i = try #require(receipts.firstIndex { $0.operationID == a.latest.command.operationID }), r = receipts[i]
            var json = try #require(try JSONSerialization.jsonObject(with: r.resultData) as? [String: Any]), effects = json["effects"] as! [String: Any]
            var ask = effects["askEpisode"] as! [String: Any]
            if mutation == "profile" { ask["profile"] = M3NativeAutomaticEpisode.profile }
            else if mutation == "opening" { var openings = ask["openings"] as! [[String: Any]]; openings[0]["temporaryEnd"] = 1; ask["openings"] = openings }
            else { effects["revisionOwners"] = [UUID().uuidString] }
            effects["askEpisode"] = ask; json["effects"] = effects
            receipts[i] = .init(operationID: r.operationID, requestData: r.requestData, resultData: try JSONSerialization.data(withJSONObject: json, options: .sortedKeys))
        }
        let invalid = M3NativeReceiptAuthority.changing(valid, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(invalid) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(invalid) }
        if case .blocked = M3NativeRecoveryReader.advice(for: invalid, at: f.clock.read()) {} else { Issue.record("forgery admitted") }
        #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: invalid, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(valid)) }
        try f.record(invalid, name: "ask-rest-forged-" + mutation)
        try f.recordPreservation(valid, bytes: bytes, name: "ask-rest-forged-original-" + mutation)
        try readers(f, "forged-original-" + mutation)
    }
}
private final class AskRestSaveCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
#endif
