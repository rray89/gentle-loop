#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Settings recovery permission after lifecycle prefix", .serialized) @MainActor
struct M3NativeProtectedSettingsRecoveryPrefixTests {
    struct Rig {
        let f: NativeSessionFixture
        let life: M3NativeLifecycleSource
        let front: M3NativeFrontmostSource
        let producer: M3NativeAskProducer
    }
    func at(_ f: NativeSessionFixture, _ minute: Int) throws {
        let next = try SelectedDayPlanTime.instant(on: f.first, minute: minute, in: f.zone)
        f.clock.seconds += next.timeIntervalSince(f.clock.now); f.clock.now = next
    }
    func prepare(_ bundle: String? = "com.example.other") throws -> Rig {
        let f = try NativeSessionFixture(startMinute: 600, plan: false, workdayStart: 540, workdayEnd: 1020)
        let service = f.planService()
        for day in [f.first, f.second] {
            _ = try service.save(blocks: [
                .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 610, note: "private prefix", startPolicyOverride: .askFirst),
                .init(id: UUID(), kind: .rest, startMinute: 610, endMinute: 630, note: "private prefix", startPolicyOverride: .askFirst),
                .init(id: UUID(), kind: .focus, startMinute: 640, endMinute: 660, note: "private prefix", startPolicyOverride: .askFirst)
            ], for: day, expectedRevision: 0, within: service.workday(for: day))
        }
        let store = M3GentleLoopConfigurationStore(repository: f.repository)
        var c = try #require(try store.load()); c.protectedApplications = [.init(bundleIdentifier: "com.example.protected", displayName: "Private prefix")]
        try store.replaceForReset(c)
        _ = try f.owner.beginProtectedForTesting(mode: .ask)
        _ = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        _ = try f.owner.makeFrontmostSourceForTesting(bundleIdentifier: "com.example.other"); _ = try f.owner.receiveProtectionSources()
        let p = try M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner,
            clock: { f.clock.read() }, scheduler: SettingsRecoveryPrefixScheduler()) {
                .init(claimID: $0.claimID, notification: .denied, companion: .recorded)
            }
        p.reconcile(); try at(f, 610); p.reconcile(); try at(f, 611); try p.action(.start(#require(try f.owner.pendingToken())))
        try at(f, 612)
        let life = try f.owner.makeLifecycleSourceForTesting(interactivity: .confirmed); _ = try f.owner.receiveLifecycle()
        let front = try f.owner.prepareProtectedSettingsForTesting(bundleIdentifier: bundle)
        let s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        #expect(a.context.recoverySync(in: s, prior: a.latest, origin: a.origin))
        return .init(f: f, life: life, front: front, producer: p)
    }
    func draft(_ x: Rig, identity: String = "com.example.extra") throws -> M3NativeProtectedSettingsChange {
        let v = try x.producer.protectedSettingsVersion()
        return .init(mutation: .add(.init(bundleIdentifier: identity, displayName: "Extra")),
            expectedConfigurationRevision: v.configurationRevision, expectedConfigurationDigest: v.configurationDigest,
            expectedSettingsGeneration: v.settingsGeneration)
    }
    func queueReplacement(_ x: Rig, _ name: String) throws {
        try at(x.f, 613)
        if name == "away" { x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read()) }
        else { x.life.emitForTesting(interactivity: .unproved, reading: x.f.clock.read()) }
        try at(x.f, 614)
        if name == "replaced" { x.life.emitForTesting(interactivity: .confirmed, reading: x.f.clock.read()) }
        x.front.emitForTesting(bundleIdentifier: "com.example.other", reading: x.f.clock.read())
    }
    func saves(_ x: Rig, _ count: SettingsRecoverySaveCount) -> NSObjectProtocol {
        let url = x.f.repository.storeURL
        return NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in
            guard let context = note.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }
            count.increment()
        }
    }
    func readers(_ x: Rig, name: String) throws {
        let f = x.f, s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) == .recoveryRequired)
        _ = try M3NativeTemporalFrontier.current(s, prior: a.latest, at: f.clock.now, context: a.context)
        _ = try M3NativeTemporalFrontier.boundary(s, prior: a.latest, context: a.context)
        _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(s))
        if let current = M3NativeAskEpisode.current(s), current.kind == .rest { #expect(try a.restNumbers(for: current.executionID)?.totalSeconds == 0) }
        try f.record(s, name: name)
        print("SETTINGS_RECOVERY_PACKET:\(name):\(f.scope.directory.path)")
    }
    @Test("Only the surviving canonical opening retains recovery permission", arguments: ["clear", "replaced", "unproved", "away", "waiting", "blocked"])
    func prefix(_ name: String) throws {
        let x = try prepare(name == "waiting" ? nil : name == "blocked" ? "com.example.protected" : "com.example.other"), f = x.f
        defer { x.producer.stop(); f.close() }
        if ["replaced", "unproved", "away"].contains(name) { try queueReplacement(x, name) } else { try at(f, 614) }
        let before = try f.repository.loadSnapshot(), prior = try #require(try M3NativeReceiptAuthority.audit(before)), old = try #require(M3NativeAskEpisode.current(before))
        let oldFront = x.front.queuedFactsForTesting, oldLife = x.life.queuedFactsForTesting
        let count = SettingsRecoverySaveCount(), observer = saves(x, count); defer { NotificationCenter.default.removeObserver(observer) }
        guard case let .changed(publication) = try f.owner.changeProtectedSettings(draft(x)) else { Issue.record("No changed root"); return }
        let after = publication.snapshot, a = try #require(try M3NativeReceiptAuthority.audit(after)), command = a.latest.command, receipt = try #require(publication.receipt)
        #expect(count.value == 1 && a.latest.ordinal == prior.latest.ordinal + 1 && f.owner.unacknowledgedCommand == nil)
        #expect(command.frontmostRequest?.facts == oldFront && command.lifecycleRequest?.facts == oldLife)
        #expect(x.front.queuedFactsForTesting.isEmpty && x.front.oldFrozenFactsForTesting.isEmpty && x.life.queuedFactsForTesting.isEmpty)
        #expect(command.settingsHandover?.registration.id != command.frontmostRequest?.registration.id && receipt.effects.retiredPoints.isEmpty)
        #expect(after.actualIntervals.allSatisfy { $0.endedAt == nil || $0.endedAt! > $0.startedAt })
        let survives = ["clear", "waiting", "blocked"].contains(name)
        #expect(try M3NativeAskEpisode.permitsCurrentSync(command: command, origin: prior.origin, before: before, prior: prior.latest, context: prior.context) == survives)
        #expect(a.context.settingsGeneration == command.operationID)
        if !oldLife.isEmpty {
            let life = try M3NativeLifecycleKernel.derive(command, origin: prior.origin, before: before, prior: prior.latest, context: prior.context)
            let prefix = M3NativeReceiptAuthority.changing(before, actual: life.actual, lifecycle: life.lifecycle, revision: before.runtime!.sessionRevision + 1)
            #expect(!prior.context.recoverySync(in: prefix, prior: prior.latest, origin: prior.origin))
            if name == "replaced" {
                #expect(M3NativeAskEpisode.current(after) == M3NativeAskEpisode.current(prefix))
                #expect(M3NativeAskEpisode.current(after)?.startedAt == command.reading.wallTime && M3NativeAskEpisode.current(after)?.executionID != old.executionID)
            }
        }
        if name == "clear" {
            let rest = try #require(M3NativeAskEpisode.current(after))
            #expect(rest.kind == .rest && rest.executionID != old.executionID && rest.startedAt == f.clock.now)
            #expect(try a.restNumbers(for: rest.executionID)?.totalSeconds == 0)
        } else if name == "unproved" || name == "away" {
            #expect(publication.proof == nil && a.context.protection?.waiting == true)
            #expect(a.latest.lifecycleState?.mode == (name == "unproved" ? .unproved : .away))
        } else if name == "waiting" {
            #expect(M3NativeAskEpisode.current(after)?.executionID == old.executionID && a.context.protection?.waiting == true && publication.proof == nil)
        } else if name == "blocked" {
            let episode = try #require(a.context.protection?.episode)
            #expect(episode.origin.executionID == old.executionID && a.context.isRecoveryEpisode(episode.generationID))
        }
        #expect(a.context.recoverySync(in: after, prior: a.latest, origin: a.origin) == (name == "waiting"))
        try f.record(before, name: "settings-repair-before-" + name)
        try M3NativeWire.encode(oldFront).write(to: f.scope.directory.appending(path: "old-front-prefix.json"))
        try M3NativeWire.encode(oldLife).write(to: f.scope.directory.appending(path: "old-life-prefix.json"))
        try M3NativeWire.encode(receipt).write(to: f.scope.directory.appending(path: "settings-exact-receipt.json"))
        try readers(x, name: "settings-repair-" + name)
        if name == "waiting" {
            try at(f, 615); x.front.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
            let clear = try f.owner.receiveProtectionSources(), next = try #require(try M3NativeReceiptAuthority.audit(clear.snapshot)), rest = try #require(M3NativeAskEpisode.current(clear.snapshot))
            #expect(try rest.kind == .rest && rest.startedAt == f.clock.now && rest.executionID != old.executionID && next.restNumbers(for: rest.executionID)?.totalSeconds == 0)
            #expect(!next.context.recoverySync(in: clear.snapshot, prior: next.latest, origin: next.origin))
            try at(f, 616); _ = try f.owner.changeProtectedSettings(draft(x, identity: "com.example.later"))
            #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.executionID == rest.executionID)
            try readers(x, name: "settings-repair-waiting-cleared")
        }
        struct Evidence: Encodable { let name: String; let saves: Int; let originalOpening: UUID; let command: M3NativeSessionCommand; let receipt: M3NativeSessionReceipt; let retainedSync: Bool }
        try M3NativeWire.encode(Evidence(name: name, saves: count.value, originalOpening: old.executionID, command: command, receipt: receipt, retainedSync: name == "waiting"))
            .write(to: f.scope.directory.appending(path: "prefix-result.json"))
    }
    @Test("Lifecycle settings rollback and durable ACK preserve exact command, children and source buckets", arguments: ["beforeSave", "afterCommit"])
    func faults(_ phase: String) throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        try queueReplacement(x, "replaced")
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), oldFront = x.front.queuedFactsForTesting, oldLife = x.life.queuedFactsForTesting
        let count = SettingsRecoverySaveCount(), observer = saves(x, count); defer { NotificationCenter.default.removeObserver(observer) }
        f.repository.failNativeSessionForTesting(phase == "beforeSave" ? .beforeSave : .afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.producer.changeProtectedSettings(draft(x)) }
        let command = try #require(f.owner.unacknowledgedCommand), cut = try #require(command.settingsHandover)
        #expect(command.frontmostRequest?.facts == oldFront && command.lifecycleRequest?.facts == oldLife && !oldFront.isEmpty && !oldLife.isEmpty)
        #expect(x.front.oldFrozenFactsForTesting == oldFront && x.life.queuedFactsForTesting == oldLife)
        try M3NativeWire.encode(command).write(to: f.scope.directory.appending(path: "prefix-frozen-command.json"))
        let publication: M3NativeSessionOwner.Publication
        if phase == "beforeSave" {
            #expect(count.value == 0 && x.producer.state == .blocked && x.front.queuedFactsForTesting == [cut.baseline])
            try f.recordPreservation(before, bytes: bytes, name: "settings-prefix-beforeSave", command: command)
            publication = try f.owner.retry()
            #expect(publication.receipt?.operationID == command.operationID && count.value == 1 && f.owner.unacknowledgedCommand == nil)
            #expect(x.front.queuedFactsForTesting.isEmpty && x.life.queuedFactsForTesting.isEmpty)
        } else {
            let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes()
            let saved = try M3NativeWire.decode(M3NativeSessionReceipt.self, #require(committed.actionReceipts.first { $0.operationID == command.operationID }).resultData)
            #expect(count.value == 1)
            try at(f, 615); x.front.emitForTesting(bundleIdentifier: "com.example.later", reading: f.clock.read())
            x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
            let frontQueue = x.front.queuedFactsForTesting, lifeQueue = x.life.queuedFactsForTesting
            #expect(frontQueue.first == cut.baseline && frontQueue.count == 2 && lifeQueue.count == oldLife.count + 1)
            publication = try f.owner.retry()
            #expect(publication.receipt == saved && publication.proof == nil && count.value == 1 && f.owner.unacknowledgedCommand == nil)
            #expect(x.front.queuedFactsForTesting == Array(frontQueue.dropFirst()) && x.front.oldFrozenFactsForTesting == Array(frontQueue.dropFirst()))
            #expect(x.life.queuedFactsForTesting == Array(lifeQueue.dropFirst(oldLife.count)))
            try f.recordPreservation(committed, bytes: committedBytes, name: "settings-prefix-exact-ACK", command: command)
            for (name, facts) in [("before", frontQueue), ("after", x.front.queuedFactsForTesting)] { try M3NativeWire.encode(facts).write(to: f.scope.directory.appending(path: "ACK-front-" + name + ".json")) }
            try M3NativeWire.encode(lifeQueue).write(to: f.scope.directory.appending(path: "ACK-life-before.json"))
            try M3NativeWire.encode(x.life.queuedFactsForTesting).write(to: f.scope.directory.appending(path: "ACK-life-after.json"))
        }
        #expect(publication.receipt?.effects.retiredPoints.isEmpty == true)
        let a = try #require(try M3NativeReceiptAuthority.audit(publication.snapshot))
        #expect(!a.context.recoverySync(in: publication.snapshot, prior: a.latest, origin: a.origin))
        try f.record(before, name: "settings-repair-before-" + phase)
        try readers(x, name: "settings-repair-" + phase)
    }
}
final class SettingsRecoverySaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }; func increment() { lock.withLock { count += 1 } }
}
@MainActor private final class SettingsRecoveryPrefixScheduler: RuntimeWakeScheduling {
    final class Handle: RuntimeWakeCancellation { func cancel() {} }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation { Handle() }
}
#endif
