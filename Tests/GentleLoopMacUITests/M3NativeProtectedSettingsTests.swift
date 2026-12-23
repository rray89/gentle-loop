#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Private native protected settings service", .serialized) @MainActor
struct M3NativeProtectedSettingsTests {
    let h = M3NativeAskEpisodeTests()
    let protected = M3NativeProtectedRestTests()
    struct Rig {
        let f: NativeSessionFixture
        let life: M3NativeLifecycleSource
        let source: M3NativeFrontmostSource
        let producer: M3NativeAskProducer
        let scheduler: AutomaticScheduler
    }
    func prepare(_ mode: M3NativeProtectedMode = .automatic, bundle: String? = "com.example.protected",
                 empty: Bool = false, running: Bool = false) throws -> Rig {
        let f = try empty ? h.fixture(h.chain) : protected.fixture(mode)
        let life: M3NativeLifecycleSource, source: M3NativeFrontmostSource
        if empty {
            // The mutation contract deliberately refuses noncanonical bytes.
            // Establish canonical input before the immutable origin exists.
            let store = M3GentleLoopConfigurationStore(repository: f.repository)
            try store.replaceForReset(#require(try store.load()))
            life = try h.enroll(f); try h.at(f, 610); _ = try f.owner.reconcileAskEpisode()
            if running { _ = try f.owner.applyPendingAction(.start(M3NativePendingToken(try h.pending(f)))) }
            source = try f.owner.prepareProtectedSettingsForTesting(bundleIdentifier: bundle)
        } else {
            (life, source) = try protected.enroll(f, mode: mode, bundle: bundle)
            _ = try f.owner.prepareProtectedSettingsForTesting(bundleIdentifier: bundle)
        }
        let scheduler = AutomaticScheduler()
        let recorder: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult = { .init(claimID: $0.claimID, notification: .denied, companion: .recorded) }
        let producer = try mode == .automatic && !empty
            ? M3NativeAskProducer.makeAutomaticForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
            : M3NativeAskProducer.makeIsolatedForTesting(repository: f.repository, owner: f.owner, clock: { f.clock.read() }, scheduler: scheduler, recorder: recorder)
        producer.reconcile(); return .init(f: f, life: life, source: source, producer: producer, scheduler: scheduler)
    }
    func draft(_ x: Rig, _ mutation: M3NativeProtectedSettingsMutation) throws -> M3NativeProtectedSettingsChange {
        let v = try x.producer.protectedSettingsVersion()
        return .init(mutation: mutation, expectedConfigurationRevision: v.configurationRevision,
            expectedConfigurationDigest: v.configurationDigest, expectedSettingsGeneration: v.settingsGeneration)
    }
    func change(_ x: Rig, _ mutation: M3NativeProtectedSettingsMutation) throws -> M3NativeSessionOwner.Publication {
        guard case let .changed(value) = try x.producer.changeProtectedSettings(draft(x, mutation)) else { throw M3NativeSessionError.invalidJournal }
        return value
    }
    func readers(_ x: Rig, _ name: String) throws {
        let f = x.f, s = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(s))
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(s)
        #expect(M3NativeRecoveryReader.advice(for: s, at: f.clock.read()) == .recoveryRequired)
        _ = try M3NativeTemporalFrontier.current(s, prior: a.latest, at: f.clock.now, context: a.context)
        _ = try M3NativeTemporalFrontier.boundary(s, prior: a.latest, context: a.context)
        _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(s))
        try f.record(s, name: "settings-" + name)
        print("SETTINGS_PACKET:\(name):\(f.scope.directory.path)")
    }
    @Test("Current Remove preserves the historical latch and requires 4.999/5.000 qualified seconds")
    func removeCurrent() throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        try h.at(f, 610); x.producer.reconcile()
        let initial = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(initial))
        try h.at(f, 611)
        let removed = try change(x, .remove("com.example.protected")), next = try #require(try M3NativeReceiptAuthority.audit(removed.snapshot))
        #expect(next.origin == a.origin && next.context.effectiveProtection?.selectedIDs == [])
        #expect(next.context.protection?.source?.latch == "com.example.protected")
        #expect(next.context.protection?.source?.causalFactID == a.context.protection?.source?.causalFactID)
        #expect(next.context.protection?.source?.latchAt == a.context.protection?.source?.latchAt)
        #expect(next.context.protection?.source?.run?.start == f.clock.read())
        #expect(removed.receipt?.effects.protectedSettings?.child.beforeConfiguration == initial.runtime?.configuration)
        #expect(removed.receipt?.effects.revisionOwners.contains(removed.receipt!.effects.protectedSettings!.child.operationID) == true)
        try h.at(f, 611, second: 4.999); x.producer.reconcile()
        #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.kind == .focus)
        try h.at(f, 611, second: 5); x.producer.reconcile()
        #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.kind == .rest)
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        try readers(x, "remove-current-five")
    }
    @Test("Neutral Remove holds latch; other bridge keeps its 4s identity; readd and unknown reset", arguments: ["neutral", "bridge", "readd", "unknown", "barrier"])
    func cutClassification(_ mode: String) throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        try h.at(f, 610); x.producer.reconcile()
        try h.at(f, 611); x.source.emitForTesting(bundleIdentifier: mode == "neutral" ? "com.gentleloop.mac" : "com.example.other", reading: f.clock.read()); x.producer.sourceDidChange()
        let oldRun = try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())?.context.protection?.source?.run
        try h.at(f, 611, second: 4)
        if mode == "unknown" { x.source.emitForTesting(bundleIdentifier: nil, reading: f.clock.read()) }
        if mode == "barrier" { x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: f.clock.read()) }
        let mutation: M3NativeProtectedSettingsMutation = mode == "readd" ? .add(.init(bundleIdentifier: "com.example.other", displayName: "Other now protected")) : .remove("com.example.protected")
        let result = try change(x, mutation), a = try #require(try M3NativeReceiptAuthority.audit(result.snapshot))
        if mode == "bridge" {
            #expect(a.context.protection?.source?.run?.id == oldRun?.id && a.context.protection?.source?.run?.start == oldRun?.start)
            #expect(a.context.protection?.source?.run?.firstSequence == 1)
            try h.at(f, 611, second: 5); x.producer.reconcile()
            #expect(try M3NativeAskEpisode.current(f.repository.loadSnapshot())?.kind == .rest)
        } else {
            #expect(a.context.protection?.source?.run == nil)
            #expect(a.context.protection?.source?.latch != nil)
            if mode == "unknown" || mode == "barrier" { #expect(result.proof == nil) }
        }
        try readers(x, "classification-" + mode)
    }
    @Test("Empty origin adopts genuine Pending but leaves running Rest intact", arguments: [false, true])
    func emptyAdoption(_ running: Bool) throws {
        let x = try prepare(.ask, bundle: "com.example.new", empty: true, running: running), f = x.f; defer { x.producer.stop(); f.close() }
        let before = try f.repository.loadSnapshot(), original = try #require(try M3NativeReceiptAuthority.audit(before)), p = try h.pending(f)
        try h.at(f, 611)
        let result = try change(x, .add(.init(bundleIdentifier: "COM.Example.New", displayName: "New display metadata")))
        let a = try #require(try M3NativeReceiptAuthority.audit(result.snapshot))
        #expect(a.origin == original.origin && a.origin.protectedEnrollment == nil)
        #expect(a.context.effectiveProtection?.mode == .ask && a.context.effectiveProtection?.selectedIDs == ["com.example.new"])
        #expect(a.latest.command.frontmostRequest == nil && a.context.protection?.source?.run == nil)
        #expect(result.snapshot.runtime?.activeExecutionID == before.runtime?.activeExecutionID)
        if !running {
            let next = try h.pending(f)
            #expect(next.generationID == p.generationID && next.createdAt == p.createdAt)
            #expect(next.askFirst?.initialBoundary == p.askFirst?.initialBoundary && next.askFirst?.finalRetryAt == p.askFirst?.finalRetryAt)
            #expect(next.askFirst?.promptState != .visible && a.context.protection?.episode?.pendingGenerationID == p.generationID)
        } else { #expect(a.context.protection?.episode == nil && M3NativeAskEpisode.current(result.snapshot)?.kind == .rest) }
        try readers(x, "empty-adoption-\(running)")
    }
    @Test("No-change validates expectations and preserves bytes, queue and wake; stale drafts and duplicate Add refuse")
    func noChange() throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        let d = try draft(x, .remove("com.example.absent")), before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let wake = x.producer.nextWake, handles = x.scheduler.handles.count, queue = x.source.queuedFactsForTesting
        guard case .unchanged = try x.producer.changeProtectedSettings(d) else { Issue.record("no-change wrote a root"); return }
        #expect(x.producer.nextWake == wake && x.scheduler.handles.count == handles && x.source.queuedFactsForTesting == queue)
        try f.recordPreservation(before, bytes: bytes, name: "settings-no-change")
        _ = try change(x, .add(.init(bundleIdentifier: "com.example.second", displayName: "Second")))
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try x.producer.changeProtectedSettings(d) }
        #expect(throws: ProtectedApplicationSelectionError.duplicate) { _ = try x.producer.changeProtectedSettings(draft(x, .add(.init(bundleIdentifier: "COM.EXAMPLE.SECOND", displayName: "Duplicate")))) }
        #expect(f.owner.unacknowledgedCommand == nil)
        try readers(x, "no-change")
    }
    @Test("Last Remove remains sticky, later Add fences old controls and keeps extension C/U")
    func stickyAndExtension() throws {
        let x = try prepare(.ask, bundle: "com.example.other"), f = x.f; defer { x.producer.stop(); f.close() }
        try h.at(f, 610); x.producer.reconcile(); let token = try #require(try f.owner.pendingToken()); try h.at(f, 611); try x.producer.action(.start(token))
        let controls = try #require(try x.producer.askRestControls()); try x.producer.restAction(.extend(token: controls.token, seconds: 60))
        let old = try #require(try x.producer.askRestControls())
        _ = try change(x, .remove("com.example.protected"))
        #expect(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())?.context.effectiveProtection?.selectedIDs == [])
        let fresh = try #require(try x.producer.askRestControls())
        #expect(fresh.token.executionID == old.token.executionID && fresh.numbers == old.numbers && fresh.token.expectedSettingsGeneration != nil)
        // Refusal freezes its command, so prove stale-token rejection through
        // pure derivation and keep this live owner for the next genuine action.
        let before = try f.repository.loadSnapshot(), a = try #require(try M3NativeReceiptAuthority.audit(before))
        var command = try M3NativeWire.decode(M3NativeSessionCommand.self, try M3NativeWire.encode(a.latest.command))
        var object = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(command)) as? [String: Any])
        object["operationID"] = UUID().uuidString
        object["operation"] = try JSONSerialization.jsonObject(with: M3NativeWire.encode(M3NativeSessionOperation.protectedEpisode(.restAction(.extend(token: old.token, seconds: 60)))))
        object["expectedRevision"] = before.runtime!.sessionRevision; object["expectedStateDigest"] = try M3NativeReceiptAuthority.stateDigest(before); object["previousCommitDigest"] = a.latestDigest
        object.removeValue(forKey: "settingsHandover"); object["expectedSettingsGeneration"] = a.context.settingsGeneration!.uuidString
        object["frontmostRequest"] = try JSONSerialization.jsonObject(with: M3NativeWire.encode(x.source.freeze(includeFacts: false)))
        command = try M3NativeWire.decode(M3NativeSessionCommand.self, JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.derive(command, origin: a.origin, before: before, prior: a.latest, context: a.context) }
        try x.producer.restAction(.extend(token: fresh.token, seconds: 300))
        #expect(try x.producer.askRestControls()?.numbers.totalSeconds == 360)
        _ = try change(x, .add(.init(bundleIdentifier: "com.example.third", displayName: "Third")))
        #expect(try x.producer.askRestControls()?.numbers.totalSeconds == 360)
        try readers(x, "sticky-extension")
    }
    @Test("Every config/runtime child and before-save failure rolls back; exact retry and lost ACK preserve queues", arguments: ["children", "beforeSave", "afterCommit", "expired", "revoked"])
    func atomic(_ phase: String) throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        try h.at(f, 610); x.producer.reconcile(); try h.at(f, 611)
        x.source.emitForTesting(bundleIdentifier: "com.example.protected", reading: f.clock.read())
        // This old frozen request is nonempty and remains a separate bucket.
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes(), oldQueue = x.source.queuedFactsForTesting
        f.repository.failNativeSessionForTesting(phase == "afterCommit" ? .afterCommit : phase == "beforeSave" ? .beforeSave : .beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.producer.changeProtectedSettings(draft(x, .remove("com.example.protected"))) }
        let command = try #require(f.owner.unacknowledgedCommand), cut = try #require(command.settingsHandover)
        #expect(command.frontmostRequest?.facts == oldQueue && x.source.oldFrozenFactsForTesting == oldQueue)
        try M3NativeWire.encode(command).write(to: f.scope.directory.appending(path: "settings-frozen-\(phase).json"))
        if phase != "afterCommit" {
            try f.recordPreservation(before, bytes: bytes, name: "settings-rollback-" + phase, command: command)
            if phase == "children" {
                let a = try #require(try M3NativeReceiptAuthority.audit(before))
                let d = try M3NativeReceiptAuthority.derive(command, origin: a.origin, before: before, prior: a.latest, context: a.context)
                for child in d.receipt.effects.children {
                    f.repository.failNativeSessionForTesting(.afterOwnedChild(child.operationID))
                    #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.retry() }
                    try f.recordPreservation(before, bytes: bytes, name: "settings-child-" + child.operationID.uuidString, command: command)
                }
            }
            if phase == "expired" || phase == "revoked" {
                if phase == "expired" { try h.at(f, 611, second: 1) } else { x.source.revokeForTesting() }
                #expect(throws: (any Error).self) { _ = try f.owner.retry() }
                #expect(f.owner.unacknowledgedCommand == command)
                try f.recordPreservation(before, bytes: bytes, name: "settings-blocked-" + phase, command: command)
                return
            }
        } else {
            let committed = try f.repository.loadSnapshot(), committedBytes = try f.bytes()
            try h.at(f, 611, second: 1); x.source.emitForTesting(bundleIdentifier: "com.example.later", reading: f.clock.read())
            let newQueue = x.source.queuedFactsForTesting
            #expect(newQueue.first == cut.baseline && newQueue.count == 2)
            x.producer.stop(); x.source.revokeForTesting()
            let ack = try f.owner.retry()
            #expect(ack.receipt?.operationID == command.operationID && ack.proof == nil)
            #expect(x.source.queuedFactsForTesting == Array(newQueue.dropFirst()) && x.source.oldFrozenFactsForTesting == Array(newQueue.dropFirst()))
            try f.recordPreservation(committed, bytes: committedBytes, name: "settings-lost-ACK", command: command)
            try M3NativeWire.encode(newQueue).write(to: f.scope.directory.appending(path: "settings-new-bucket-before-ACK.json"))
            try M3NativeWire.encode(x.source.queuedFactsForTesting).write(to: f.scope.directory.appending(path: "settings-new-bucket-after-ACK.json"))
            try readers(x, "lost-ACK"); return
        }
        let ack = try f.owner.retry()
        #expect(ack.receipt?.operationID == command.operationID && f.owner.unacknowledgedCommand == nil && x.source.queuedFactsForTesting.isEmpty)
        try readers(x, "atomic-" + phase)
    }
    @Test("Exact T/E/U and final read use the new list first", arguments: ["T", "E", "U", "finalT", "tracking", "H"])
    func boundaries(_ mode: String) throws {
        let x = try prepare(.ask, bundle: "com.example.other"), f = x.f; defer { x.producer.stop(); f.close() }
        if mode == "U" {
            try h.at(f, 610); x.producer.reconcile(); try x.producer.action(.start(#require(try f.owner.pendingToken())))
            try x.producer.restAction(.extend(token: #require(try x.producer.askRestControls()).token, seconds: 60))
        }
        try h.at(f, mode == "E" ? 630 : mode == "U" ? 631 : mode == "tracking" || mode == "H" ? 1020 : 610)
        if mode == "H" { f.clock.seconds += f.end.timeIntervalSince(f.clock.now); f.clock.now = f.end }
        if mode == "finalT" {
            try h.at(f, 609, second: 59)
            var once = false
            f.owner.holdClockForTesting {
                if !once { once = true; f.clock.now.addTimeInterval(1); f.clock.seconds += 1 }
                return f.clock.read()
            }
        }
        if mode == "H" || mode == "tracking" {
            #expect(throws: (any Error).self) { _ = try x.producer.changeProtectedSettings(draft(x, .add(.init(bundleIdentifier: "com.example.other", displayName: "At terminal")))) }
            #expect(f.owner.unacknowledgedCommand == nil)
            #expect(try f.owner.protectedSettingsVersion().settingsGeneration == nil)
        } else {
            let result = try change(x, .add(.init(bundleIdentifier: "com.example.other", displayName: "New at cut")))
            #expect(!result.receipt!.effects.newActuals.contains(where: { $0.kind == .rest }))
            #expect(try M3NativeReceiptAuthority.audit(result.snapshot)?.context.protection?.source?.category == .protected)
        }
        try readers(x, "boundary-" + mode)
    }
    @Test("Diagnostic: a final reading beyond finite H cannot borrow a new root authority")
    func beyondHorizonDiagnostic() throws {
        let x = try prepare(.ask, bundle: "com.example.other"), f = x.f; defer { x.producer.stop(); f.close() }
        let before = try f.repository.loadSnapshot(), beforeBytes = try M3NativeWire.encode(before)
        f.clock.seconds += f.end.timeIntervalSince(f.clock.now) + 1; f.clock.now = f.end.addingTimeInterval(1)
        let edit = try draft(x, .add(.init(bundleIdentifier: "com.example.other", displayName: "Late cut")))
        var error: String?
        do { _ = try x.producer.changeProtectedSettings(edit) } catch let value { error = String(describing: value) }
        #expect(error != nil)
        let after = try f.repository.loadSnapshot()
        #expect(try M3NativeWire.encode(after) == beforeBytes)
        #expect(try f.owner.protectedSettingsVersion().settingsGeneration == nil)
        let diagnostic = "late reading=\(f.clock.now); H=\(f.end); error=\(error ?? "none"); existing active=\(after.runtime!.activeExecutionID?.uuidString ?? "nil"); closure settled=false\n"
        try Data(diagnostic.utf8).write(to: f.scope.directory.appending(path: "settings-beyond-H-authority-gap.txt"))
        if let command = f.owner.unacknowledgedCommand { try M3NativeWire.encode(command).write(to: f.scope.directory.appending(path: "settings-beyond-H-frozen-closure-command.json")) }
        try f.repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(after)
        try f.record(after, name: "settings-beyond-H-diagnostic")
        print("SETTINGS_PACKET:beyond-H-diagnostic:\(f.scope.directory.path)")
    }
    @Test("A stale returned schedule handle is discarded when stop reenters settings processing")
    func stopReentry() throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        x.scheduler.onSchedule = { _ in x.producer.stop() }
        _ = try change(x, .add(.init(bundleIdentifier: "com.example.extra", displayName: "Extra")))
        #expect(x.producer.state == .stopped && x.scheduler.activeCount == 0 && x.producer.nextWake == nil)
        try readers(x, "stop-reentry")
    }
    @Test("Overlapping Away causes cannot clear a held latch through the settings old prefix")
    func overlappingAway() throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        try h.at(f, 610); x.producer.reconcile()
        try h.at(f, 611)
        x.life.emitForTesting(added: [.locked, .machineSleeping], interactivity: .unproved, reading: f.clock.read())
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        try h.at(f, 611, second: 1)
        x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: f.clock.read())
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        try h.at(f, 611, second: 6)
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        try h.at(f, 611, second: 7)
        x.life.emitForTesting(removed: [.machineSleeping], interactivity: .confirmed, reading: f.clock.read())
        x.source.emitForTesting(bundleIdentifier: "com.example.other", reading: f.clock.read())
        let result = try change(x, .add(.init(bundleIdentifier: "com.example.extra", displayName: "Extra")))
        let a = try #require(try M3NativeReceiptAuthority.audit(result.snapshot))
        #expect(a.context.protection?.source?.latch == "com.example.protected")
        #expect(a.context.protection?.source?.run?.start == f.clock.read())
        try readers(x, "overlapping-away")
    }
    @Test("Empty Auto adoption keeps a genuine manual Rest and its extension chain")
    func emptyAutomaticManual() throws {
        let f = try M3NativeAutomaticTests().fixture(h.chain); defer { f.close() }
        let store = M3GentleLoopConfigurationStore(repository: f.repository)
        try store.replaceForReset(#require(try store.load()))
        _ = try h.enroll(f)
        let scheduler = AutomaticScheduler()
        let p = try M3NativeAutomaticTests().producer(f, scheduler: scheduler); defer { p.stop() }
        p.reconcile(); try p.manual(.manualRest)
        _ = try f.owner.prepareProtectedSettingsForTesting(bundleIdentifier: "com.example.manual")
        let original = try #require(try p.restControls())
        let version = try p.protectedSettingsVersion()
        _ = try p.changeProtectedSettings(.init(mutation: .add(.init(bundleIdentifier: "COM.Example.Manual", displayName: "Manual protection")),
            expectedConfigurationRevision: version.configurationRevision, expectedConfigurationDigest: version.configurationDigest,
            expectedSettingsGeneration: version.settingsGeneration))
        let fresh = try #require(try p.restControls())
        #expect(fresh.numbers == original.numbers && fresh.expectedSettingsGeneration != nil)
        try p.extendRest(by: 60, expectedSettingsGeneration: fresh.expectedSettingsGeneration)
        #expect(try p.restControls()?.numbers.totalSeconds == 60 && p.state == .ready)
        // The saved list and manual arithmetic remain strict reader facts.
        let snapshot = try f.repository.loadSnapshot()
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot); try f.repository.validate()
        try f.record(snapshot, name: "settings-empty-auto-manual")
        print("SETTINGS_PACKET:empty-auto-manual:\(f.scope.directory.path)")
    }
    @Test("Noncanonical schema 3 and normalized schema 2 are refused as mutation input")
    func unsupportedConfiguration() throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        let bytes = try f.repository.loadSnapshot().runtime!.configuration, configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, bytes)
        let v = try x.producer.protectedSettingsVersion()
        for version in [2, 3] {
            var object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            object["schemaVersion"] = version
            if version == 2 { object.removeValue(forKey: "protectedApplications") }
            var raw = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            if version == 3 { raw.append(Data("\n".utf8)) }
            let change = M3NativeProtectedSettingsChange(mutation: .add(.init(bundleIdentifier: "com.example.extra", displayName: "Extra")),
                expectedConfigurationRevision: configuration.revision, expectedConfigurationDigest: M3NativeWire.digest(raw), expectedSettingsGeneration: v.settingsGeneration)
            #expect(throws: M3NativeSessionError.unsupportedInput) { _ = try M3NativeProtectedSettings.successor(change, configuration: raw, generation: v.settingsGeneration) }
            try raw.write(to: f.scope.directory.appending(path: "settings-unsupported-schema-\(version).json"))
        }
        try readers(x, "unsupported-configuration")
    }
    @Test("One settings root owns one outer save with exact ordered revision ownership")
    func oneSave() throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        try h.at(f, 610); x.producer.reconcile(); try h.at(f, 611)
        let before = try f.repository.loadSnapshot(), original = try #require(try M3NativeReceiptAuthority.audit(before))
        let count = SettingsSaveCounter()
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { _ in count.increment() }
        defer { NotificationCenter.default.removeObserver(observer) }
        guard case let .changed(result) = try f.owner.changeProtectedSettings(draft(x, .remove("com.example.protected"))), let receipt = result.receipt else { throw M3NativeSessionError.invalidJournal }
        #expect(count.value == 1)
        let a = try #require(try M3NativeReceiptAuthority.audit(result.snapshot)), child = try #require(receipt.effects.protectedSettings?.child)
        #expect(a.latest.ordinal == original.latest.ordinal + 1 && child.sessionRevision == child.expectedSessionRevision + 1)
        #expect(receipt.revision == before.runtime!.sessionRevision + receipt.effects.revisionOwners.count)
        for (index, owner) in receipt.effects.revisionOwners.enumerated() { #expect(a.revisionOwners[before.runtime!.sessionRevision + index + 1] == owner) }
        let packet = f.scope.directory.appending(path: "settings-one-save-count.txt")
        try Data("outer saves=\(count.value); root=\(receipt.operationID); config child=\(child.operationID)\n".utf8).write(to: packet)
        try readers(x, "one-save")
    }
    @Test("Forged baseline/config/generation/handover/child and known malformed namespaces fail all readers", arguments: ["baseline", "successor", "generation", "source", "child", "namespace"])
    func forged(_ mode: String) throws {
        let x = try prepare(), f = x.f; defer { x.producer.stop(); f.close() }
        _ = try change(x, .add(.init(bundleIdentifier: "com.example.extra", displayName: "Extra")))
        let original = try f.repository.loadSnapshot()
        var object = try #require(try JSONSerialization.jsonObject(with: M3NativeWire.encode(original)) as? [String: Any])
        var events = object["actionEvents"] as! [[String: Any]]
        let index = try #require(events.firstIndex { $0["kind"] as? String == M3NativeWire.commitKind && (try? M3NativeWire.decode(M3NativeSessionCommit.self, Data(base64Encoded: $0["payload"] as! String)!))?.command.isProtectedSettings == true })
        var frame = try #require(try JSONSerialization.jsonObject(with: Data(base64Encoded: events[index]["payload"] as! String)!) as? [String: Any])
        var command = frame["command"] as! [String: Any]
        if mode == "baseline" {
            var operation = command["operation"] as! [String: Any], setting = operation["protectedSettings"] as! [String: Any], change = setting["_0"] as! [String: Any]
            change["baselineConfiguration"] = Data("forged baseline".utf8).base64EncodedString(); setting["_0"] = change; operation["protectedSettings"] = setting; command["operation"] = operation
        } else if mode == "generation" { command["expectedSettingsGeneration"] = UUID().uuidString }
        else if mode == "source" {
            var handover = command["settingsHandover"] as! [String: Any], reg = handover["registration"] as! [String: Any]; reg["incarnation"] = UUID().uuidString; handover["registration"] = reg; command["settingsHandover"] = handover
        } else if mode == "successor" {
            var runtime = object["runtime"] as! [String: Any]; runtime["configuration"] = original.runtime!.configuration.dropLast().base64EncodedString(); object["runtime"] = runtime
        } else if mode == "child" {
            let childIndex = try #require(events.firstIndex { $0["kind"] as? String == M3NativeProtectedSettingsChild.eventKind }); events[childIndex]["payload"] = Data("{}".utf8).base64EncodedString()
        } else { events.append(["eventID": UUID().uuidString, "idempotencyKey": UUID().uuidString, "occurredAt": f.clock.now.timeIntervalSinceReferenceDate, "kind": M3NativeProtectedSettingsChild.eventKind, "payload": Data("{broken".utf8).base64EncodedString()]) }
        frame["command"] = command; events[index]["payload"] = try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]).base64EncodedString(); object["actionEvents"] = events
        let forged = try M3NativeWire.decode(M3DataSnapshot.self, JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(forged) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(forged) }
        if case .blocked = M3NativeRecoveryReader.advice(for: forged, at: f.clock.read()) {} else { Issue.record("forged recovery admitted") }
        #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: forged, reading: f.clock.read(), storeURL: f.repository.storeURL, context: f.context(original)) }
        try f.record(forged, name: "settings-forged-" + mode)
        try readers(x, "forged-control-" + mode)
    }
}
private final class SettingsSaveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
#endif
