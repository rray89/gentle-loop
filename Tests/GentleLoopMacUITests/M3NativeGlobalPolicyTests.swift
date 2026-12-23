#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private authored global policy service", .serialized) @MainActor
struct M3NativeGlobalPolicyTests {
    struct Block { let kind: SelectedDayPlanBlockKind; let start: Int; let end: Int; var policy: SelectedDayPlanStartPolicy? = .askFirst }
    @MainActor final class Rig {
        let f: NativeSessionFixture
        let life: M3NativeLifecycleSource
        var front: M3NativeFrontmostSource?
        let scheduler: GlobalPolicyScheduler
        let producer: M3NativeAskProducer
        let deliveries: GlobalPolicyDeliveries
        init(mode: M3NativeProtectedMode = .ask, protected: Bool = false, bundle: String? = "com.example.protected", blocks: [Block]? = nil, prepareIntent: Bool = true, startMinute: Int = 600) throws {
            let scheduler = GlobalPolicyScheduler(), deliveries = GlobalPolicyDeliveries()
            self.scheduler = scheduler; self.deliveries = deliveries
            let fixture = try NativeSessionFixture(startMinute: startMinute, plan: false, workdayStart: 540, workdayEnd: 1020)
            f = fixture
            print("GLOBAL_SCOPE:\(fixture.scope.directory.path)")
            let plans = fixture.planService()
            let blocks = blocks ?? [.init(kind: .focus, start: 540, end: 610, policy: mode == .ask ? .askFirst : .automatic),
                .init(kind: .rest, start: 610, end: 630, policy: mode == .ask ? .askFirst : .automatic),
                .init(kind: .focus, start: 640, end: 660, policy: mode == .ask ? .askFirst : .automatic)]
            for day in [fixture.first, fixture.second] {
                _ = try plans.save(blocks: blocks.map { .init(id: UUID(), kind: $0.kind, startMinute: $0.start, endMinute: $0.end,
                    note: "private global contract", startPolicyOverride: $0.policy) }, for: day,
                    expectedRevision: 0, within: plans.workday(for: day))
            }
            let store = M3GentleLoopConfigurationStore(repository: fixture.repository)
            var configuration = try #require(try store.load())
            if protected { configuration.protectedApplications = [.init(bundleIdentifier: "com.example.protected", displayName: "Private protected fixture")] }
            try store.replaceForReset(configuration)
            if protected { _ = try fixture.owner.beginProtectedForTesting(mode: mode) }
            else { _ = try fixture.owner.beginOrRecover() }
            life = try fixture.owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
            _ = try fixture.owner.receiveLifecycle()
            if protected {
                front = try fixture.owner.makeFrontmostSourceForTesting(bundleIdentifier: bundle)
                _ = try fixture.owner.receiveProtectionSources()
                _ = try fixture.owner.prepareProtectedSettingsForTesting(bundleIdentifier: bundle)
            }
            let recorder: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = {
                deliveries.claims.append($0); deliveries.onRecord?($0); return .init(claimID: $0.claimID, notification: .denied, companion: .recorded)
            }
            producer = try mode == .automatic
                ? .makeAutomaticForTesting(repository: fixture.repository, owner: fixture.owner, clock: { fixture.clock.read() }, scheduler: scheduler, recorder: recorder)
                : .makeIsolatedForTesting(repository: fixture.repository, owner: fixture.owner, clock: { fixture.clock.read() }, scheduler: scheduler, recorder: recorder)
            producer.reconcile(); if prepareIntent { try fixture.owner.prepareExecutionPolicyForTesting() }
        }
        func close() { producer.stop(); f.close() }
        func at(_ minute: Int, second: Double = 0) throws {
            let next = try SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone).addingTimeInterval(second)
            f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next
        }
        func snapshot() throws -> M3DataSnapshot { try f.repository.loadSnapshot() }
        func audit() throws -> M3NativeReceiptAuthority { try #require(try M3NativeReceiptAuthority.audit(snapshot())) }
        func pending() throws -> M3PendingPayload { try #require(try M3NativeAskEpisode.pending(snapshot())) }
        func draft(_ mode: SelectedDayPlanStartPolicy) throws -> M3NativeExecutionPolicyChange {
            let version = try producer.executionPolicyVersion()
            return .init(mode: mode, expectedConfigurationRevision: version.configurationRevision,
                expectedConfigurationDigest: version.configurationDigest, expectedPolicyGeneration: version.policyGeneration,
                expectedSettingsGeneration: version.settingsGeneration)
        }
        @discardableResult func policy(_ mode: SelectedDayPlanStartPolicy) throws -> M3NativeSessionOwner.Publication {
            guard case let .changed(value) = try producer.changeExecutionPolicy(draft(mode)) else { throw M3NativeSessionError.invalidJournal }
            return value
        }
        @discardableResult func list(_ mutation: M3NativeProtectedSettingsMutation) throws -> M3NativeSessionOwner.Publication {
            if front == nil { front = try f.owner.prepareProtectedSettingsForTesting(bundleIdentifier: "com.example.other") }
            let version = try producer.protectedSettingsVersion()
            guard case let .changed(value) = try producer.changeProtectedSettings(.init(mutation: mutation,
                expectedConfigurationRevision: version.configurationRevision, expectedConfigurationDigest: version.configurationDigest,
                expectedSettingsGeneration: version.settingsGeneration)) else { throw M3NativeSessionError.invalidJournal }
            return value
        }
        func readers(_ name: String) throws {
            let snapshot = try snapshot(), audit = try audit()
            try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
            let advice = M3NativeRecoveryReader.advice(for: snapshot, at: f.clock.read())
            if f.clock.now > audit.origin.coverage.endsAt { #expect(advice == .blocked(.missingHistoricalCoverage, nil)) }
            else { #expect(advice == .recoveryRequired) }
            _ = try M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: f.clock.now, context: audit.context)
            _ = try M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            for actual in snapshot.actualIntervals where actual.kind == .rest { _ = try audit.restNumbers(for: actual.executionID) }
            try f.record(snapshot, name: "global-" + name)
            print("GLOBAL_PACKET:\(name):\(f.scope.directory.path)")
        }
    }

    @Test("Optional schema-3 member preserves old absence; malformed presence refuses", arguments: ["absent", "valid", "null", "future", "fraction", "missing-mode", "missing-version", "unknown-mode", "unknown-key", "duplicate-mode", "schema1", "schema2"])
    func carrier(_ variant: String) throws {
        let old = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let canonical = try M3NativeWire.encode(old)
        #expect(!String(decoding: canonical, as: UTF8.self).contains("executionPolicy"))
        var object = try #require(try JSONSerialization.jsonObject(with: canonical) as? [String: Any])
        if variant == "absent" {
            #expect(try M3NativeWire.encode(M3NativeWire.decode(GentleLoopConfiguration.self, canonical)) == canonical); return
        }
        var policy: [String: Any] = ["version": 1, "mode": "automatic"]
        switch variant {
        case "future": policy["version"] = 2
        case "fraction": policy["version"] = 1.5
        case "missing-mode": policy.removeValue(forKey: "mode")
        case "missing-version": policy.removeValue(forKey: "version")
        case "unknown-mode": policy["mode"] = "autoStart"
        case "unknown-key": policy["extra"] = true
        case "schema1": object["schemaVersion"] = 1
        case "schema2": object["schemaVersion"] = 2
        default: break
        }
        object["executionPolicy"] = variant == "null" ? NSNull() : policy
        var bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        if variant == "duplicate-mode" {
            let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\"mode\":\"automatic\"", with: "\"mode\":\"askFirst\",\"mode\":\"automatic\"")
            bytes = Data(text.utf8)
        }
        if variant == "valid" { #expect(try M3NativeWire.decode(GentleLoopConfiguration.self, bytes).executionPolicy?.mode == .automatic) }
        else { #expect(throws: (any Error).self) { _ = try M3NativeWire.decode(GentleLoopConfiguration.self, bytes) } }
    }

    @Test("Adoption saves once, preserves current Actual and old bytes, ignores engineering overrides", arguments: ["nil", "opposite", "explicit-ask"])
    func adoption(_ variant: String) throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 610),
            .init(kind: .rest, start: 610, end: 630, policy: variant == "nil" ? nil : .automatic),
            .init(kind: .focus, start: 640, end: 660, policy: .automatic)])
        defer { x.close() }
        let before = try x.snapshot(), oldReceipts = before.actionReceipts, oldEvents = before.actionEvents
        let count = GlobalPolicySaveCount(), observation = count.observe(x.f.repository.storeURL)
        defer { NotificationCenter.default.removeObserver(observation) }
        let mode: SelectedDayPlanStartPolicy = variant == "explicit-ask" ? .askFirst : .automatic
        let value = try x.policy(mode), audit = try x.audit()
        #expect(count.count == 1)
        #expect(value.snapshot.actualIntervals == before.actualIntervals && value.snapshot.planDocuments == before.planDocuments)
        #expect(value.snapshot.actionReceipts.filter { oldReceipts.map(\.operationID).contains($0.operationID) } == oldReceipts)
        #expect(value.snapshot.actionEvents.filter { oldEvents.map(\.eventID).contains($0.eventID) } == oldEvents)
        #expect(audit.latest.globalPolicy?.mode == mode && audit.context.policyGeneration == value.receipt?.operationID)
        #expect(audit.context.settingsGeneration == nil && value.receipt?.effects.executionPolicy?.child.beforeConfiguration == before.runtime?.configuration)
        #expect(value.receipt?.effects.globalEpisode?.events.contains(where: { $0.kind == M3NativeDeliveryClaim.eventKind }) == false)
        let saves = count.count, generation = audit.context.policyGeneration
        guard case .unchanged = try x.producer.changeExecutionPolicy(x.draft(mode)) else { Issue.record("Repeated choice changed"); return }
        #expect(try (count.count == saves && x.audit().context.policyGeneration == generation))
        try x.at(610); x.producer.reconcile()
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        if mode == .automatic { #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .rest); #expect(x.deliveries.claims.filter { $0.channel == .started }.count == 1) }
        else { #expect(try x.pending().status == .awaitingDecision); #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus) }
        try x.readers("adoption-" + variant)
    }

    @Test("Saved Auto preserves genuine Ask Pending, fences old control, and governs next opportunity", arguments: ["start", "skip", "hide", "D2"])
    func preservedPending(_ action: String) throws {
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 610), .init(kind: .rest, start: 610, end: 630),
            .init(kind: .rest, start: 630, end: 650), .init(kind: .focus, start: 660, end: 680)])
        defer { x.close() }
        try x.at(610); x.producer.reconcile()
        let oldPending = try x.pending(), oldControl = try #require(try x.f.owner.pendingToken()), oldActual = try x.snapshot().runtime?.activeExecutionID
        try x.at(611); let value = try x.policy(.automatic)
        #expect(try x.pending() == oldPending && value.snapshot.runtime?.activeExecutionID == oldActual)
        #expect(throws: M3NativeSessionError.expiredCommand) { try x.producer.action(.start(oldControl)) }
        #expect(x.f.owner.unacknowledgedCommand == nil)
        // A refused control revoked its process proof. Refresh only through a
        // fresh source-qualified observation, preserving the saved episode.
        x.producer.reconcile()
        #expect(x.producer.state == .ready)
        let fresh = try #require(try x.f.owner.pendingToken())
        if action == "start" { try x.producer.action(.start(fresh)); #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .rest); #expect(x.deliveries.claims.filter { $0.channel == .started }.isEmpty) }
        if action == "skip" { try x.producer.action(.skip(fresh)); #expect(try M3NativeAskEpisode.current(x.snapshot())?.executionID == oldActual) }
        if action == "hide" { try x.producer.action(.hide(fresh)); #expect(try x.pending().generationID == oldPending.generationID) }
        if action != "start" {
            try x.at(630); x.producer.reconcile()
            #expect(x.producer.state == .ready)
            #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .rest)
            #expect(try x.pending().status == .closed)
            if action != "skip" { #expect(try M3AskFirstOutcomeEvent.all(in: x.snapshot().actionEvents).filter { $0.1.generationID == oldPending.generationID }.map { $0.1.kind } == [.missedNoResponse]) }
        }
        try x.readers("pending-" + action)
    }

    @Test("No-Pending protected delay uses new mode only after real five-second clearance", arguments: ["to-auto", "to-ask", "at-clearance", "after-clearance"])
    func delayed(_ variant: String) throws {
        let mode: M3NativeProtectedMode = variant == "to-ask" ? .automatic : .ask
        let x = try Rig(mode: mode, protected: true); defer { x.close() }
        try x.at(610); x.producer.reconcile(); let old = try x.audit().context.protection?.episode
        #expect(try M3NativeAskEpisode.pending(x.snapshot()) == nil)
        try x.at(611); let front = try #require(x.front)
        front.emitForTesting(bundleIdentifier: "com.example.other", reading: x.f.clock.read()); x.producer.sourceDidChange()
        let originalRun = try x.audit().context.protection?.source?.run
        let originalRegistration = try x.audit().context.protection?.source?.registration
        try x.at(611, second: variant == "after-clearance" ? 5.001 : variant == "at-clearance" ? 5 : 4.999)
        let value = try x.policy(mode == .ask ? .automatic : .askFirst), audit = try x.audit()
        #expect(audit.context.settingsGeneration == nil)
        #expect(audit.context.protection?.source?.registration == originalRegistration)
        if variant == "at-clearance" || variant == "after-clearance" {
            #expect(try x.pending().status == .awaitingDecision)
            #expect(M3NativeAskEpisode.current(value.snapshot)?.kind == .focus)
        } else {
            #expect(audit.context.protection?.episode?.generationID == old?.generationID)
            #expect(audit.context.protection?.source?.run?.id == originalRun?.id)
            try x.at(611, second: 5); x.producer.reconcile()
            if mode == .ask { #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .rest) }
            else { #expect(try x.pending().status == .awaitingDecision); #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus) }
        }
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        try x.readers("delay-" + variant)
    }
}

@MainActor final class GlobalPolicyDeliveries { var claims: [M3NativeDeliveryClaim] = []; var onRecord: (@MainActor (M3NativeDeliveryClaim) -> Void)? }
@MainActor final class GlobalPolicyScheduler: RuntimeWakeScheduling {
    @MainActor final class Handle: RuntimeWakeCancellation {
        var cancelled = false
        let action: @MainActor () async -> Void
        init(_ action: @escaping @MainActor () async -> Void) { self.action = action }
        func cancel() { cancelled = true }
        func fire() async { await action() }
    }
    var handles: [Handle] = []; var onSchedule: (@MainActor (Handle) -> Void)?
    var activeCount: Int { handles.filter { !$0.cancelled }.count }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let handle = Handle(action); handles.append(handle); onSchedule?(handle); return handle
    }
}
final class GlobalPolicySaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var saves = 0
    var count: Int { lock.withLock { saves } }
    func observe(_ storeURL: URL) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [self] note in
            guard let context = note.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == storeURL }) == true else { return }
            lock.withLock { saves += 1 }
        }
    }
}
#endif
