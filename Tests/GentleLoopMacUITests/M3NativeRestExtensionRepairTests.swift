import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

#if DEBUG
@Suite("Native Rest controls source-incarnation repair", .serialized) @MainActor
struct M3NativeRestExtensionRepairTests {
    @Test("Replacement across final observation cannot lend old authority and can later enroll normally")
    func sourceIncarnation() throws {
        let service = M3NativeRestExtensionTests(), base = M3NativeAskEpisodeTests()
        let f = try service.fixture([.init(kind: .rest, start: 540, end: 610), .init(kind: .rest, start: 620, end: 640)])
        defer { f.close() }; let original = try base.enroll(f), p = try service.auto.producer(f); defer { p.stop() }; p.reconcile()
        #expect(try p.restControls()?.availableSeconds == [60, 300])
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), box = RestRepairSourceBox()
        f.owner.holdClockForTesting {
            if !box.used { box.used = true; do { box.replacement = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed) } catch { box.error = error } }
            return f.clock.read()
        }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try p.restControls() }
        let replacement = try #require(box.replacement), queued = replacement.queuedFactsForTesting
        #expect(box.error == nil && original.registration != replacement.registration && original.registration.incarnation != replacement.registration.incarnation)
        #expect(queued.count == 1 && queued.first?.baseline == true)
        #expect(throws: M3NativeSessionError.invalidAuthority) { try p.extendRest(by: 60) }
        #expect(f.owner.unacknowledgedCommand == nil && replacement.queuedFactsForTesting == queued)
        try f.recordPreservation(before, bytes: bytes, name: "rest-repair-source-incarnation")
        print("REST_REPAIR_SOURCE_INCARNATION:old=\(original.registration.id):oldIncarnation=\(original.registration.incarnation):new=\(replacement.registration.id):newIncarnation=\(replacement.registration.incarnation):queued=\(queued[0].eventID):available=none:pending=false")
        try f.record(before, name: "rest-repair-source-before")
        f.attachClock(); _ = try f.owner.receiveLifecycle(); p.reconcile()
        let a = try service.audit(f)
        #expect(a.latest.lifecycleState?.registration == replacement.registration && replacement.queuedFactsForTesting.isEmpty && p.state == .ready)
        #expect(try p.restControls()?.availableSeconds == [60, 300])
        try p.extendRest(by: 60)
        #expect(try p.restControls()?.numbers.totalSeconds == 60)
        try service.record(f, "repair-source-requalified")
        print("REST_REPAIR_SOURCE_REQUALIFIED:registration=\(replacement.registration.id):queued=0:available=60,300:increment=60:pending=\(f.owner.unacknowledgedCommand != nil)")
    }
}
@MainActor private final class RestRepairSourceBox { var used = false; var replacement: M3NativeLifecycleSource?; var error: (any Error)? }
#endif

/// Read-only value adapter in Debug and Release. Neither a genuine store nor
/// an execution root is installed or mutated by these cases.
@Suite("Native deadline strict adapter repair", .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_REST_REPAIR_MANIFEST"] != nil)) @MainActor
struct M3NativeRestExtensionRepairReadTests {
    @Test("Native missing/bare/unknown authority rejects before nil; genuine native and legacy reads retain behavior", arguments: ["missing", "bare", "unknown", "native-rest", "native-focus", "native-idle", "native-none", "legacy-rest", "legacy-focus", "legacy-none"])
    func deadline(_ mode: String) throws {
        let good = try sample("covered-focus"), a = try #require(try M3NativeReceiptAuthority.audit(good)), old = try #require(M3NativeAskEpisode.current(good)), w = try #require(old.workdaySnapshot)
        var value = good
        if mode == "missing" { value = M3NativeReceiptAuthority.changing(good, actual: [], active: nil) }
        if mode == "bare" || mode == "unknown" {
            let e = try #require(good.actionEvents.first { $0.kind == M3NativeRestExtension.eventKind })
            let event = M3ActionEvent(eventID: e.eventID, idempotencyKey: e.idempotencyKey, occurredAt: e.occurredAt, kind: mode == "bare" ? e.kind : "m3.native-rest-extension.v99", payload: e.payload)
            value = M3NativeReceiptAuthority.changing(good, actual: [], revision: 0, active: nil, events: [event], receipts: [])
        }
        if mode == "native-focus" { value = try sample("numeric-closed") }
        if mode == "native-idle" { value = try sample("closure-cut-U") }
        if mode == "native-none" { value = try sample("point-exit") }
        if mode.hasPrefix("legacy-") {
            let actual = mode == "legacy-none" ? [] : [M3ActualInterval(executionID: old.executionID, kind: mode == "legacy-rest" ? .rest : .focus, startedAt: old.startedAt, endedAt: nil, plannedOccurrenceID: nil, reasonCode: "manual.rest", workdaySnapshot: w)]
            value = M3NativeReceiptAuthority.changing(good, actual: actual, revision: 0, active: actual.first?.executionID, events: [], receipts: [])
        }
        let zone = try #require(TimeZone(identifier: w.timeZoneIdentifier))
        let coverage = WorkWindowMatch(ruleID: w.ruleID, ruleRevision: w.ruleRevision, localDayKey: w.localDayKey, startAt: w.startsAt, endAt: w.endsAt, timeZoneIdentifier: w.timeZoneIdentifier, utcOffsetAtStart: zone.secondsFromGMT(for: w.startsAt))
        let service = M3RuntimeActionService(repository: RestRepairValueRepository(snapshot: value), admission: { _ in .init(coverages: [coverage]) })
        if ["missing", "bare", "unknown"].contains(mode) {
            #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(value) }
            #expect(throws: (any Error).self) { _ = try service.nativeRestNumbers(for: old.executionID) }
            #expect(throws: (any Error).self) { _ = try service.restExtensionDeadline(at: a.latest.checkpoint.at) }
        } else if mode == "native-rest" {
            #expect(try service.restExtensionDeadline(at: a.latest.checkpoint.at) == a.restNumbers(for: old.executionID)?.effectiveEndAt)
            #expect(try service.nativeRestNumbers(for: old.executionID) == a.restNumbers(for: old.executionID))
        } else if mode == "legacy-rest" {
            #expect(!M3NativeWire.contains(value))
            let end = value.plannedOccurrences.filter { $0.dateKey == w.localDayKey && $0.startsAt > old.startedAt }.map(\.startsAt).min() ?? w.endsAt
            #expect(try service.restExtensionDeadline(at: old.startedAt) == end)
        } else {
            if mode.hasPrefix("native-") {
                _ = try #require(try M3NativeReceiptAuthority.audit(value))
                let current = M3NativeAskEpisode.current(value)
                #expect(mode == "native-none" ? current == nil : current?.kind == (mode == "native-focus" ? .focus : .idle))
            } else { #expect(!M3NativeWire.contains(value)) }
            #expect(try service.restExtensionDeadline(at: a.latest.checkpoint.at) == nil)
        }
        let outcome = ["missing", "bare", "unknown"].contains(mode) ? "refused" : "expected-value"
        print("REST_REPAIR_DEADLINE:mode=\(mode):native=\(M3NativeWire.contains(value)):outcome=\(outcome)")
    }
    private func sample(_ name: String) throws -> M3DataSnapshot {
        let path = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_REST_REPAIR_MANIFEST"])
        let files = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: #require(files[name]))))
    }
}
private struct RestRepairValueRepository: M3DataRepository {
    let snapshot: M3DataSnapshot
    func loadSnapshot() throws -> M3DataSnapshot { snapshot }
    func install(_ snapshot: M3DataSnapshot) throws { throw M3DataRepositoryError.storeUnavailable }
    func transitionActual(_ transition: M3ActualTransition) throws -> M3ActualTransitionResult { throw M3DataRepositoryError.storeUnavailable }
    func validate() throws { try CoreDataM3DataRepository.validateHistorySnapshot(snapshot) }
}
