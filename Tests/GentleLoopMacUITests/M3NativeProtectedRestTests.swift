#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native Protected Rest", .serialized) @MainActor
struct M3NativeProtectedRestTests {
    let helpers = M3NativeAskEpisodeTests()
    func fixture(_ mode: M3NativeProtectedMode = .automatic, start: Int = 600,
                 blocks: [M3NativeAskEpisodeTests.Block]? = nil) throws -> NativeSessionFixture {
        let f = try helpers.fixture(blocks ?? [.init(kind: .focus, start: 540, end: 610, policy: mode == .automatic ? .automatic : .askFirst),
            .init(kind: .rest, start: 610, end: 630, policy: mode == .automatic ? .automatic : .askFirst),
            .init(kind: .focus, start: 640, end: 660, policy: mode == .automatic ? .automatic : .askFirst)], start: start)
        let store = M3GentleLoopConfigurationStore(repository: f.repository)
        var configuration = try #require(try store.load())
        configuration.protectedApplications = [.init(bundleIdentifier: "COM.Example.Protected", displayName: "Private fixture")]
        try store.replaceForReset(configuration)
        return f
    }
    func enroll(_ f: NativeSessionFixture, mode: M3NativeProtectedMode = .automatic,
                bundle: String? = "com.example.protected") throws -> (M3NativeLifecycleSource, M3NativeFrontmostSource) {
        print("PROTECTED_STAGE begin")
        let origin = try f.owner.beginProtectedForTesting(mode: mode)
        #expect(origin.proof == nil)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: bundle) }
        let lifecycle = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        print("PROTECTED_STAGE lifecycle")
        let baseline = try f.owner.receiveLifecycle()
        #expect(baseline.proof == nil)
        let source = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: bundle)
        print("PROTECTED_STAGE frontmost")
        let publication = try f.owner.receiveProtectionSources()
        #expect((publication.proof != nil) == (bundle != nil))
        return (lifecycle, source)
    }
    func readers(_ f: NativeSessionFixture, _ name: String) throws { try helpers.readers(f, name: "protected-" + name) }
    @Test("Protected Auto keeps Focus at T and opens after qualified continuous five seconds")
    func automaticClear() throws {
        let f = try fixture(); defer { f.close() }
        let (_, source) = try enroll(f)
        let old = try f.repository.loadSnapshot().runtime!.activeExecutionID
        try helpers.at(f, 610)
        print("PROTECTED_STAGE delay")
        let delayed = try f.owner.reconcileProtectedRest()
        #expect(delayed.snapshot.runtime?.activeExecutionID == old)
        #expect(try M3NativeReceiptAuthority.audit(delayed.snapshot)?.context.protection?.episode != nil)
        #expect(try M3PendingPayload.current(in: delayed.snapshot.actionEvents) == nil)
        try helpers.at(f, 611)
        source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 611, second: 4.999)
        _ = try f.owner.reconcileProtectedRest()
        #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == old)
        try helpers.at(f, 611, second: 5)
        let started = try f.owner.reconcileProtectedRest()
        #expect(started.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
        #expect(try M3NativeProtectedRest.outcomes(started.snapshot.actionEvents).map { $0.1.protected?.kind } == [.started])
        #expect(started.proof != nil)
        try readers(f, "automatic-clear")
    }
    @Test("Ordinary nonempty origin and cold Rest refuse without changing bytes")
    func refusedOrigins() throws {
        let f = try fixture(); defer { f.close() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: (any Error).self) { _ = try f.owner.beginOrRecover() }
        try f.recordPreservation(before, bytes: bytes, name: "protected-ordinary-origin", command: f.owner.unacknowledgedCommand)
        let cold = try fixture(start: 611); defer { cold.close() }
        let original = try cold.repository.loadSnapshot(), originalBytes = try cold.bytes()
        #expect(throws: (any Error).self) { _ = try cold.owner.beginProtectedForTesting(mode: .automatic) }
        try cold.recordPreservation(original, bytes: originalBytes, name: "protected-cold-rest", command: cold.owner.unacknowledgedCommand)
    }
    @Test("Ask restoration uses genuine Pending and reblock resets this cycle", arguments: ["clear", "reblock", "restNow", "skip", "skipThenRestNow"])
    func ask(_ action: String) throws {
        let f = try fixture(.ask); defer { f.close() }; let (_, source) = try enroll(f, mode: .ask)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 611, second: 5); let offer = try f.owner.reconcileProtectedRest()
        let p = try helpers.pending(f)
        #expect(p.status == .awaitingDecision && p.askFirst?.initialBoundary == f.clock.now)
        #expect(try M3NativeAskEpisode.claims(offer.snapshot).last?.channel == .card)
        if action == "reblock" {
            try helpers.at(f, 612); source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
            let blocked = try f.owner.receiveProtectionSources()
            #expect(try M3NativeReceiptAuthority.audit(blocked.snapshot)?.context.protection?.episode?.restored == false)
            #expect(try helpers.pending(f).generationID == p.generationID)
            #expect(try helpers.pending(f).askFirst?.promptState != .visible)
            try helpers.at(f, 640); _ = try f.owner.reconcileProtectedRest()
            #expect(try M3AskFirstOutcomeEvent.all(in: f.repository.loadSnapshot().actionEvents).isEmpty)
            #expect(try M3ProtectedRestOutcomeEvent.all(in: f.repository.loadSnapshot().actionEvents).last?.1.kind == .suppressedByProtectedApp)
        } else if action == "restNow" || action.hasPrefix("skip") {
            try helpers.at(f, 612)
            _ = try f.owner.applyPendingAction(action.hasPrefix("skip") ? .skip(M3NativePendingToken(p)) : .restNow(M3NativePendingToken(p)))
            if action == "skipThenRestNow" {
                try helpers.at(f, 612, second: 1)
                _ = try f.owner.applyPendingAction(.restNow(M3NativePendingToken(try helpers.pending(f))))
                #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.kind == .rest)
            }
            #expect(try M3AskFirstOutcomeEvent.all(in: f.repository.loadSnapshot().actionEvents).count == 1)
        } else {
            try helpers.at(f, 640); _ = try f.owner.reconcileProtectedRest()
            #expect(try M3AskFirstOutcomeEvent.all(in: f.repository.loadSnapshot().actionEvents).last?.1.kind == .missedNoResponse)
        }
        try readers(f, "ask-" + action)
    }
    @Test("180 second eligibility and irreversible lock", arguments: [179.999, 180.0, 180.001])
    func threshold(_ remaining: Double) throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 626, second: 60 - remaining + 180 - 5)
        source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        _ = try f.owner.receiveProtectionSources()
        f.clock.now = f.clock.now.addingTimeInterval(5); f.clock.seconds += 5
        let result = try f.owner.reconcileProtectedRest()
        #expect((result.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest) == (remaining >= 180))
        try readers(f, "threshold-\(remaining)")
    }
    @Test("Adjacent B and C retain one Focus with independent suppression", arguments: ["protected", "neutral", "clear"])
    func adjacent(_ mode: String) throws {
        let f = try fixture(blocks: [.init(kind: .focus, start: 540, end: 610, policy: .automatic),
            .init(kind: .rest, start: 610, end: 630, policy: .automatic), .init(kind: .rest, start: 630, end: 650, policy: .automatic),
            .init(kind: .focus, start: 650, end: 670, policy: .automatic)])
        defer { f.close() }; let (_, source) = try enroll(f)
        let old = try f.repository.loadSnapshot().runtime!.activeExecutionID
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 628); _ = try f.owner.reconcileProtectedRest()
        if mode != "protected" {
            source.emitForTesting(bundleIdentifier: mode == "neutral" ? "com.gentleloop.mac" : "com.example.other", reading: f.clock.read())
            _ = try f.owner.receiveProtectionSources()
            if mode == "clear" { f.clock.now = f.clock.now.addingTimeInterval(5); f.clock.seconds += 5; _ = try f.owner.reconcileProtectedRest() }
        }
        try helpers.at(f, 630); let result = try f.owner.reconcileProtectedRest()
        #expect(try M3ProtectedRestOutcomeEvent.all(in: result.snapshot.actionEvents).filter { $0.1.kind == .suppressedByProtectedApp }.count == 1)
        if mode == "clear" { #expect(result.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest) }
        else { #expect(result.snapshot.runtime?.activeExecutionID == old) }
        try readers(f, "adjacent-" + mode)
    }
    @Test("Late T never manufactures an earlier protection witness")
    func late() throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f, bundle: "com.example.other")
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
        let result = try f.owner.receiveProtectionSources()
        let actual = try #require(result.snapshot.actualIntervals.first { $0.endedAt == nil })
        #expect(actual.kind == .idle && actual.startedAt == f.clock.now)
        #expect(result.snapshot.actualIntervals.filter { $0.kind == .focus }.last?.endedAt == (try SelectedDayPlanTime.instant(on: f.first, minute: 610, in: f.zone)))
        try readers(f, "late-T")
    }
    @Test("Second baseline cannot cross T and frozen failure preserves bytes")
    func staging() throws {
        let f = try fixture(); defer { f.close() }; _ = try f.owner.beginProtectedForTesting(mode: .automatic)
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        _ = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: "com.example.protected")
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        try helpers.at(f, 610)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.receiveProtectionSources() }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == command)
        try f.recordPreservation(before, bytes: bytes, name: "protected-staging-T", command: command)
    }
    @Test("Reopen in current Rest is source-wait Idle and old run supplies no clear credit")
    func reopen() throws {
        let f = try fixture(); defer { f.close() }; _ = try enroll(f)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try f.reopen(); try helpers.at(f, 611)
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        let wait = try f.owner.receiveLifecycle()
        #expect(wait.proof == nil && wait.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        #expect(wait.receipt?.effects.protectedRest?.state.episode == nil)
        let source = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: "com.example.other")
        _ = try f.owner.receiveProtectionSources()
        #expect(try f.repository.loadSnapshot().actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        f.clock.now = f.clock.now.addingTimeInterval(5); f.clock.seconds += 5; _ = source
        let started = try f.owner.reconcileProtectedRest()
        #expect(started.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
        try readers(f, "reopen-wait")
    }

    @Test("Private producer retains one wake and dispatches delayed/card/started only once", arguments: [M3NativeProtectedMode.automatic, .ask])
    func producer(_ mode: M3NativeProtectedMode) throws {
        let f = try fixture(mode); defer { f.close() }; let (_, source) = try enroll(f, mode: mode)
        let scheduler = AutomaticScheduler(); var calls: [M3NativeDeliveryChannel] = []
        let recorder: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = { claim in
            calls.append(claim.channel); return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
        }
        let producer = try mode == .automatic
            ? M3NativeAskProducer.makeAutomaticForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
            : M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
        defer { producer.stop() }; producer.reconcile()
        #expect(producer.state == .ready && scheduler.activeCount == 1)
        try helpers.at(f, 609, second: 56)
        if mode == .automatic { #expect(try producer.countdownValue() == nil) }
        try helpers.at(f, 610); producer.reconcile()
        #expect(calls.filter { $0 == .delayed }.count == 1 && scheduler.activeCount == 1)
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); producer.sourceDidChange()
        #expect(producer.nextWake?.at == f.clock.now.addingTimeInterval(5) && scheduler.activeCount == 1)
        f.clock.now = f.clock.now.addingTimeInterval(5); f.clock.seconds += 5; producer.reconcile()
        #expect(producer.state == .ready && calls.filter { $0 == (mode == .automatic ? .started : .card) }.count == 1)
        producer.reconcile()
        #expect(calls.filter { $0 == (mode == .automatic ? .started : .card) }.count == 1)
        try readers(f, "producer-" + mode.rawValue)
    }
    @Test("Away and frontmost barriers never credit noninteractive clear", arguments: ["away", "neutral", "unavailable", "compact"])
    func sourceBarriers(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let (life, source) = try enroll(f)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 611, second: 2)
        if mode == "away" {
            life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
            source.emitForTesting(bundleIdentifier: "com.example.other2", reading: f.clock.read())
            let away = try f.owner.receiveProtectionSources(); #expect(away.proof == nil)
            try helpers.at(f, 612); life.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read())
            _ = try f.owner.receiveProtectionSources(); _ = try f.owner.receiveProtectionSources()
            #expect(try f.repository.loadSnapshot().actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        } else if mode == "compact" {
            source.emitForTesting(bundleIdentifier: "com.example.other2", reading: f.clock.read())
            f.clock.now = f.clock.now.addingTimeInterval(1); f.clock.seconds += 1
            source.emitForTesting(bundleIdentifier: "com.example.other3", reading: f.clock.read())
            #expect(source.queuedFactsForTesting.count == 1 && source.queuedFactsForTesting[0].sequence > source.queuedFactsForTesting[0].firstSequence)
            _ = try f.owner.receiveProtectionSources()
        } else {
            source.emitForTesting(bundleIdentifier: mode == "neutral" ? "com.gentleloop.mac" : nil, reading: f.clock.read())
            _ = try f.owner.receiveProtectionSources()
            try helpers.at(f, 612); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        }
        let current = try f.repository.loadSnapshot().runtime!.activeExecutionID
        f.clock.now = f.clock.now.addingTimeInterval(mode == "compact" ? 1.999 : 4.999); f.clock.seconds += mode == "compact" ? 1.999 : 4.999
        _ = try f.owner.reconcileProtectedRest()
        #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == current)
        f.clock.now = f.clock.now.addingTimeInterval(0.001); f.clock.seconds += 0.001
        let started = try f.owner.reconcileProtectedRest()
        #expect(started.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
        try readers(f, "barrier-" + mode)
    }
    @Test("All protected children roll back and durable lost ACK drains only its prefix", arguments: ["rollback", "lostACK"])
    func faults(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        try helpers.at(f, 610); let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let audit = try #require(try M3NativeReceiptAuthority.audit(before))
        f.repository.failNativeSessionForTesting(mode == "rollback" ? .beforeMutation : .afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileProtectedRest() }
        let command = try #require(f.owner.unacknowledgedCommand)
        let derived = try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
        if mode == "rollback" {
            try f.recordPreservation(before, bytes: bytes, name: "protected-rollback-first", command: command)
            for child in derived.receipt.effects.children {
                f.repository.failNativeSessionForTesting(.afterOwnedChild(child.operationID))
                #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
                #expect(f.owner.unacknowledgedCommand == command)
                try f.recordPreservation(before, bytes: bytes, name: "protected-rollback-" + child.operationID.uuidString, command: command)
            }
            f.repository.failNativeSessionForTesting(.beforeSave)
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
            try f.recordPreservation(before, bytes: bytes, name: "protected-rollback-save", command: command)
            #expect(try f.owner.retry().receipt == derived.receipt)
        } else {
            let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes()
            source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
            #expect(try f.owner.retry().receipt == derived.receipt)
            #expect(source.queuedFactsForTesting.count == 1)
            try f.recordPreservation(committed, bytes: committedBytes, name: "protected-lost-ACK", command: command)
            _ = try f.owner.receiveProtectionSources()
        }
        #expect(f.owner.unacknowledgedCommand == nil)
        for claim in try M3NativeAskEpisode.claims(f.repository.loadSnapshot()) { #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("retry redispatch") }) }
        try readers(f, "fault-" + mode)
    }

    @Test("U-only wake closes old Rest exactly then applies the protected current target", arguments: [true, false])
    func extensionIntersection(_ protected: Bool) throws {
        let f = try fixture(blocks: [.init(kind: .focus, start: 540, end: 610, policy: .automatic),
            .init(kind: .rest, start: 610, end: 620, policy: .automatic), .init(kind: .focus, start: 620, end: 623, policy: .automatic),
            .init(kind: .rest, start: 623, end: 640, policy: .automatic)])
        defer { f.close() }; let (_, source) = try enroll(f, bundle: "com.example.other")
        let scheduler = AutomaticScheduler(); var calls: [M3NativeDeliveryChannel] = []
        let producer = try M3NativeAutomaticTests().producer(f, scheduler: scheduler) { claim in
            calls.append(claim.channel); return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
        }
        defer { producer.stop() }; producer.reconcile(); try helpers.at(f, 610); producer.reconcile()
        let original = try #require(M3NativeAskEpisode.current(try f.repository.loadSnapshot()))
        try producer.extendRest(by: 300)
        let end = try #require(try producer.restControls()?.numbers.effectiveEndAt)
        #expect(producer.nextWake?.at == end)
        try helpers.at(f, 623)
        source.emitForTesting(bundleIdentifier: protected ? "com.example.protected" : "com.example.other2", reading: f.clock.read())
        producer.sourceDidChange()
        let covered = try f.repository.loadSnapshot()
        #expect(try M3NativeReceiptAuthority.audit(covered)?.context.protection?.episode == nil)
        #expect(try M3PendingPayload.current(in: covered.actionEvents) == nil && producer.nextWake?.at == end)
        let count = calls.count
        try helpers.at(f, 625); producer.reconcile()
        let result = try f.repository.loadSnapshot(), current = try #require(M3NativeAskEpisode.current(result))
        #expect(producer.state == .ready && current.executionID != original.executionID)
        #expect(current.kind == (protected ? .idle : .rest))
        #expect(result.actualIntervals.first { $0.executionID == original.executionID }?.endedAt == end)
        #expect(calls.count == count + 1 && calls.last == (protected ? .delayed : .started))
        try readers(f, "U-\(protected)")
    }
    @Test("Idle plus delay has no same-root fake point; later same-instant Rest Now uses genuine prior point")
    func instantOverride() throws {
        let f = try fixture(); defer { f.close() }; _ = try enroll(f)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest(); try f.reopen(); try helpers.at(f, 611)
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
        _ = try f.owner.receiveLifecycle(); _ = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: "com.example.protected")
        print("PROTECTED_STAGE instant-delay")
        let delayed = try f.owner.receiveProtectionSources()
        #expect(delayed.receipt?.effects.retiredPoints.isEmpty == true)
        let token = try #require(try f.owner.protectedRestToken())
        print("PROTECTED_STAGE instant-start")
        let result = try f.owner.protectedRestNow(token)
        #expect(result.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
        #expect(result.receipt?.effects.retiredPoints.count == 1)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: (any Error).self) { _ = try f.owner.protectedRestNow(token) }
        try f.recordPreservation(before, bytes: bytes, name: "protected-stale-override")
        try readers(f, "instant-override")
    }
    @Test("Final reads reserve owner and fence frontmost, life and producer stop", arguments: ["frontmost", "life", "stop", "nested"])
    func finalFence(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let (life, source) = try enroll(f)
        let producer = try M3NativeAutomaticTests().producer(f); defer { producer.stop() }; producer.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), once = NativeProtectedOnce()
        f.owner.holdClockForTesting {
            if !once.used {
                once.used = true
                switch mode {
                case "frontmost": source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
                case "life": life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
                case "stop": producer.stop()
                default: #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.reconcileProtectedRest() }
                }
            }
            return f.clock.read()
        }
        if mode == "nested" { #expect(try producer.countdownValue() == nil) }
        else { #expect(throws: (any Error).self) { _ = try producer.countdownValue() } }
        f.attachClock(); try f.recordPreservation(before, bytes: bytes, name: "protected-final-" + mode)
    }
    @Test("Canonical native values reject bare and forged packets across every strict reader", arguments: ["state", "outcome", "span", "bare", "winner"])
    func forged(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 611, second: 5); _ = try f.owner.reconcileProtectedRest()
        let snapshot = try f.repository.loadSnapshot()
        var events = snapshot.actionEvents
        let target = try #require(events.firstIndex { $0.kind == (mode == "outcome" || mode == "winner" ? M3NativeProtectedRest.outcomeKind : M3NativeProtectedRest.stateKind) })
        let event = events[target]
        if mode == "bare" {
            events = [.init(eventID: event.eventID, idempotencyKey: event.idempotencyKey, occurredAt: event.occurredAt,
                kind: M3NativeProtectedRest.stateKind, payload: Data("m3-native-protected-rest-state".utf8))]
        } else if mode == "winner" {
            var packet = try #require(try JSONSerialization.jsonObject(with: event.payload!) as? [String: Any])
            var episode = try #require(packet["episode"] as? [String: Any])
            var outcome = try #require(packet["protected"] as? [String: Any])
            let generation = UUID().uuidString; episode["generationID"] = generation; outcome["generationID"] = generation
            packet["episode"] = episode; packet["protected"] = outcome
            let id = UUID()
            let duplicate = try M3NativeWire.decode(M3NativeProtectedOutcome.self,
                JSONSerialization.data(withJSONObject: packet, options: [.sortedKeys]))
            events.append(.init(eventID: id, idempotencyKey: id, occurredAt: event.occurredAt, kind: event.kind,
                payload: try M3NativeWire.encode(duplicate)))
            #expect(try M3NativeProtectedRest.outcomes(events).count == 2)
            let split = M3NativeReceiptAuthority.changing(snapshot, events: events)
            #expect(throws: (any Error).self) { try M3NativeProtectedRest.requireWinners(split) }
        } else {
            let payload = try #require(event.payload)
            let object = try JSONSerialization.jsonObject(with: payload)
            var packet = try #require(object as? [String: Any])
            packet[mode == "span" ? "requestDigest" : "parentOperationID"] = mode == "span" ? "forged-gap" : UUID().uuidString
            events[target] = .init(eventID: event.eventID, idempotencyKey: event.idempotencyKey, occurredAt: event.occurredAt,
                kind: event.kind, payload: try JSONSerialization.data(withJSONObject: packet, options: [.sortedKeys]))
        }
        let bad = M3NativeReceiptAuthority.changing(snapshot, events: events, receipts: mode == "bare" ? [] : snapshot.actionReceipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: f.clock.read()) {} else { Issue.record("forged protected packet accepted") }
        try f.record(bad, name: "protected-bad-" + mode)
    }

    @Test("Clear opening/Pending/claim batch has one save and every child rolls back", arguments: [M3NativeProtectedMode.automatic, .ask])
    func clearRollback(_ mode: M3NativeProtectedMode) throws {
        let f = try fixture(mode); defer { f.close() }; let (_, source) = try enroll(f, mode: mode)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 611, second: 5)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), audit = try #require(try M3NativeReceiptAuthority.audit(before))
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileProtectedRest() }
        let command = try #require(f.owner.unacknowledgedCommand)
        let derived = try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
        try f.recordPreservation(before, bytes: bytes, name: "protected-clear-" + mode.rawValue + "-first", command: command)
        for child in derived.receipt.effects.children {
            f.repository.failNativeSessionForTesting(.afterOwnedChild(child.operationID))
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
            #expect(f.owner.unacknowledgedCommand == command)
            try f.recordPreservation(before, bytes: bytes, name: "protected-clear-" + mode.rawValue + "-" + child.operationID.uuidString, command: command)
        }
        f.repository.failNativeSessionForTesting(.beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
        try f.recordPreservation(before, bytes: bytes, name: "protected-clear-" + mode.rawValue + "-save", command: command)
        let counter = NativeProtectedSaveCount(), url = f.repository.storeURL
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in
            guard let context = note.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }
            counter.increment()
        }
        #expect(try f.owner.retry().receipt == derived.receipt)
        NotificationCenter.default.removeObserver(observer); #expect(counter.value == 1)
        try readers(f, "clear-rollback-" + mode.rawValue)
    }
    @Test("No-Actual bootstrap waits for both sources and Workday Rest uses shared gate")
    func nilActual() throws {
        let f = try fixture(start: 500, blocks: [.init(kind: .rest, start: 540, end: 570, policy: .automatic)])
        defer { f.close() }; _ = try enroll(f)
        #expect(try f.repository.loadSnapshot().runtime?.activeExecutionID == nil)
        try helpers.at(f, 540); let publication = try f.owner.advanceAutomaticBoundary()
        #expect(publication.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        #expect(publication.receipt?.effects.retiredPoints.isEmpty == true)
        #expect(publication.receipt?.effects.protectedRest?.state.episode != nil)
        try readers(f, "nil-actual-workday")
    }
    @Test("Unavailable baseline withholds permission; same-other changes create no activity history")
    func unknownAndPrivacy() throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f, bundle: nil)
        #expect(throws: (any Error).self) { _ = try f.owner.currentPublication() }
        source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        source.emitForTesting(bundleIdentifier: "com.example.other2", reading: f.clock.read())
        #expect(source.queuedFactsForTesting.isEmpty)
        _ = try f.owner.receiveProtectionSources()
        try f.recordPreservation(before, bytes: bytes, name: "protected-same-other-no-history")
        #expect(try f.owner.currentPublication().proof != nil)
        var configuration = try #require(try M3GentleLoopConfigurationStore(repository: f.repository).load())
        configuration.protectedApplications = []
        #expect(throws: (any Error).self) { try M3GentleLoopConfigurationStore(repository: f.repository).replaceForReset(configuration) }
        try f.recordPreservation(before, bytes: bytes, name: "protected-list-immutable")
        try readers(f, "unknown-privacy")
    }
    @Test("Compact range and concealed category barrier cannot acquire replay or live admission", arguments: ["gap", "protected", "neutral", "unavailable"])
    func compactForgeries(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        try helpers.at(f, 611); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 611, second: 1); source.emitForTesting(bundleIdentifier: "com.example.other2", reading: f.clock.read())
        try helpers.at(f, 611, second: 2); source.emitForTesting(bundleIdentifier: "com.example.other3", reading: f.clock.read())
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.receiveProtectionSources() }
        let command = try #require(f.owner.unacknowledgedCommand), request = try #require(command.frontmostRequest)
        let snapshot = try f.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        var packet = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(request)) as? [String: Any])
        var facts = try #require(packet["facts"] as? [[String: Any]])
        if mode == "gap" { facts[0]["firstSequence"] = request.facts[0].firstSequence + 1 }
        else if mode == "protected" { facts[0]["firstBundleID"] = "com.example.protected" }
        else if mode == "neutral" { facts[0]["firstBundleID"] = "com.gentleloop.mac" }
        else { facts[0].removeValue(forKey: "firstBundleID") }
        packet["facts"] = facts
        let forged = try M3NativeWire.decode(M3NativeFrontmostRequest.self, JSONSerialization.data(withJSONObject: packet, options: [.sortedKeys]))
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try M3NativeProtectedRest.source(forged, command: command,
            enrollment: audit.origin.protectedEnrollment!, prior: audit.context.protection?.source, sessionID: audit.latest.marker.sessionID) }
        var commandObject = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(command)) as? [String: Any])
        commandObject["frontmostRequest"] = packet
        let forgedCommand = try M3NativeWire.decode(M3NativeSessionCommand.self, JSONSerialization.data(withJSONObject: commandObject, options: [.sortedKeys]))
        let binding = try f.admission.bindNativeSession(repository: f.repository)
        #expect(throws: M3NativeSessionError.invalidAuthority) {
            try source.admission(for: forged).require(command: forgedCommand, repository: f.repository, binding: binding)
        }
        #expect(f.owner.unacknowledgedCommand == command)
        #expect(try f.owner.retry().receipt != nil)
        try readers(f, "compact-forgery-" + mode)
    }

    @Test("A crossed mixed policy refuses before closure and keeps the original frozen command", arguments: [M3NativeProtectedMode.automatic, .ask])
    func mixedPrefix(_ mode: M3NativeProtectedMode) throws {
        let f = try fixture(mode, blocks: [.init(kind: .focus, start: 540, end: 610, policy: mode == .automatic ? .automatic : .askFirst),
            .init(kind: .rest, start: 610, end: 630, policy: mode == .automatic ? .askFirst : .automatic)])
        defer { f.close() }; _ = try enroll(f, mode: mode)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(); try helpers.at(f, 611)
        #expect(throws: (any Error).self) { _ = try f.owner.reconcileProtectedRest() }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(throws: (any Error).self) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == command)
        try f.recordPreservation(before, bytes: bytes, name: "protected-mixed-" + mode.rawValue, command: command)
    }
    @Test("Revocation preserves durable ACK recognition and uncommitted immutable refusal", arguments: [false, true])
    func ackRevocation(_ committed: Bool) throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        try helpers.at(f, 610)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(committed ? .afterCommit : .beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.reconcileProtectedRest() }
        let command = try #require(f.owner.unacknowledgedCommand)
        source.revokeForTesting()
        if committed {
            let saved = try f.repository.loadSnapshot(), savedBytes = try f.bytes()
            let receipt = try f.owner.retry(); #expect(receipt.receipt?.operationID == command.operationID && receipt.proof == nil)
            #expect(f.owner.unacknowledgedCommand == nil)
            for claim in try M3NativeAskEpisode.claims(saved) {
                #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("revoked ACK dispatch") })
            }
            try f.recordPreservation(saved, bytes: savedBytes, name: "protected-revoked-durable-ACK", command: command)
            try readers(f, "revoked-ACK")
        } else {
            #expect(throws: (any Error).self) { _ = try f.owner.retry() }
            #expect(f.owner.unacknowledgedCommand == command)
            try f.recordPreservation(before, bytes: bytes, name: "protected-revoked-uncommitted", command: command)
        }
    }

    @Test("A genuine pre-protection Ask keeps initial boundary and the original final retry", arguments: [false, true])
    func existingPending(_ usedRetry: Bool) throws {
        let f = try fixture(.ask); defer { f.close() }; let (_, source) = try enroll(f, mode: .ask, bundle: "com.example.other")
        try helpers.at(f, 610); _ = try f.owner.reconcileProtectedRest()
        let initial = try helpers.pending(f)
        if usedRetry { try helpers.at(f, 615); _ = try f.owner.reconcileProtectedRest() }
        let original = try helpers.pending(f)
        try helpers.at(f, usedRetry ? 616 : 611)
        source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        let hidden = try helpers.pending(f)
        #expect(hidden.generationID == initial.generationID && hidden.askFirst?.initialBoundary == initial.askFirst?.initialBoundary)
        #expect(hidden.askFirst?.finalRetryAt == original.askFirst?.finalRetryAt)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        #expect(throws: (any Error).self) { _ = try f.owner.applyPendingAction(.restNow(M3NativePendingToken(hidden))) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "protected-queued-action-\(usedRetry)")
        _ = try f.owner.receiveProtectionSources(); f.clock.now = f.clock.now.addingTimeInterval(5); f.clock.seconds += 5
        _ = try f.owner.reconcileProtectedRest()
        let restored = try helpers.pending(f)
        #expect(restored.generationID == initial.generationID && restored.askFirst?.initialBoundary == initial.askFirst?.initialBoundary)
        #expect(restored.askFirst?.finalRetryAt == original.askFirst?.finalRetryAt && restored.askFirst?.promptState == .visible)
        try helpers.at(f, usedRetry ? 617 : 615); _ = try f.owner.reconcileProtectedRest()
        let final = try helpers.pending(f)
        #expect(final.askFirst?.finalRetryAt == (usedRetry ? original.askFirst?.finalRetryAt : f.clock.now))
        #expect(try M3NativeAskEpisode.claims(f.repository.loadSnapshot()).filter { $0.channel == .finalRetry }.count == 1)
        try readers(f, "existing-pending-\(usedRetry)")
    }
    @Test("Protected producer retains terminal stop through cancellation, installation and delayed recorder", arguments: ["cancel", "install", "recorder", "source"])
    func protectedCallbackFence(_ mode: String) throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        let scheduler = AutomaticScheduler(); var p: M3NativeAskProducer!; var effects = 0
        p = try M3NativeAutomaticTests().producer(f, scheduler: scheduler) { claim in
            #expect(claim.channel == .delayed); effects += 1
            if mode == "source" {
                source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); p.sourceDidChange()
            } else { p.stop() }
            return .init(claimID: claim.claimID, notification: .denied, companion: .recorded)
        }
        defer { p.stop() }; p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if mode == "cancel" { scheduler.handles.last?.onCancel = { p.stop() } }
        if mode == "install" { scheduler.onSchedule = { _ in p.stop() } }
        try helpers.at(f, mode == "install" ? 601 : 610); p.reconcile()
        let after = try f.repository.loadSnapshot()
        if mode == "source" {
            #expect(p.state == .ready && scheduler.activeCount == 1 && effects == 1 && source.queuedFactsForTesting.isEmpty)
            #expect(try M3NativeReceiptAuthority.audit(after)?.context.protection?.source?.run != nil)
            p.reconcile(); #expect(effects == 1)
        } else {
            #expect(p.state == .stopped && p.nextWake == nil && scheduler.activeCount == 0)
            #expect(effects == (mode == "recorder" ? 1 : 0))
            if mode == "recorder" {
                #expect(try M3NativeAskEpisode.claims(after).filter { $0.channel == .delayed }.count == 1)
                #expect(after.actionEvents.allSatisfy { $0.kind != M3NativeDeliveryResult.eventKind })
            } else { try f.recordPreservation(before, bytes: bytes, name: "protected-callback-" + mode) }
            let saved = try f.bytes(); p.retry(); p.reconcile(); p.sourceDidChange(); #expect(try f.bytes() == saved)
        }
        try readers(f, "callback-" + mode)
    }

    @Test("Five-second due frontier and exact 180 wake never deliver a stale delayed claim or loop")
    func clearFrontierAndWake() throws {
        let f = try fixture(); defer { f.close() }; let (_, source) = try enroll(f)
        try helpers.at(f, 609, second: 57); source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read()); _ = try f.owner.receiveProtectionSources()
        try helpers.at(f, 610); let delay = try f.owner.reconcileProtectedRest()
        let claim = try #require(try M3NativeAskEpisode.claims(delay.snapshot).last { $0.channel == .delayed })
        try helpers.at(f, 610, second: 2)
        #expect(throws: (any Error).self) { _ = try f.owner.currentPublication() }
        #expect(throws: (any Error).self) { _ = try f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("late delayed claim") } }
        _ = try f.owner.reconcileProtectedRest()
        try readers(f, "clear-frontier")
        let locked = try fixture(); defer { locked.close() }; _ = try enroll(locked)
        try helpers.at(locked, 610); _ = try locked.owner.reconcileProtectedRest(); try helpers.at(locked, 627)
        _ = try locked.owner.reconcileProtectedRest()
        let snapshot = try locked.repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
        let wake = try #require(try M3NativeProtectedRest.nextWake(snapshot, audit: audit, at: locked.clock.now, generation: 1))
        #expect(wake.at > locked.clock.now && wake.at.timeIntervalSince(locked.clock.now) > 0)
        try readers(locked, "exact-180-wake")
    }

}
@MainActor private final class NativeProtectedOnce { var used = false }
private final class NativeProtectedSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
#endif
