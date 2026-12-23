#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Protected settings finite coverage repair", .serialized) @MainActor
struct M3NativeProtectedSettingsTerminalTests {
    typealias Rig = M3NativeProtectedTerminalTests.Prepared
    func prepare(_ mode: M3NativeProtectedMode = .automatic, pending: Bool = false) throws -> Rig {
        let x = try M3NativeProtectedTerminalTests().prepare(mode, startFocus: !pending)
        _ = try x.f.owner.prepareProtectedSettingsForTesting(bundleIdentifier: "com.example.protected")
        return x
    }
    func draft(_ x: Rig, _ mutation: M3NativeProtectedSettingsMutation = .remove("com.example.protected")) throws -> M3NativeProtectedSettingsChange {
        let v = try x.p.protectedSettingsVersion()
        return .init(mutation: mutation, expectedConfigurationRevision: v.configurationRevision,
            expectedConfigurationDigest: v.configurationDigest, expectedSettingsGeneration: v.settingsGeneration)
    }
    func move(_ x: Rig, offset: Double) throws -> Date {
        let h = try #require(try M3NativeReceiptAuthority.audit(x.f.repository.loadSnapshot())).origin.coverage.endsAt
        let next = h.addingTimeInterval(offset)
        x.f.clock.seconds += next.timeIntervalSince(x.f.clock.now); x.f.clock.now = next
        return h
    }
    func saves(_ x: Rig, _ count: SettingsTerminalSaveCount) -> NSObjectProtocol {
        let url = x.f.repository.storeURL
        return NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in
            guard let context = note.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator?.persistentStores.contains(where: { $0.url == url }) == true else { return }
            count.increment()
        }
    }
    func packet(_ x: Rig, _ name: String, _ count: SettingsTerminalSaveCount, reads: Int = 0) throws {
        let s = try x.f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        try x.f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        try x.f.record(s, name: name)
        let evidence = SettingsTerminalEvidence(name: name, state: String(describing: x.p.state), saves: count.value,
            reading: x.f.clock.read(), horizon: a.origin.coverage.endsAt, revision: s.runtime?.sessionRevision,
            openActual: s.runtime?.activeExecutionID, pendingOperation: x.f.owner.unacknowledgedCommand?.operationID,
            settingsGeneration: a.context.settingsGeneration, proofIssued: (try? x.f.owner.currentPublication())?.proof != nil,
            wakeIssued: x.p.nextWake != nil, activeHandles: x.scheduler.activeCount, deliveries: x.calls.calls, ownerReads: reads)
        try M3NativeWire.encode(evidence).write(to: x.f.scope.directory.appending(path: name + "-result.json"))
        print("SETTINGS_TERMINAL_PACKET:\(name):\(x.f.scope.directory.path)")
    }
    @Test("Already H+1 refuses before freezing; repeat, stale wake, source and no-op preserve history", arguments: [M3NativeProtectedMode.automatic, .ask], [false, true])
    func alreadyLate(_ mode: M3NativeProtectedMode, noOpFirst: Bool) throws {
        let x = try prepare(mode), f = x.f; defer { x.p.stop(); f.close() }
        let d = try draft(x), unchanged = try draft(x, .remove("com.example.absent"))
        let retained = try #require(try f.owner.currentPublication().proof), wake = try #require(x.p.nextWake)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), old = try #require(M3NativeAskEpisode.current(before))
        _ = try move(x, offset: 1)
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        x.life.emitForTesting(interactivity: .confirmed, reading: f.clock.read())
        let front = x.source.queuedFactsForTesting, life = x.life.queuedFactsForTesting, callbacks = x.calls.calls
        let count = SettingsTerminalSaveCount(), observer = saves(x, count); defer { NotificationCenter.default.removeObserver(observer) }
        if noOpFirst {
            guard case .unchanged = try x.p.changeProtectedSettings(unchanged) else { Issue.record("Value query authored a root"); return }
            #expect(x.p.state == .needsCoverage && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        }
        for _ in 0..<2 { #expect(throws: M3NativeSessionError.missingCoverage) { _ = try x.p.changeProtectedSettings(d) } }
        x.p.deadlineFired(wake); x.p.sourceDidChange(); x.p.reconcile()
        guard case .unchanged = try x.p.changeProtectedSettings(unchanged) else { Issue.record("Exhausted no-op authored a root"); return }
        #expect(x.p.state == .needsCoverage && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        #expect(f.owner.unacknowledgedCommand == nil && count.value == 0 && x.calls.calls == callbacks)
        #expect(x.source.queuedFactsForTesting == front && x.source.oldFrozenFactsForTesting == front && x.life.queuedFactsForTesting == life)
        #expect(try !retained.admits(snapshot: before, storeURL: f.repository.storeURL))
        #expect(throws: (any Error).self) { _ = try f.owner.currentPublication() }
        #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.executionID == old.executionID && old.endedAt == nil)
        try f.recordPreservation(before, bytes: bytes, name: "settings-terminal-already-late-\(mode)-\(noOpFirst)")
        try M3NativeWire.encode(front).write(to: f.scope.directory.appending(path: "late-preserved-frontmost.json"))
        try M3NativeWire.encode(life).write(to: f.scope.directory.appending(path: "late-preserved-lifecycle.json"))
        try packet(x, "settings-terminal-already-late-\(mode)-\(noOpFirst)", count)
    }
    @Test("Exact H closes owed Actual and Pending once without a settings mutation", arguments: ["auto-focus", "ask-pending"])
    func exactH(_ name: String) throws {
        let x = try prepare(name == "auto-focus" ? .automatic : .ask, pending: name == "ask-pending"), f = x.f
        defer { x.p.stop(); f.close() }
        let d = try draft(x), before = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(before))
        let old = try #require(M3NativeAskEpisode.current(before)), pending = try M3NativeAskEpisode.pending(before), callbacks = x.calls.calls
        let h = try move(x, offset: 0), count = SettingsTerminalSaveCount(), observer = saves(x, count)
        defer { NotificationCenter.default.removeObserver(observer) }
        let wake = x.p.nextWake
        guard case .unchanged = try x.p.changeProtectedSettings(draft(x, .remove("com.example.absent"))) else { Issue.record("Exact-H value query wrote"); return }
        #expect(x.p.nextWake == wake && count.value == 0)
        #expect(throws: M3NativeSessionError.missingCoverage) { _ = try x.p.changeProtectedSettings(d) }
        let after = try f.repository.loadSnapshot(), next = try #require(try M3NativeReceiptAuthority.audit(after))
        #expect(count.value == 1 && next.latest.ordinal == a.latest.ordinal + 1)
        #expect(after.runtime?.configuration == before.runtime?.configuration && next.context.settingsGeneration == a.context.settingsGeneration)
        #expect(after.actualIntervals.count == before.actualIntervals.count && after.actualIntervals.first(where: { $0.executionID == old.executionID })?.endedAt == h)
        let receipt = try M3NativeWire.decode(M3NativeSessionReceipt.self, #require(after.actionReceipts.first { $0.operationID == next.latest.command.operationID }).resultData)
        #expect(receipt.effects.newActuals.isEmpty && receipt.effects.retiredPoints.isEmpty && receipt.effects.protectedSettings == nil)
        #expect(try M3NativeAskEpisode.claims(after).count == M3NativeAskEpisode.claims(before).count)
        #expect(M3NativeAskEpisode.current(after) == nil && after.runtime?.activeExecutionID == nil)
        if let pending { #expect(try M3NativeAskEpisode.pending(after)?.generationID == pending.generationID && M3NativeAskEpisode.pending(after)?.status != .awaitingDecision) }
        #expect(x.p.state == .needsCoverage && f.owner.unacknowledgedCommand == nil && x.p.nextWake == nil && x.scheduler.activeCount == 0 && x.calls.calls == callbacks)
        let publication = try f.owner.reconcileProtectedRest()
        #expect(publication.proof == nil && publication.coverageExhausted && publication.receipt == nil)
        let bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.missingCoverage) { _ = try x.p.changeProtectedSettings(d) }
        x.p.reconcile(); x.p.sourceDidChange()
        #expect(count.value == 1)
        try f.recordPreservation(after, bytes: bytes, name: "settings-terminal-exact-H-repeat-" + name)
        try f.record(before, name: "settings-terminal-exact-H-before-" + name)
        try packet(x, "settings-terminal-exact-H-" + name, count)
    }
    @Test("H observation cannot authorize the ordinary owner's fresh H+0.001 command")
    func crossingOwner() throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let d = try draft(x), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let h = try move(x, offset: 0), box = TerminalClockBox(), count = SettingsTerminalSaveCount(), observer = saves(x, count)
        defer { NotificationCenter.default.removeObserver(observer) }
        f.owner.holdClockForTesting {
            box.reads += 1
            if box.reads == 2 { f.clock.now.addTimeInterval(0.001); f.clock.seconds += 0.001 }
            return f.clock.read()
        }
        #expect(throws: (any Error).self) { _ = try x.p.changeProtectedSettings(d) }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(command.operation == .protectedEpisode(.reconcile) && command.reading.wallTime > h && box.reads == 2)
        #expect(x.p.state == .blocked && x.p.nextWake == nil && x.scheduler.activeCount == 0 && count.value == 0)
        f.attachClock(); x.p.retry()
        #expect(f.owner.unacknowledgedCommand == command && x.p.state == .blocked && count.value == 0)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try x.p.changeProtectedSettings(d) }
        try f.recordPreservation(before, bytes: bytes, name: "settings-terminal-H-then-late-owner", command: command)
        try packet(x, "settings-terminal-H-then-late-owner", count, reads: box.reads)
    }
    @Test("Uncommitted settings pending at H and H+1 remains exact, including stage and later queue")
    func expiredPending() throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let d = try draft(x), noOp = try draft(x, .remove("com.example.absent"))
        x.source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), old = x.source.queuedFactsForTesting
        let count = SettingsTerminalSaveCount(), observer = saves(x, count); defer { NotificationCenter.default.removeObserver(observer) }
        f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.p.changeProtectedSettings(d) }
        let command = try #require(f.owner.unacknowledgedCommand), cut = try #require(command.settingsHandover)
        #expect(!old.isEmpty && command.frontmostRequest?.facts == old)
        _ = try move(x, offset: 0); x.source.emitForTesting(bundleIdentifier: "com.example.later", reading: f.clock.read())
        let queue = x.source.queuedFactsForTesting, life = x.life.queuedFactsForTesting
        #expect(queue.first == cut.baseline && queue.count == 2)
        for offset in [0.0, 1.0] {
            _ = try move(x, offset: offset)
            for request in [d, noOp] { #expect(throws: M3NativeSessionError.expiredCommand) { _ = try x.p.changeProtectedSettings(request) } }
            x.p.retry(); x.p.sourceDidChange()
            #expect(x.p.state == .blocked && f.owner.unacknowledgedCommand == command && count.value == 0)
            #expect(x.source.oldFrozenFactsForTesting == old && x.source.queuedFactsForTesting == queue && x.life.queuedFactsForTesting == life)
            #expect(x.p.nextWake == nil && x.scheduler.activeCount == 0)
        }
        try f.recordPreservation(before, bytes: bytes, name: "settings-terminal-expired-pending", command: command)
        try M3NativeWire.encode(old).write(to: f.scope.directory.appending(path: "pending-old-prefix.json"))
        try M3NativeWire.encode(queue).write(to: f.scope.directory.appending(path: "pending-staged-queue.json"))
        try packet(x, "settings-terminal-expired-pending", count)
    }
    @Test("Saved settings ACK after H consumes only frozen prefixes and cut; stop after ACK stays terminal", arguments: [false, true])
    func lostACK(_ stopAfterACK: Bool) throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let d = try draft(x)
        x.source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        let old = x.source.queuedFactsForTesting, oldLife = x.life.queuedFactsForTesting, callbacks = x.calls.calls
        let count = SettingsTerminalSaveCount(), observer = saves(x, count); defer { NotificationCenter.default.removeObserver(observer) }
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.p.changeProtectedSettings(d) }
        let command = try #require(f.owner.unacknowledgedCommand), cut = try #require(command.settingsHandover)
        let committed = try f.repository.loadSnapshot(), bytes = try f.bytes(), saved = try M3NativeWire.decode(M3NativeSessionReceipt.self, #require(committed.actionReceipts.first { $0.operationID == command.operationID }).resultData)
        #expect(count.value == 1 && command.frontmostRequest?.facts == old && !old.isEmpty && command.lifecycleRequest?.facts == oldLife && oldLife.isEmpty)
        _ = try move(x, offset: 1)
        x.source.emitForTesting(bundleIdentifier: "com.example.later", reading: f.clock.read())
        x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read())
        let queue = x.source.queuedFactsForTesting, lifecycleQueue = x.life.queuedFactsForTesting
        #expect(queue.first == cut.baseline && queue.count == 2 && lifecycleQueue.count == oldLife.count + 1)
        x.source.revokeForTesting()
        let box = TerminalClockBox()
        f.owner.holdClockForTesting {
            box.reads += 1
            if box.reads == 2 {
                if stopAfterACK { x.p.stop() } else { x.p.sourceDidChange() }
            }
            return f.clock.read()
        }
        x.p.retry(); f.attachClock()
        #expect(box.reads == 2 && f.owner.unacknowledgedCommand == nil && x.p.lastReceipt == saved)
        #expect(x.p.state == (stopAfterACK ? .stopped : .needsCoverage) && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        #expect(x.source.queuedFactsForTesting == Array(queue.dropFirst()) && x.source.oldFrozenFactsForTesting == Array(queue.dropFirst()))
        #expect(x.life.queuedFactsForTesting == Array(lifecycleQueue.dropFirst(oldLife.count)))
        #expect(count.value == 1 && x.calls.calls == callbacks)
        x.p.reconcile(); x.p.sourceDidChange(); x.p.retry()
        #expect(count.value == 1 && x.calls.calls == callbacks && f.owner.unacknowledgedCommand == nil)
        try f.recordPreservation(committed, bytes: bytes, name: "settings-terminal-lost-ACK-\(stopAfterACK)", command: command)
        for (name, facts) in [("old", old), ("before", queue), ("after", x.source.queuedFactsForTesting)] {
            try M3NativeWire.encode(facts).write(to: f.scope.directory.appending(path: "late-ACK-frontmost-" + name + ".json"))
        }
        try M3NativeWire.encode(lifecycleQueue).write(to: f.scope.directory.appending(path: "late-ACK-lifecycle-before.json"))
        try M3NativeWire.encode(x.life.queuedFactsForTesting).write(to: f.scope.directory.appending(path: "late-ACK-lifecycle-after.json"))
        try M3NativeWire.encode(saved).write(to: f.scope.directory.appending(path: "late-ACK-exact-receipt.json"))
        try packet(x, "settings-terminal-lost-ACK-\(stopAfterACK)", count, reads: box.reads)
    }
    @Test("Stop during final settings reading refuses without freezing or consuming evidence")
    func stopAtReading() throws {
        let x = try prepare(), f = x.f; defer { x.p.stop(); f.close() }
        let d = try draft(x), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        _ = try move(x, offset: 1)
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        let front = x.source.queuedFactsForTesting, life = x.life.queuedFactsForTesting
        let box = TerminalClockBox(), count = SettingsTerminalSaveCount(), observer = saves(x, count)
        defer { NotificationCenter.default.removeObserver(observer) }
        f.owner.holdClockForTesting { box.reads += 1; x.p.stop(); return f.clock.read() }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.p.changeProtectedSettings(d) }
        f.attachClock()
        #expect(box.reads == 1 && x.p.state == .stopped && f.owner.unacknowledgedCommand == nil && count.value == 0)
        #expect(x.source.queuedFactsForTesting == front && x.life.queuedFactsForTesting == life && x.p.nextWake == nil && x.scheduler.activeCount == 0)
        try f.recordPreservation(before, bytes: bytes, name: "settings-terminal-stop-reading")
        try packet(x, "settings-terminal-stop-reading", count, reads: box.reads)
    }
}
final class SettingsTerminalSaveCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
private struct SettingsTerminalEvidence: Codable {
    let name: String; let state: String; let saves: Int; let reading: ClockReading; let horizon: Date
    let revision: Int?; let openActual: UUID?; let pendingOperation: UUID?; let settingsGeneration: UUID?
    let proofIssued: Bool; let wakeIssued: Bool; let activeHandles: Int; let deliveries: Int; let ownerReads: Int
}
#endif
