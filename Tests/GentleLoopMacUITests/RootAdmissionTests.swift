import CoreData
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 managed root admission", .serialized)
struct RootAdmissionTests {
    private let now = Date(timeIntervalSince1970: 1_789_344_000)

    #if DEBUG
    @Test("Fresh bootstrap marker failure detaches SQLite and permits a same-owner retry")
    func freshMarkerFailureDetaches() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        defer { try? owner.close() }
        let marker = f.root.appending(path: M3DataBootstrap.authorityMarkerFilename)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            _ = try M3DataBootstrap.open(dataRootURL: f.root, now: now,
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init,
                fault: .beforeFreshAuthorityMarker {
                    // The real atomic marker write fails only AFTER SQLite attached.
                    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                }, admission: owner)
        }
        let attachmentURL = f.root.appending(path: StorageRootAdmission.namespace).appending(path: "attachments.lock")
        let descriptor = Darwin.open(attachmentURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { Darwin.close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        flock(descriptor, LOCK_UN)

        // Creation ownership is still required; this does not adopt an abandoned root.
        try FileManager.default.removeItem(at: marker)
        let retry = try opened(f.root, owner)
        #expect(try version(retry.storeURL) == ["M3DataV3"])
        try retry.shutdown()
        try owner.close() // Detects a leaked first attachment even if the retry closed.
        let nextOwner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let reopened = try opened(f.root, nextOwner)
        try reopened.shutdown(); try nextOwner.close()
    }
    #endif

    @Test("Proposal files require the actual managed root permit and preserve legacy authority")
    func proposalFileAdmission() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        defer { try? repository.shutdown(); try? owner.close() }
        let proposals = f.root.appending(path: "selected-day-plans-v1/proposals")
        let store = FilePlanProposalStore(rootURL: proposals)
        let id = UUID(), absent = UUID(), bytes = Data("owned proposal".utf8)
        try FileManager.default.createDirectory(at: proposals, withIntermediateDirectories: true)
        try bytes.write(to: proposals.appending(path: "proposal-\(id.uuidString.lowercased()).json"))
        let before = try f.tree()
        #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try store.load(id: id) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try store.load(id: absent) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { try store.save(Data(), id: id) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { try store.remove(id: id) }
        try StorageRootAdmission.withCall(at: f.root, admission: owner) { _ throws -> Void in
            #expect(try store.load(id: id) == bytes)
            #expect(try store.load(id: absent) == nil)
            #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) { try store.save(Data(), id: id) }
            #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) { try store.remove(id: id) }
        }
        #expect(try f.tree() == before)

        let legacy = FilePlanProposalStore(rootURL: f.parent.appending(path: "legacy/plans/proposals"))
        #expect(try legacy.load(id: id) == nil)
        try legacy.save(bytes, id: id)
        #expect(try legacy.load(id: id) == bytes)
        try legacy.remove(id: id)
        #expect(try legacy.load(id: id) == nil)
    }

    @Test("Only exclusively created roots use V3; legacy ordinary opening remains supported")
    func creationAndLegacy() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        defer { try? repository.shutdown(); try? owner.close() }
        #expect(try version(repository.storeURL) == ["M3DataV3"])
        #expect(throws: StorageRootAdmissionError.busy) { _ = try StorageRootAdmission.join(at: f.root, role: .application) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try CoreDataM3DataRepository.open(storeURL: repository.storeURL) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try opened(f.root, nil) }
        try repository.shutdown(); try repository.shutdown(); try owner.close()
        let next = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let reopened = try opened(f.root, next); try reopened.shutdown(); try next.close()

        let legacy = f.parent.appending(path: "legacy")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
        #expect(try StorageRootAdmission.join(at: legacy, role: .application) == nil)
        let old = try opened(legacy, nil); defer { try? old.shutdown() }
        #expect(try version(old.storeURL) == ["M3DataV2"])
        #expect(throws: StorageRootAdmissionError.unsupportedLegacyMaintenance) { _ = try old.validateManagedRootProtocol(detaching: false) }
        #expect(try old.loadSnapshot() == M3DataSnapshot(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: []))
    }

    @Test("Protocol generation retires old adapters without detaching the canonical coordinator")
    func inPlaceGeneration() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let old = try opened(f.root, owner)
        let before = try old.loadSnapshot(), bytes = try Data(contentsOf: old.storeURL)
        let peerOwner = try #require(try StorageRootAdmission.join(at: f.root, role: .command))
        let peer = try opened(f.root, peerOwner)
        let next = try old.validateManagedRootProtocol(detaching: false)
        defer { try? next.shutdown(); try? next.rootAdmission?.close() }
        // Peer remains physically attached, but its old-generation requests
        // cannot use the newer root. Closing needs no new request stamp.
        #expect(throws: StorageRootAdmissionError.staleGeneration) { _ = try peer.loadSnapshot() }
        try peer.shutdown(); try peerOwner.close()
        #expect(next.rootAdmission?.stamp.generation == 2)
        #expect(try next.loadSnapshot() == before)
        #expect(try Data(contentsOf: next.storeURL) == bytes)
        #expect(throws: (any Error).self) { _ = try old.loadSnapshot() }
        let again = try next.validateManagedRootProtocol(detaching: false)
        defer { try? again.shutdown(); try? again.rootAdmission?.close() }
        #expect(again.rootAdmission?.stamp.generation == 3)
        #expect(try again.loadSnapshot() == before)
        #expect(try Data(contentsOf: again.storeURL) == bytes)
    }

    @Test("Replacement drain waits for actual peer detach and closes the old generation")
    func replacementDrain() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        let peerOwner = try #require(try StorageRootAdmission.join(at: f.root, role: .command))
        let peer = try opened(f.root, peerOwner)
        #expect(throws: StorageRootAdmissionError.busy) { _ = try repository.validateManagedRootProtocol(detaching: true) }
        #expect(throws: StorageRootAdmissionError.pending) { _ = try peer.loadSnapshot() }
        try peer.shutdown(); try peerOwner.close(); try owner.close()
        let recovery = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let next = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: repository.storeURL, admission: recovery)
        defer { try? next.shutdown(); try? next.rootAdmission?.close() }
        #expect(next.rootAdmission?.stamp.generation == 2)
        _ = try next.loadSnapshot()
    }

    @Test("Naked Core and auxiliary URLs reject before changing managed payload or directories")
    func fileBoundaries() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        defer { try? repository.shutdown(); try? owner.close() }
        let before = try f.tree()
        let plans = f.root.appending(path: "selected-day-plans-v1")
        #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try FileSelectedDayPlanStore.stageForReset(at: plans) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { try FileSelectedDayPlanStore.commitResetStage(at: plans) {} }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { try FileEntitlementLedgerStore(url: f.root.appending(path: "entitlement-v1.json")).save(.empty) }
        #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try FileSessionSnapshotStore(url: f.root.appending(path: "session-v1.json")).load() }
        #expect(try f.tree() == before)
        let config = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let progress = OnboardingProgress.fresh(configuration: config, launchAtLoginEnabled: false)
        #expect(try ResetRecoveryCoordinator.begin(in: f.root, configuration: config, onboardingProgress: progress, admission: owner))
        _ = try ResetRecoveryCoordinator.stageSelectedDayPlans(in: f.root, admission: owner)
        try ResetRecoveryCoordinator.commitSelectedDayPlanReset(in: f.root, admission: owner)
        #expect(!ResetRecoveryCoordinator.isPending(in: f.root))
    }

    @Test("Foreign context, reverse locks and stale readers fail without deadlock; another root remains usable")
    func lockOrderAndReader() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        defer { try? repository.shutdown(); try? owner.close() }
        let peer = try opened(f.root, owner); defer { try? peer.shutdown() }
        let reader = try M3RetentionInventoryReader(repository: repository)
        #expect(try reader.sample() == reader.sample())
        try repository.withHistoryAccess { _ in
            #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try peer.loadSnapshot() }
            #expect(throws: M3RetentionReaderError.nestedAuthorityLease) { _ = try reader.sample() }
        }
        let other = f.parent.appending(path: "other")
        let second = try #require(try StorageRootAdmission.join(at: other, role: .application))
        let independent = try opened(other, second)
        defer { try? independent.shutdown(); try? second.close() }
        _ = try StorageRootAdmission.withCall(at: f.root, admission: owner) { _ in
            try M3AuthorityLock.withLock(at: f.root) {
                #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try independent.loadSnapshot() }
            }
        }
        _ = try independent.loadSnapshot()
    }

    @Test("Unknown namespace, same-byte root replacement and failed creation never become ready")
    func identityAndUnknown() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        #expect(throws: StorageRootAdmissionError.invalidPair) { try owner.finishCreation(rootID: owner.stamp.rootID, epoch: 1) }
        let repository = try opened(f.root, owner)
        defer { try? repository.shutdown(); try? owner.close() }
        let unknown = f.root.appending(path: StorageRootAdmission.namespace).appending(path: "unknown")
        try Data("keep".utf8).write(to: unknown)
        #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try repository.loadSnapshot() }
        #expect(try Data(contentsOf: unknown) == Data("keep".utf8))
        try FileManager.default.removeItem(at: unknown)
        _ = try repository.loadSnapshot()
        let away = f.parent.appending(path: "original")
        try FileManager.default.moveItem(at: f.root, to: away)
        try FileManager.default.copyItem(at: away, to: f.root)
        defer { try? FileManager.default.removeItem(at: f.root); try? FileManager.default.moveItem(at: away, to: f.root) }
        #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try repository.loadSnapshot() }
    }

    @Test("Actual App bootstrap closes owner and checkpoint before CLI and relaunch")
    @MainActor
    func actualAppAndCLI() async throws {
        let f = try RootFixture(); defer { f.remove() }
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 0))
        let bootstrap = try AppBootstrap.make(configuration: .live, liveClock: { reading },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!, liveDataStoreURL: f.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
        #expect(throws: StorageRootAdmissionError.busy) { _ = try StorageRootAdmission.join(at: f.root, role: .application) }
        let cli = try LocalPlanCommandEnvironment(dataStoreURL: f.root, now: { reading.wallTime }, timeZone: TimeZone(secondsFromGMT: 0)!)
        _ = try cli.proposalService.inspect(date: cli.selectedDate)
        try cli.close(); try cli.close()
        bootstrap.store.beginOrderlySubmissionDrain()
        await bootstrap.store.prepareForOrderlyShutdown()
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let reopened = try opened(f.root, owner)
        defer { try? reopened.shutdown(); try? owner.close() }
        let runtime = try #require(try reopened.loadSnapshot().runtime)
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: #require(runtime.session))
        #expect(session.processLifecycle == .orderlyShutdown)
    }

    @Test("Actual reset recovery closes its temporary managed repository on every return")
    @MainActor
    func recoveryCloses() async throws {
        let f = try RootFixture(); defer { f.remove() }
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 0))
        let bootstrap = try AppBootstrap.make(configuration: .live, liveClock: { reading },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!, liveDataStoreURL: f.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
        await bootstrap.store.prepareForOrderlyShutdown()
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let config = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let progress = OnboardingProgress.fresh(configuration: config, launchAtLoginEnabled: false)
        _ = try ResetRecoveryCoordinator.begin(in: f.root, configuration: config, onboardingProgress: progress, admission: owner)
        #expect(try ResetRecoveryCoordinator.resumeIfNeeded(in: f.root, at: reading,
            timeZoneIdentifier: "GMT", launchAtLoginManager: VolatileLaunchAtLoginManager(), admission: owner))
        // close() rejects any leaked temporary attachment, even before marker completion.
        try owner.close()
        let next = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        try ResetRecoveryCoordinator.commitSelectedDayPlanReset(in: f.root, admission: next)
        // The marker holds setup without a resume request, as earlier builds
        // wrote it; the recovered setup still resumes at Finish Setup.
        #expect(!progress.shouldResumeAutomationOnCompletion)
        let reopened = try opened(f.root, next)
        let runtime = try #require(try reopened.loadSnapshot().runtime)
        let restored = try JSONDecoder().decode(OnboardingProgress.self, from: #require(runtime.onboarding))
        #expect(restored.shouldResumeAutomationOnCompletion)
        try reopened.shutdown()
        try next.close()
    }

    @Test("An old-generation store cannot re-sign cached data after protocol completion")
    func queuedAuxiliaryGeneration() async throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        let url = f.root.appending(path: "entitlement-v1.json")
        let storage = FileEntitlementLedgerStore(url: url, admission: owner)
        try storage.save(.empty)
        let before = try Data(contentsOf: url)
        let next = try repository.validateManagedRootProtocol(detaching: false)
        defer { try? next.shutdown(); try? next.rootAdmission?.close() }
        do { try storage.save(.empty); Issue.record("Old store unexpectedly persisted") }
        catch { #expect(error as? StorageRootAdmissionError == .closed) }
        #expect(try Data(contentsOf: url) == before)
        try FileEntitlementLedgerStore(url: url, admission: next.rootAdmission).save(.empty)
    }

    @Test("Gate contention and escaped permits reject promptly before lower locks")
    func gateAndPermitLifetimes() throws {
        let f = try RootFixture(); var joined = true
        defer { if joined { f.remove() } }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        defer { if joined { try? repository.shutdown(); try? owner.close() } }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let root = f.root
        let worker = RetentionTestWorker {
            try StorageRootAdmission.withCall(at: root, admission: owner) { _ in
                entered.signal(); release.wait()
            }
        }
        defer { joined = worker.join(releasing: { release.signal() }, timeout: .now() + 2) }
        try worker.start(); try #require(entered.wait(timeout: .now() + 2) == .success)
        #expect(throws: StorageRootAdmissionError.busy) { _ = try owner.beginProtocolValidation() }
        #expect(throws: StorageRootAdmissionError.busy) { try owner.close() }
        joined = worker.join(releasing: { release.signal() }, timeout: .now() + 2)
        try #require(joined); #expect(worker.error == nil)
        var escaped: StorageCallPermit?
        try StorageRootAdmission.withCall(at: f.root, admission: owner) { permit in escaped = permit }
        #expect(throws: StorageRootAdmissionError.invalidPermit) {
            try StorageRootAdmission.withCall(at: f.root, admission: owner, borrowing: escaped) { _ in Issue.record("Escaped permit admitted") }
        }
        try StorageRootAdmission.withLowerLock(at: f.root) {
            #expect(throws: StorageRootAdmissionError.invalidPermit) { _ = try repository.loadSnapshot() }
            #expect(throws: StorageRootAdmissionError.lockOrder) {
                try StorageRootAdmission.withCall(at: f.root, admission: owner) { _ in Issue.record("Reverse admission") }
            }
        }
        _ = try repository.loadSnapshot()
    }

    @Test("Canonical link or same-byte replacement is refused; failed close retains its actual pin",
          arguments: ["copy", "symlink", "hardlink"])
    func canonicalIdentity(kind: String) throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        defer { try? repository.shutdown(); try? owner.close() }
        let url = repository.storeURL, original = f.parent.appending(path: "original.sqlite")
        try FileManager.default.moveItem(at: url, to: original)
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.moveItem(at: original, to: url) }
        if kind == "copy" { try FileManager.default.copyItem(at: original, to: url) }
        else if kind == "symlink" { try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original) }
        else { try FileManager.default.linkItem(at: original, to: url) }
        let bytes = try Data(contentsOf: original)
        #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try repository.loadSnapshot() }
        #expect(throws: StorageRootAdmissionError.invalidPair) { try repository.shutdown() }
        #expect(throws: StorageRootAdmissionError.busy) { try owner.close() }
        if kind != "copy" {
            #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try CoreDataM3DataRepository.open(storeURL: url, admission: owner) }
        }
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test("Unknown epoch, a replaced lock, copied namespace and moved root never join as this owner")
    func protocolIdentity() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        let namespace = f.root.appending(path: StorageRootAdmission.namespace)
        let state = namespace.appending(path: "state.json"), bytes = try Data(contentsOf: state)
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        object["epoch"] = 2
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: state)
        #expect(throws: (any Error).self) { _ = try repository.loadSnapshot() }
        #expect(throws: (any Error).self) { _ = try StorageRootAdmission.join(at: f.root, role: .command) }
        try bytes.write(to: state)
        let lock = namespace.appending(path: "calls.lock"), away = f.parent.appending(path: "original.lock")
        try FileManager.default.moveItem(at: lock, to: away)
        try Data().write(to: lock)
        #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try repository.loadSnapshot() }
        try FileManager.default.removeItem(at: lock); try FileManager.default.moveItem(at: away, to: lock)
        try repository.shutdown(); try owner.close()
        let clone = f.parent.appending(path: "clone")
        try FileManager.default.copyItem(at: f.root, to: clone)
        #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try StorageRootAdmission.join(at: clone, role: .application) }
        let moved = f.parent.appending(path: "moved")
        try FileManager.default.moveItem(at: f.root, to: moved)
        #expect(throws: StorageRootAdmissionError.invalidPair) { _ = try StorageRootAdmission.join(at: moved, role: .application) }
        try FileManager.default.moveItem(at: moved, to: f.root)
        let next = try #require(try StorageRootAdmission.join(at: f.root, role: .application)); try next.close()
    }

    @Test("Protocol errors keep pending; actual publication failure closes private attachment and retries")
    func pendingFailureAndRetry() throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner), snapshot = try repository.loadSnapshot()
        let operation = try owner.beginProtocolValidation()
        #expect(throws: StorageRootAdmissionError.invalidPair) {
            try owner.withProtocolValidation(operationID: UUID(), drainingAttachments: false) { _ in Issue.record("Foreign operation") }
        }
        #expect(throws: StorageRootAdmissionError.unavailable) {
            try owner.withProtocolValidation(operationID: operation, drainingAttachments: false) { _ in throw StorageRootAdmissionError.unavailable }
        }
        #expect(throws: StorageRootAdmissionError.pending) { _ = try repository.loadSnapshot() }
        try repository.shutdown(); try owner.close()
        let recovery = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let namespace = f.root.appending(path: StorageRootAdmission.namespace)
        let pending = try Data(contentsOf: namespace.appending(path: "state.json"))
        let foreignJournal = f.root.appending(path: "history-recovery-manifest-v1.json")
        try Data("keep unknown content operation".utf8).write(to: foreignJournal)
        #expect(throws: StorageRootAdmissionError.pending) {
            _ = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: repository.storeURL, admission: recovery)
        }
        try FileManager.default.removeItem(at: foreignJournal)
        try #require(chmod(namespace.path, S_IRUSR | S_IXUSR) == 0)
        defer { chmod(namespace.path, S_IRWXU) }
        #expect(throws: StorageRootAdmissionError.unavailable) {
            _ = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: repository.storeURL, admission: recovery)
        }
        #expect(try Data(contentsOf: namespace.appending(path: "state.json")) == pending)
        try recovery.close() // Private reopened SDK attachment was detached on failure.
        try #require(chmod(namespace.path, S_IRWXU) == 0)
        let retry = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let next = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: repository.storeURL, admission: retry)
        #expect(try next.loadSnapshot() == snapshot)
        #expect(next.rootAdmission?.stamp.generation == 2)
        try next.shutdown(); try next.rootAdmission?.close()
    }

    @Test("Malformed V3 discriminator rejects without rewriting and releases failed-open pins",
          arguments: [Data(), Data("GentleLoop.ManagedRoot.V3!".utf8)])
    func invalidManagedDiscriminator(invalid: Data) throws {
        let f = try RootFixture(); defer { f.remove() }
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try opened(f.root, owner)
        let context = try #require(Mirror(reflecting: repository).children.first { $0.label == "context" }?.value as? NSManagedObjectContext)
        try repository.withHistoryAccess { _ in
            let row = try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "M3StoreMetadata")).first)
            row.setValue(invalid, forKey: "schemaVersion"); try context.save()
        }
        try repository.shutdown(); try owner.close()
        let before = try Data(contentsOf: repository.storeURL)
        for _ in 0..<2 {
            let next = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
            #expect(throws: M3DataRepositoryError.storeUnavailable) {
                _ = try CoreDataM3DataRepository.open(storeURL: repository.storeURL, admission: next)
            }
            try next.close()
            #expect(try Data(contentsOf: repository.storeURL) == before)
        }
    }

    private func opened(_ root: URL, _ admission: StorageRootAdmission?) throws -> CoreDataM3DataRepository {
        try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: admission).repository
    }
    private func version(_ url: URL) throws -> [String]? {
        try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: url,
            options: [NSReadOnlyPersistentStoreOption: true])[NSStoreModelVersionIdentifiersKey] as? [String]
    }
}

private final class RootFixture {
    let parent: URL
    var root: URL { parent.appending(path: "managed") }
    init() throws {
        parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: "gl-root-admission-\(UUID())")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    }
    func tree() throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in enumerator where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result[String(url.path.dropFirst(root.path.count + 1))] = try Data(contentsOf: url)
        }
        return result
    }
    func remove() {
        let path = root.appending(path: StorageRootAdmission.namespace).appending(path: "attachments.lock").path
        let descriptor = Darwin.open(path, O_RDWR | O_NOFOLLOW)
        if descriptor >= 0 {
            defer { Darwin.close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                Issue.record("Retaining fixture with outstanding attachment: \(parent.path)")
                return
            }
            try? FileManager.default.removeItem(at: parent)
        } else { try? FileManager.default.removeItem(at: parent) }
    }
}
