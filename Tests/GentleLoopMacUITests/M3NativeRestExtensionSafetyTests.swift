#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native Rest extension authority and lifecycle", .serialized) @MainActor
struct M3NativeRestExtensionSafetyTests {
    let service = M3NativeRestExtensionTests(), base = M3NativeAskEpisodeTests(), auto = M3NativeAutomaticTests()
    @Test("Cap and illegal increments are unavailable and frozen refusals preserve bytes", arguments: [60, 300, 0, 301, Int.max])
    func cap(_ seconds: Int) throws {
        let f = try service.fixture(); defer { f.close() }; let p = try service.enrolled(f); defer { p.stop() }
        for _ in 0..<3 { try p.extendRest(by: 300) }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(try p.restControls()?.availableSeconds.isEmpty == true)
        #expect(throws: (any Error).self) { try p.extendRest(by: seconds) }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(throws: (any Error).self) { _ = try f.owner.retry() }
        #expect(f.owner.unacknowledgedCommand == command)
        try f.recordPreservation(before, bytes: bytes, name: "extension-cap-\(seconds)", command: command)
        try service.record(f, "cap-\(seconds)")
    }
    @Test("Exact-U increment cannot renew expired Rest or backdate a new extension")
    func expired() throws {
        let f = try service.fixture(); defer { f.close() }; let p = try service.enrolled(f); defer { p.stop() }; try p.extendRest(by: 300)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(); try base.at(f, 615)
        #expect(try p.restControls() == nil)
        #expect(throws: (any Error).self) { try p.extendRest(by: 60) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "extension-exact-U")
    }
    @Test("One increment has one physical save and distinct exact child/event IDs")
    func oneSave() throws {
        let f = try service.fixture(); defer { f.close() }; let p = try service.enrolled(f); defer { p.stop() }
        let count = NativeRestSaveCount(), url = f.repository.storeURL
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { notification in
            guard let c = notification.object as? NSManagedObjectContext, c.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }; count.increment()
        }
        try p.extendRest(by: 60); NotificationCenter.default.removeObserver(observer)
        let a = try service.audit(f), receipt = try #require(a.receipts[a.latest.command.operationID]), events = try #require(receipt.effects.automatic?.events), child = try #require(receipt.effects.children.first)
        #expect(count.value == 1 && receipt.effects.children.count == 1 && events.count == 1 && receipt.effects.revisionOwners == [child.operationID])
        #expect(child.operationID != events[0].eventID && receipt.effects.newActuals.isEmpty && receipt.effects.closedActuals.isEmpty)
        let record = try M3NativeWire.decode(M3NativeRestExtension.self, #require(events[0].payload))
        #expect(try record.requestDigest == M3NativeWire.digest(a.latest.command))
        try service.record(f, "one-save")
    }
    @Test("Controls reserve the owner and requalify final source/stop/clock", arguments: ["nested", "source", "stop", "scope"])
    func controls(_ mode: String) throws {
        let f = try service.fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), once = NativeRestOnce()
        f.owner.holdClockForTesting {
            if !once.used {
                once.used = true
                if mode == "nested" { #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.automaticExtendRest(by: 60) } }
                if mode == "source" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
                if mode == "stop" { p.stop() }
            }
            return mode == "scope" ? .init(wallTime: f.clock.now, continuousTime: .init(scopeID: UUID(), seconds: f.clock.seconds)) : f.clock.read()
        }
        if mode == "nested" { #expect(try p.restControls()?.availableSeconds == [60, 300]) }
        else { #expect(throws: (any Error).self) { _ = try p.restControls() } }
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "extension-controls-" + mode)
        f.attachClock()
        if mode == "nested" { try p.extendRest(by: 60); #expect(try p.restControls()?.numbers.totalSeconds == 60) }
    }
    @Test("Final increment clock cannot borrow stopped or revoked source authority", arguments: ["source", "stop"])
    func incrementFence(_ mode: String) throws {
        let f = try service.fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); defer { p.stop() }; p.reconcile()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), once = NativeRestOnce()
        f.owner.holdClockForTesting {
            if !once.used { once.used = true; if mode == "stop" { p.stop() } else { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) } }
            return f.clock.read()
        }
        #expect(throws: M3NativeSessionError.invalidAuthority) { try p.extendRest(by: 60) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "extension-increment-fence-" + mode)
    }
    @Test("Owner dispatch cannot revive eligibility after producer stop", arguments: ["final-clock", "callback"])
    func dispatchStop(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .focus, start: 620, end: 640)])
        defer { f.close() }; let p = try service.enrolled(f); defer { p.stop() }
        try base.at(f, 601); try p.manual(.manualRest); try base.at(f, 615)
        let observed = try f.repository.loadSnapshot(), a = try service.audit(f)
        let token = try #require(try M3NativeAutomaticEpisode.reminder(observed, audit: a, at: f.clock.now, generation: 0))
        _ = try f.owner.claimAutomaticHeadsUp(token)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let claim = try #require(try M3NativeAskEpisode.claims(before).first { $0.channel == .headsUp })
        let once = NativeRestOnce(); var callbacks = 0
        if mode == "final-clock" {
            f.owner.holdClockForTesting {
                if !once.used { once.used = true; p.stop() }
                return f.clock.read()
            }
        }
        let dispatched = try f.owner.dispatchForRecording(claim.claimID) { _ in
            callbacks += 1
            if mode == "callback" { p.stop() }
        }
        #expect(dispatched == (mode == "callback") && callbacks == (mode == "callback" ? 1 : 0))
        f.attachClock()
        #expect(try f.owner.recordDeliveryResult(.init(claimID: claim.claimID, notification: .denied, companion: .recorded)).receipt == nil)
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("Stopped callback revived") })
        try f.recordPreservation(before, bytes: bytes, name: "extension-dispatch-stop-" + mode)
    }
    /// K12 contract: a stop fence during dispatch qualification is a quiet
    /// refusal. On the owner's read (`stop-*`) a genuine reading failure on the
    /// same read still throws. On the retained proof's own admission read
    /// (`proof-stop*`) the fence wins: admission returns only a Bool, so a bad
    /// proof reading with a stop is also the quiet refusal (review N1).
    @Test("Dispatch stop fence order: owner-read errors throw, proof-read fence is quiet",
          arguments: ["stop", "stop-scope", "stop-backward", "stop-past", "proof-stop", "proof-stop-scope", "proof-stop-past", "scope", "backward", "past"])
    func dispatchStopFenceOrder(_ mode: String) throws {
        let f = try auto.fixture([.init(kind: .focus, start: 540, end: 610), .init(kind: .focus, start: 620, end: 640)])
        defer { f.close() }; let p = try service.enrolled(f); defer { p.stop() }
        try base.at(f, 601); try p.manual(.manualRest); try base.at(f, 615)
        let observed = try f.repository.loadSnapshot(), a = try service.audit(f), endsAt = a.origin.coverage.endsAt
        let token = try #require(try M3NativeAutomaticEpisode.reminder(observed, audit: a, at: f.clock.now, generation: 0))
        let armed = NativeRestOnce(), once = NativeRestOnce()
        let hold = {
            f.owner.holdClockForTesting {
                let r = f.clock.read()
                guard armed.used, !once.used else { return r }
                once.used = true
                if mode.hasPrefix("stop") || mode.hasPrefix("proof") { p.stop() }
                if mode.hasSuffix("scope") { return .init(wallTime: r.wallTime, continuousTime: .init(scopeID: UUID(), seconds: r.continuousTime.seconds)) }
                if mode.hasSuffix("backward") { return .init(wallTime: r.wallTime, continuousTime: .init(scopeID: r.continuousTime.scopeID, seconds: r.continuousTime.seconds - 50)) }
                if mode.hasSuffix("past") {
                    let w = endsAt.addingTimeInterval(1)
                    return .init(wallTime: w, continuousTime: .init(scopeID: r.continuousTime.scopeID, seconds: r.continuousTime.seconds + w.timeIntervalSince(r.wallTime)))
                }
                return r
            }
        }
        // The proof captures the owner clock when it is issued. Holding first
        // makes the claim's proof read the held clock during its admission.
        if mode.hasPrefix("proof") { hold() }
        _ = try f.owner.claimAutomaticHeadsUp(token)
        if !mode.hasPrefix("proof") { hold() }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let claim = try #require(try M3NativeAskEpisode.claims(before).first { $0.channel == .headsUp })
        var callbacks = 0; armed.used = true
        let dispatch = { try f.owner.dispatchForRecording(claim.claimID) { _ in callbacks += 1 } }
        switch mode {
        case "stop", "proof-stop", "proof-stop-scope", "proof-stop-past": #expect(try dispatch() == false)
        case "stop-past", "past": #expect(throws: M3NativeSessionError.missingCoverage) { _ = try dispatch() }
        default: #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try dispatch() }
        }
        #expect(once.used && callbacks == 0 && f.owner.unacknowledgedCommand == nil)
        #expect(p.state == (mode.contains("stop") ? .stopped : .ready))
        #expect(try f.bytes() == bytes)
        f.attachClock()
        #expect(try !f.owner.dispatchForRecording(claim.claimID) { _ in Issue.record("Fenced claim revived") })
        #expect(callbacks == 0 && f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "extension-dispatch-fence-order-" + mode)
    }
    @Test("Final completion read refuses stop or revoked source before freezing", arguments: ["source", "stop"])
    func completionFence(_ mode: String) throws {
        let f = try service.fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); defer { p.stop() }
        p.reconcile(); try p.extendRest(by: 300); try base.at(f, 615)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), once = NativeRestOnce()
        f.owner.holdClockForTesting {
            if !once.used {
                once.used = true
                if mode == "stop" { p.stop() }
                else { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
            }
            return f.clock.read()
        }
        p.reconcile()
        #expect(p.state == (mode == "stop" ? .stopped : .blocked) && p.nextWake == nil)
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(before, bytes: bytes, name: "extension-completion-fence-" + mode)
    }
    @Test("All definite Away causes override extended Rest and current return cannot resume its cap", arguments: M3AwayReason.allCases)
    func away(_ reason: M3AwayReason) throws {
        let f = try service.fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); defer { p.stop() }; p.reconcile(); try p.extendRest(by: 300)
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try base.at(f, 611); source.emitForTesting(added: [reason], interactivity: .unproved, reading: f.clock.read()); p.sourceDidChange()
        let s = try f.repository.loadSnapshot()
        #expect(s.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == f.clock.now && p.state == .noninteractive && p.nextWake == nil)
        #expect(throws: (any Error).self) { _ = try p.restControls() }
        try base.at(f, 612); source.emitForTesting(removed: [reason], interactivity: .confirmed, reading: f.clock.read()); p.sourceDidChange()
        let current = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        #expect(current.kind == .focus && current.executionID != old.executionID && current.startedAt == f.clock.now)
        let returnedSnapshot = try f.repository.loadSnapshot(), returnedAudit = try service.audit(f)
        #expect(returnedAudit.context.active(returnedSnapshot) == nil)
        try service.record(f, "away-" + reason.rawValue)
    }
    @Test("Late Away/unproved fact uses U and conservative gap, never original E", arguments: ["away", "unproved"])
    func lateFact(_ mode: String) throws {
        let f = try service.fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); defer { p.stop() }; p.reconcile(); try p.extendRest(by: 300)
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot()))
        try base.at(f, 617); source.emitForTesting(added: mode == "away" ? [.locked] : [], interactivity: .unproved, reading: f.clock.read()); p.sourceDidChange()
        let s = try f.repository.loadSnapshot(), u = try SelectedDayPlanTime.instant(on: f.first, minute: 615, in: f.zone)
        #expect(s.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == u)
        #expect(s.actualIntervals.contains { $0.kind == .unknown && $0.startedAt == u && $0.endedAt == f.clock.now })
        #expect(p.state == .noninteractive && p.nextWake == nil)
        try service.record(f, "late-fact-" + mode)
    }
    @Test("Return/reopen into same scheduled Rest has a new execution and zero inherited cap", arguments: ["away", "unknown", "clean"])
    func restart(_ mode: String) throws {
        let f = try service.fixture(); defer { f.close() }; let source = try base.enroll(f), p = try auto.producer(f); p.reconcile(); try p.extendRest(by: 300)
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot())), original = try service.audit(f).restNumbers(for: old.executionID)
        try base.at(f, 601)
        if mode == "away" { source.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()); p.sourceDidChange(); try base.at(f, 602); source.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: f.clock.read()); p.sourceDidChange() }
        else {
            if mode == "clean" { _ = try f.owner.cleanClose() }
            p.stop(); try base.at(f, 602); try f.reopen(); _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        }
        defer { p.stop() }
        let s = try f.repository.loadSnapshot(), current = try #require(M3NativeAskEpisode.current(s)), a = try service.audit(f)
        #expect(current.executionID != old.executionID && current.plannedOccurrenceID == old.plannedOccurrenceID && current.startedAt == f.clock.now)
        let freshNumbers = try a.restNumbers(for: current.executionID), oldNumbers = try a.restNumbers(for: old.executionID)
        #expect(freshNumbers?.totalSeconds == 0 && oldNumbers == original)
        #expect(a.context.active(s) == nil && s.actionEvents.filter { $0.kind == M3NativeDeliveryClaim.eventKind }.isEmpty)
        try service.record(f, "restart-" + mode)
    }
    @Test("Workday and sealed terminal end equality works across DST/civil 1440", arguments: ["day", "horizon", "DST"])
    func terminal(_ mode: String) throws {
        let first = mode == "DST" ? SelectedDayPlanDate(year: 2027, month: 3, day: 14) : .init(year: 2027, month: 2, day: 11)
        let f = try NativeSessionFixture(first: first, startMinute: 1415, plan: false, workdayStart: 0, workdayEnd: 1440); defer { f.close() }
        let plans = f.planService()
        for day in [f.first, f.second] { _ = try plans.save(blocks: [.init(id: UUID(), kind: .rest, startMinute: 1410, endMinute: 1425, note: "private Rest terminal", startPolicyOverride: .automatic), .init(id: UUID(), kind: .focus, startMinute: 1425, endMinute: 1440, note: "private Rest terminal", startPolicyOverride: .automatic)], for: day, expectedRevision: 0, within: plans.workday(for: day)) }
        let p = try service.enrolled(f); defer { p.stop() }
        if mode == "horizon" { let now = try SelectedDayPlanTime.instant(on: f.second, minute: 1415, in: f.zone); f.clock.seconds += now.timeIntervalSince(f.clock.now); f.clock.now = now; p.reconcile() }
        let old = try #require(M3NativeAskEpisode.current(f.repository.loadSnapshot())), w = try #require(old.workdaySnapshot)
        for _ in 0..<3 { try p.extendRest(by: 300) }
        let controls = try #require(try p.restControls())
        #expect(controls.numbers.effectiveEndAt == w.endsAt && controls.availableSeconds.isEmpty)
        let a = try service.audit(f)
        f.clock.seconds += w.endsAt.timeIntervalSince(f.clock.now); f.clock.now = w.endsAt; p.reconcile()
        let s = try f.repository.loadSnapshot()
        #expect(s.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == w.endsAt)
        #expect(s.actualIntervals.allSatisfy { row in row.endedAt.map { $0 <= row.workdaySnapshot!.endsAt } ?? true })
        if w.endsAt == a.origin.coverage.endsAt { #expect(p.state == .needsCoverage && p.nextWake == nil) }
        else { #expect(M3NativeAskEpisode.current(s)?.executionID != old.executionID) }
        try service.record(f, "terminal-" + mode)
    }
    @Test("Strict shared readers reject wire, arithmetic, provenance, child, row and bare-event forgeries", arguments: ["base", "end", "cap", "previous", "opening", "config", "execution", "version", "child", "missing", "bare", "unknown"])
    func forged(_ mode: String) throws {
        let f = try service.fixture(); defer { f.close() }; let p = try service.enrolled(f); defer { p.stop() }; try p.extendRest(by: 60); try p.extendRest(by: 300)
        let good = try f.repository.loadSnapshot(), a = try service.audit(f), event = try #require(good.actionEvents.last { $0.kind == M3NativeRestExtension.eventKind })
        let payload = try #require(event.payload)
        var values = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        switch mode {
        case "base": values["baseEndAt"] = (values["baseEndAt"] as! Double) + 60
        case "end": values["effectiveEndAt"] = (values["effectiveEndAt"] as! Double) + 60
        case "cap": values["totalSeconds"] = 901
        case "previous": values["previousEventID"] = UUID().uuidString
        case "opening": values["openingOperationID"] = UUID().uuidString
        case "config": values["configurationDigest"] = "forged"
        case "execution": values["executionID"] = UUID().uuidString
        case "version": values["version"] = 99
        default: break
        }
        let changed = M3ActionEvent(eventID: event.eventID, idempotencyKey: event.idempotencyKey, occurredAt: event.occurredAt, kind: mode == "unknown" ? "m3.native-rest-extension.v99" : event.kind, payload: try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]))
        var bad = M3NativeReceiptAuthority.changing(good, events: good.actionEvents.map { $0.eventID == event.eventID ? changed : $0 })
        if mode == "child" { bad = M3NativeReceiptAuthority.changing(good, receipts: good.actionReceipts.filter { $0.operationID != a.context.progress(M3NativeAskEpisode.current(good)!.executionID)?.childOperationID }) }
        if mode == "missing" { bad = M3NativeReceiptAuthority.changing(good, actual: [], active: nil) }
        if mode == "bare" { bad = M3NativeReceiptAuthority.changing(good, actual: [], revision: 0, active: nil, events: [event], receipts: []) }
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(bad) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(bad) }
        if case .blocked = M3NativeRecoveryReader.advice(for: bad, at: f.clock.read()) {} else { Issue.record("forged native history admitted") }
        #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: bad, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(good)) }
        try f.record(bad, name: "bad-rest-extension-" + mode)
        try f.record(good, name: "rest-extension-forgery-control-" + mode)
    }
}
private final class NativeRestSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
@MainActor private final class NativeRestOnce { var used = false }
#endif
