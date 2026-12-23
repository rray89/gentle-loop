#if DEBUG
// All cases use ManagedHistoryFixture: a Debug-only minted V3 example, child receipt or transition hook.
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 concrete root History bridge", .serialized)
struct RootHistoryBridgeTests {
    @Test("Managed factory precedes SQLite; real producer registers first and returns only after SDK close")
    func factoryAndProducer() throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        #expect(f.ownership.managedRootID == f.owner.stamp.rootID)
        #expect(f.ownership.managedEpoch == f.owner.stamp.epoch)
        #expect(!FileManager.default.fileExists(atPath: f.storeURL.path))
        let repository = try f.open(); defer { try? repository.shutdown(); try? f.owner.close() }
        let copyID = UUID(), registration = f.ownership.root.appending(path: "producer-fixture-receipt.json")
        let snapshot = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: UUID(), kind: .focus, startedAt: Date(timeIntervalSince1970: 10),
                  endedAt: Date(timeIntervalSince1970: 20), plannedOccurrenceID: nil)
        ], runtime: nil, quarantine: [])
        let receipt = try CoreDataM3DataRepository.produceManagedRetiredCopy(ownership: f.ownership,
            admission: f.owner, copyID: copyID, snapshot: snapshot) { producing in
            #expect(producing.copyID == copyID)
            #expect(!FileManager.default.fileExists(atPath: f.ownership.root.appending(path: producing.relativePath).path))
            // This test-local durable callback observes the producer boundary;
            // the separate catalog suite supplies the actual registry codec.
            try Data(producing.copyID.uuidString.utf8).write(to: registration, options: .atomic)
        }
        #expect(try Data(contentsOf: registration) == Data(copyID.uuidString.utf8))
        #expect(receipt.producer.stamp == f.owner.stamp)
        #expect(receipt.members.count == 1)
        let member = try #require(receipt.members.first)
        let copy = f.ownership.root.appending(path: member.relativePath)
        let bytes = try Data(contentsOf: copy)
        #expect(member.byteCount == bytes.count)
        #expect(member.digest == M3HistoryFiles.digest(bytes))
        #expect(bytes.prefix(16) == Data("SQLite format 3\0".utf8))
        #expect(try repository.loadSnapshot().actualIntervals.isEmpty)
        #expect(throws: StorageRootAdmissionError.invalidPair) {
            _ = try CoreDataM3DataRepository.open(storeURL: copy, admission: f.owner)
        }
        let failedID = UUID()
        expectUnavailable {
            _ = try CoreDataM3DataRepository.produceManagedRetiredCopy(ownership: f.ownership,
                admission: f.owner, copyID: failedID, snapshot: snapshot) { _ in throw StorageRootAdmissionError.unavailable }
        }
        #expect(!FileManager.default.fileExists(atPath: f.ownership.root.appending(path:
            "gentle-loop-v1.sqlite.pre-v2-\(failedID.uuidString).sqlite").path))
        let invalidCopyID = UUID()
        let invalid = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: UUID(), kind: .focus, startedAt: Date(timeIntervalSince1970: 20),
                  endedAt: Date(timeIntervalSince1970: 10), plannedOccurrenceID: nil)
        ], runtime: nil, quarantine: [])
        #expect(throws: (any Error).self) {
            _ = try CoreDataM3DataRepository.produceManagedRetiredCopy(ownership: f.ownership,
                admission: f.owner, copyID: invalidCopyID, snapshot: invalid) { _ in }
        }
        #expect(FileManager.default.fileExists(atPath: f.ownership.root.appending(path:
            "gentle-loop-v1.sqlite.pre-v2-\(invalidCopyID.uuidString).sqlite").path))
        try repository.shutdown(); try f.owner.close() // No leaked private SDK pin.
    }

    @Test("Freeze failure leaves no pending; the exact published binding survives and blocks ordinary callers")
    func pendingBinding() throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open(); defer { try? repository.shutdown(); try? f.owner.close() }
        let before = try Data(contentsOf: f.storeURL), state = try Data(contentsOf: f.stateURL)
        let binding = f.binding()
        expectUnavailable {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { permit in
                let coordinates = try f.owner.historyCoordinationFiles(using: permit)
                #expect(coordinates.keys.contains(StorageRootAdmission.namespace + "/state.json"))
                _ = try repository.withOwnedHistoryMaintenance(ownership: f.ownership) { snapshot, _ in snapshot }
                throw StorageRootAdmissionError.unavailable
            }, run: { _, _ in _ = Issue.record("A failed freeze must not execute") })
        }
        #expect(try Data(contentsOf: f.stateURL) == state)
        expectUnavailable {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }, run: { permit, actual in
                #expect(actual == binding)
                #expect(!FileManager.default.fileExists(atPath: f.ownership.root.appending(path: actual.initialStagingPath).path))
                try f.owner.requireHistoryCall(using: permit)
                throw StorageRootAdmissionError.unavailable
            })
        }
        #expect(try Data(contentsOf: f.storeURL) == before)
        #expect(throws: StorageRootAdmissionError.pending) { _ = try repository.loadSnapshot() }
        try repository.shutdown(); try f.owner.close()
        let recovering = try #require(try StorageRootAdmission.join(at: f.ownership.root, role: .application))
        defer { try? recovering.close() }
        #expect(recovering.pendingHistory == binding)
        #expect(throws: StorageRootAdmissionError.invalidPair) {
            _ = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: f.storeURL, admission: recovering)
        }
        #expect(throws: StorageRootAdmissionError.invalidPair) {
            try recovering.withPendingHistoryClear(binding: f.binding()) { _ in Issue.record("Foreign operation admitted") }
        }
    }

    @Test("Pending History drain sees real peer pins and private reopen borrows EX without self-deadlock")
    func historyDrainAndReopen() throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open()
        let peerOwner = try #require(try StorageRootAdmission.join(at: f.ownership.root, role: .command))
        let peer = try CoreDataM3DataRepository.open(storeURL: f.storeURL, admission: peerOwner)
        defer { try? peer.shutdown(); try? peerOwner.close(); try? repository.shutdown(); try? f.owner.close() }
        let binding = f.binding()
        #expect(throws: StorageRootAdmissionError.busy) {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }, run: { permit, _ in
                try repository.shutdown()
                try f.owner.drainHistoryAttachments(using: permit)
            })
        }
        try peer.shutdown(); try peerOwner.close(); try f.owner.close()
        let recovering = try #require(try StorageRootAdmission.join(at: f.ownership.root, role: .application))
        defer { try? recovering.close() }
        expectUnavailable {
            try recovering.withPendingHistoryClear(binding: binding) { permit in
                try recovering.drainHistoryAttachments(using: permit)
                let reopened = try CoreDataM3DataRepository.reopenManagedHistory(ownership: f.ownership,
                    admission: recovering, permit: permit)
                defer { try? reopened.shutdown() }
                let snapshot = try reopened.withOwnedHistoryMaintenance(ownership: f.ownership) { snapshot, _ in snapshot }
                #expect(snapshot.actualIntervals.isEmpty)
                let incomplete = try StorageHistoryCompletion(binding: binding,
                    completedJournalDigest: binding.initialOperationDigest,
                    authorityResultDigest: M3HistoryFiles.digest(M3HistoryFiles.encode(snapshot)),
                    backupResultDigest: binding.initialOperationDigest)
                #expect(throws: (any Error).self) {
                    _ = try reopened.completeManagedHistory(ownership: f.ownership, permit: permit, completion: incomplete)
                }
                // No journal/backup exists, so metadata cannot pretend content
                // completion. Real v3 completion is the 2B integration oracle.
                throw StorageRootAdmissionError.unavailable
            }
        }
        #expect(recovering.stamp.generation == 1)
        try recovering.close()
    }

    @Test("Preparing abort requires unchanged typed authority, observation, prior journal and no declared staging")
    func provenPreActionAbort() throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open(); defer { try? repository.shutdown(); try? f.owner.close() }
        let snapshot = try repository.loadSnapshot(), before = try Data(contentsOf: f.storeURL)
        let prior = Data("prior completed evidence owned by this test".utf8)
        let journal = f.ownership.root.appending(path: "history-recovery-manifest-v1.json")
        try prior.write(to: journal)
        let binding = try f.binding(authority: snapshot, priorJournal: prior)
        let next = try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }) { permit, actual in
            #expect(try f.owner.historyPhase(using: permit) == .preparing)
            #expect(throws: StorageRootAdmissionError.pending) { try f.owner.requireExecutingHistory(using: permit) }
            #expect(throws: StorageRootAdmissionError.invalidPair) {
                _ = try repository.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                    request: .init(binding: actual, observedSourceDigest: String(repeating: "0", count: 64)))
            }
            let stage = f.ownership.root.appending(path: actual.initialStagingPath)
            try Data("interrupted own initial stage".utf8).write(to: stage)
            #expect(throws: StorageRootAdmissionError.pending) {
                _ = try repository.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                    request: .init(binding: actual, observedSourceDigest: actual.sourceObservationDigest))
            }
            // Only this test's exact declared staging file is removed; the
            // content owner's real source/membership checks are tested in 2B.
            try FileManager.default.removeItem(at: stage)
            try Data("changed prior".utf8).write(to: journal)
            #expect(throws: StorageRootAdmissionError.invalidPair) {
                _ = try repository.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                    request: .init(binding: actual, observedSourceDigest: actual.sourceObservationDigest))
            }
            try prior.write(to: journal)
            return try repository.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                request: .init(binding: actual, observedSourceDigest: actual.sourceObservationDigest))
        }
        defer { try? next.shutdown(); try? next.rootAdmission?.close() }
        #expect(next.rootAdmission?.stamp.generation == 2)
        #expect(next.rootAdmission?.abortedHistoryOperationID == binding.operationID)
        #expect(next.rootAdmission?.completedHistory == nil)
        #expect(try next.loadSnapshot() == snapshot)
        #expect(try Data(contentsOf: f.storeURL) == before)
        #expect(try Data(contentsOf: journal) == prior)
        #expect(throws: StorageRootAdmissionError.closed) { _ = try repository.loadSnapshot() }
    }

    @Test("The exact initial frontier precedes mutation and a missing executing journal never authorizes abort",
          arguments: [StorageRootAdmission.TransitionFault.none, .afterBinding, .afterStaging, .afterRename, .afterStateSync])
    func initialFrontier(fault: StorageRootAdmission.TransitionFault) throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open(); defer { try? repository.shutdown(); try? f.owner.close() }
        let snapshot = try repository.loadSnapshot(), before = try Data(contentsOf: f.storeURL)
        let binding = try f.binding(authority: snapshot)
        let journal = f.ownership.root.appending(path: binding.journalPath)
        expectUnavailable {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }) { permit, actual in
                #expect(throws: StorageRootAdmissionError.pending) { try f.owner.requireExecutingHistory(using: permit) }
                #expect(throws: (any Error).self) { try f.owner.markHistoryExecuting(using: permit) }
                try Data("wrong initial bytes".utf8).write(to: journal)
                #expect(throws: StorageRootAdmissionError.invalidPair) { try f.owner.markHistoryExecuting(using: permit) }
                // The Core boundary is content-agnostic; this checks exact-byte
                // durability only. The v3 strict codec remains the 2B oracle.
                try ManagedHistoryFixture.initial.write(to: journal)
                #expect(throws: StorageRootAdmissionError.pending) {
                    _ = try repository.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                        request: .init(binding: actual, observedSourceDigest: actual.sourceObservationDigest))
                }
                f.owner.setTransitionFaultForTesting(fault, ready: false)
                if fault != .none {
                    expectUnavailable { try f.owner.markHistoryExecuting(using: permit) }
                    #expect(throws: StorageRootAdmissionError.pending) { try f.owner.requireExecutingHistory(using: permit) }
                } else { try f.owner.markHistoryExecuting(using: permit) }
                throw StorageRootAdmissionError.unavailable
            }
        }
        try repository.shutdown(); try f.owner.close()
        let recovery = try #require(try StorageRootAdmission.join(at: f.ownership.root, role: .application))
        defer { try? recovery.close() }
        var escaped: StorageCallPermit?
        expectUnavailable {
            try recovery.withPendingHistoryClear(binding: binding) { permit in
                if fault != .none { try recovery.finishHistoryFrontier(using: permit) }
                try recovery.requireExecutingHistory(using: permit)
                #expect(throws: StorageRootAdmissionError.invalidPermit) { try recovery.requireHistoryAttachmentsDrained(using: permit) }
                try recovery.drainHistoryAttachments(using: permit)
                try recovery.requireHistoryAttachmentsDrained(using: permit)
                escaped = permit
                let reopened = try CoreDataM3DataRepository.reopenManagedHistory(ownership: f.ownership,
                    admission: recovery, permit: permit)
                defer { try? reopened.shutdown() }
                try FileManager.default.removeItem(at: journal) // Exact owned corruption fixture.
                #expect(throws: StorageRootAdmissionError.invalidPair) {
                    _ = try reopened.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                        request: .init(binding: binding, observedSourceDigest: binding.sourceObservationDigest))
                }
                let completion = try StorageHistoryCompletion(binding: binding,
                    completedJournalDigest: binding.initialOperationDigest,
                    authorityResultDigest: binding.authoritySourceDigest, backupResultDigest: binding.initialOperationDigest)
                #expect(throws: (any Error).self) {
                    _ = try reopened.completeManagedHistory(ownership: f.ownership, permit: permit, completion: completion)
                }
                throw StorageRootAdmissionError.unavailable
            }
        }
        #expect(try Data(contentsOf: f.storeURL) == before)
        #expect(recovery.stamp.generation == 1)
        let expired = try #require(escaped)
        #expect(throws: StorageRootAdmissionError.invalidPermit) { try recovery.requireHistoryAttachmentsDrained(using: expired) }
        let descriptor = Darwin.open(f.namespace.appending(path: "attachments.lock").path, O_RDWR | O_NOFOLLOW)
        try #require(descriptor >= 0)
        defer { Darwin.close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0, "Escaped expired token retained attachment EX")
    }

    @Test("Child capability comes from the pending owner and rejects other operations, tokens and physical roots")
    func childReceipt() throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open(); let snapshot = try repository.loadSnapshot()
        let binding = try f.binding(authority: snapshot)
        var receipt = Data()
        expectUnavailable {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }) { permit, _ in
                receipt = try f.ownership.childReceipt(admission: f.owner, permit: permit)
                throw StorageRootAdmissionError.unavailable
            }
        }
        try repository.shutdown(); try f.owner.close()
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) {
            _ = try M3HistoryExampleOwnership.resumeChild(receipt: receipt, operationID: UUID())
        }
        var invalid = try #require(JSONSerialization.jsonObject(with: receipt) as? [String: Any])
        invalid["token"] = UUID().uuidString
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) {
            _ = try M3HistoryExampleOwnership.resumeChild(receipt: JSONSerialization.data(withJSONObject: invalid, options: [.sortedKeys]),
                operationID: binding.operationID)
        }
        let child = try M3HistoryExampleOwnership.resumeChild(receipt: receipt, operationID: binding.operationID)
        #expect(child.admission.pendingHistory == binding)
        #expect(child.ownership.managedRootID == f.ownership.managedRootID)
        try child.admission.close()
        let moved = f.ownership.root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: f.ownership.root, to: moved)
        defer { try? FileManager.default.moveItem(at: moved, to: f.ownership.root) }
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) {
            _ = try M3HistoryExampleOwnership.resumeChild(receipt: receipt, operationID: binding.operationID)
        }
    }

    @Test("An incorrect frozen authority digest cannot turn unchanged-observation metadata into an abort")
    func wrongAuthorityAbort() throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open(); defer { try? repository.shutdown(); try? f.owner.close() }
        let before = try Data(contentsOf: f.storeURL)
        let wrong = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: UUID(), kind: .focus, startedAt: Date(timeIntervalSince1970: 10),
                  endedAt: Date(timeIntervalSince1970: 20), plannedOccurrenceID: nil)
        ], runtime: nil, quarantine: [])
        let binding = try f.binding(authority: wrong)
        #expect(try repository.loadSnapshot() != wrong)
        expectUnavailable {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }) { permit, _ in
                #expect(throws: StorageRootAdmissionError.invalidPair) {
                    _ = try repository.abortManagedHistoryBeforeActions(ownership: f.ownership, permit: permit,
                        request: .init(binding: binding, observedSourceDigest: binding.sourceObservationDigest))
                }
                throw StorageRootAdmissionError.unavailable
            }
        }
        #expect(try Data(contentsOf: f.storeURL) == before)
        #expect(throws: StorageRootAdmissionError.pending) { _ = try repository.loadSnapshot() }
    }

    @Test("Unknown control nodes, corrupt bindings and conflicting staged bytes are preserved, never repaired by guessing",
          arguments: ["unknown-node", "corrupt-binding", "conflicting-stage"])
    func unsupportedTransition(kind: String) throws {
        let f = try ManagedHistoryFixture(); defer { f.remove() }
        let repository = try f.open()
        f.owner.setTransitionFaultForTesting(.afterStaging)
        expectUnavailable { _ = try repository.validateManagedRootProtocol(detaching: true) }
        try f.owner.close()
        let name = kind == "unknown-node" ? "state.pending-unknown" : kind == "corrupt-binding" ? "state.transition" : "state.staged"
        try Data("unsupported fixture evidence".utf8).write(to: f.namespace.appending(path: name))
        let urls = try FileManager.default.contentsOfDirectory(at: f.namespace, includingPropertiesForKeys: nil)
        let before = try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        #expect(throws: (any Error).self) { _ = try StorageRootAdmission.join(at: f.ownership.root, role: .application) }
        let after = try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        #expect(after == before)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: f.namespace.path)) == Set(before.keys))
    }

    @Test("An owned process exits at each exact frontier/abort publication point; recovery keeps its operation",
          arguments: [StorageRootAdmission.TransitionFault.afterBinding, .afterStaging, .afterRename, .afterStateSync],
                     [false, true])
    func processExit(fault: StorageRootAdmission.TransitionFault, aborting: Bool) throws {
        let f = try ManagedHistoryFixture(); var safe = true
        defer { if safe { f.remove() } }
        let repository = try f.open(); let snapshot = try repository.loadSnapshot()
        let before = try Data(contentsOf: f.storeURL), binding = try f.binding(authority: snapshot)
        var receipt = Data()
        expectUnavailable {
            try f.owner.withNewHistoryClear(expectedStamp: f.owner.stamp, freeze: { _ in binding }) { permit, _ in
                receipt = try f.ownership.childReceipt(admission: f.owner, permit: permit)
                throw StorageRootAdmissionError.unavailable
            }
        }
        try repository.shutdown(); try f.owner.close()
        let bundle = Bundle(for: HistoryBridgeProcessBundle.self)
        let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
            "--test-bundle-path", try #require(bundle.executableURL).path,
            "--testing-library", "swift-testing", "--filter", "RootHistoryBridgeProcessEntry/runOwnedHelper"
        ], environment: ["GL_HISTORY_CHILD_RECEIPT": receipt.base64EncodedString(),
                         "GL_HISTORY_CHILD_OPERATION": binding.operationID.uuidString,
                         "GL_HISTORY_CHILD_FAULT": String(fault.rawValue),
                         "GL_HISTORY_CHILD_ABORT": aborting ? "1" : "0"],
            log: URL(fileURLWithPath: "/private/tmp/gl-root-history-child-\(UUID()).log"))
        defer { safe = child.join() && safe }
        try child.expect("interrupted")
        try #require(child.join()); #expect(child.status == 0)
        #expect(FileManager.default.fileExists(atPath: f.namespace.appending(path: "state.transition").path))
        #expect(throws: StorageRootAdmissionError.pending) { _ = try StorageRootAdmission.join(at: f.ownership.root, role: .command) }
        let resumed = try M3HistoryExampleOwnership.resumeChild(receipt: receipt, operationID: binding.operationID)
        defer { try? resumed.admission.close() }
        #expect(resumed.admission.pendingHistory == binding)
        if aborting {
            let next = try resumed.admission.withPendingHistoryClear(binding: binding) { permit in
                let reopened = try CoreDataM3DataRepository.reopenManagedHistory(ownership: resumed.ownership,
                    admission: resumed.admission, permit: permit)
                defer { try? reopened.shutdown() }
                return try reopened.abortManagedHistoryBeforeActions(ownership: resumed.ownership, permit: permit,
                    request: .init(binding: binding, observedSourceDigest: binding.sourceObservationDigest))
            }
            defer { try? next.shutdown(); try? next.rootAdmission?.close() }
            #expect(next.rootAdmission?.stamp.generation == 2)
            #expect(next.rootAdmission?.abortedHistoryOperationID == binding.operationID)
            #expect(next.rootAdmission?.completedHistory == nil)
            #expect(try next.loadSnapshot() == snapshot)
            try next.shutdown(); try next.rootAdmission?.close()
            let terminal = try M3HistoryExampleOwnership.resumeChild(receipt: receipt, operationID: binding.operationID)
            #expect(terminal.admission.stamp.generation == 2)
            #expect(terminal.admission.abortedHistoryOperationID == binding.operationID)
            #expect(terminal.admission.pendingHistory == nil)
            #expect(throws: StorageRootAdmissionError.invalidPair) {
                try terminal.admission.withPendingHistoryClear(binding: binding) { _ in Issue.record("Terminal operation executed twice") }
            }
            try terminal.admission.close()
        } else {
            expectUnavailable {
                try resumed.admission.withPendingHistoryClear(binding: binding) { permit in
                    try resumed.admission.finishHistoryFrontier(using: permit)
                    try resumed.admission.requireExecutingHistory(using: permit)
                    let reopened = try CoreDataM3DataRepository.reopenManagedHistory(ownership: resumed.ownership,
                        admission: resumed.admission, permit: permit)
                    defer { try? reopened.shutdown() }
                    let observed = try reopened.withOwnedHistoryMaintenance(ownership: resumed.ownership) { value, _ in value }
                    #expect(observed == snapshot)
                    throw StorageRootAdmissionError.unavailable
                }
            }
            #expect(resumed.admission.stamp.generation == 1)
        }
        #expect(try Data(contentsOf: f.storeURL) == before)
        #expect(!FileManager.default.fileExists(atPath: f.namespace.appending(path: "state.transition").path))
    }

    @Test("Every finite ready publication interruption reopens under the same operation exactly once",
          arguments: [StorageRootAdmission.TransitionFault.afterBinding, .afterStaging, .afterRename, .afterStateSync])
    func transitionRecovery(fault: StorageRootAdmission.TransitionFault) throws {
        let f = try ManagedHistoryFixture(); var retain = false
        defer { if !retain { f.remove() } }
        let repository = try f.open(), snapshot = try repository.loadSnapshot()
        f.owner.setTransitionFaultForTesting(fault)
        do {
            _ = try repository.validateManagedRootProtocol(detaching: true)
            Issue.record("Expected the injected ready interruption")
        } catch StorageRootAdmissionError.unavailable {
            // The intended interruption, after its exact transition exists.
        } catch {
            retain = true
            let state = try? String(contentsOf: f.stateURL, encoding: .utf8)
            Issue.record("Unexpected ready-boundary error: \(error); preserved \(f.ownership.root.path), state \(state ?? "unreadable")")
            throw error
        }
        #expect(FileManager.default.fileExists(atPath: f.namespace.appending(path: "state.transition").path))
        #expect(throws: StorageRootAdmissionError.pending) { _ = try StorageRootAdmission.join(at: f.ownership.root, role: .command) }
        try f.owner.close()
        let recovering = try #require(try StorageRootAdmission.join(at: f.ownership.root, role: .application))
        let operation = try #require(recovering.pendingOperationID)
        let transition = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            f.namespace.appending(path: "state.transition"))) as? [String: Any])
        let source = try #require(transition["source"] as? [String: Any])
        #expect(source["operationID"] as? String == operation.uuidString)
        let next = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: f.storeURL, admission: recovering)
        #expect(next.rootAdmission?.stamp.generation == 2)
        #expect(try next.loadSnapshot() == snapshot)
        #expect(!FileManager.default.fileExists(atPath: f.namespace.appending(path: "state.transition").path))
        #expect(!FileManager.default.fileExists(atPath: f.namespace.appending(path: "state.staged").path))
        try next.shutdown(); try next.rootAdmission?.close()
        let final = try #require(try StorageRootAdmission.join(at: f.ownership.root, role: .application))
        #expect(final.stamp.generation == 2); #expect(final.pendingOperationID == nil)
        try final.close()
    }
}

private final class ManagedHistoryFixture {
    let ownership: M3HistoryExampleOwnership
    let owner: StorageRootAdmission
    var namespace: URL { ownership.root.appending(path: StorageRootAdmission.namespace) }
    var stateURL: URL { namespace.appending(path: "state.json") }
    var storeURL: URL { ownership.root.appending(path: M3DataBootstrap.storeFilename) }
    init() throws { (ownership, owner) = try M3HistoryExampleOwnership.createManaged() }
    func open() throws -> CoreDataM3DataRepository {
        try M3DataBootstrap.open(dataRootURL: ownership.root, now: Date(timeIntervalSince1970: 1_789_344_000),
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: owner).repository
    }
    static let initial = Data("control-test initial metadata only".utf8)
    func binding() -> StorageHistoryBinding {
        let digest = M3HistoryFiles.digest(Self.initial)
        return StorageHistoryBinding(stamp: owner.stamp, operationID: UUID(), catalogID: UUID(),
            initialOperationDigest: digest, catalogDigest: digest, registryDigest: digest,
            sourceObservationDigest: digest, authoritySourceDigest: digest, priorJournalDigest: nil)
    }
    func binding(authority: M3DataSnapshot, priorJournal: Data? = nil) throws -> StorageHistoryBinding {
        let digest = M3HistoryFiles.digest(Self.initial)
        return StorageHistoryBinding(stamp: owner.stamp, operationID: UUID(), catalogID: UUID(),
            initialOperationDigest: digest, catalogDigest: digest, registryDigest: digest,
            sourceObservationDigest: digest, authoritySourceDigest: try M3HistoryFiles.digest(M3HistoryFiles.encode(authority)),
            priorJournalDigest: priorJournal.map(M3HistoryFiles.digest))
    }
    func remove() {
        let fd = Darwin.open(namespace.appending(path: "attachments.lock").path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { Issue.record("Retaining inaccessible managed fixture"); return }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Issue.record("Retaining attached managed fixture: \(ownership.root.path)"); return }
        try? FileManager.default.removeItem(at: ownership.root)
    }
}

private func expectUnavailable(_ body: () throws -> Void) {
    #expect(throws: StorageRootAdmissionError.unavailable, performing: body)
}

private final class HistoryBridgeProcessBundle: NSObject {}

@Suite("Owned History bridge subprocess entry")
struct RootHistoryBridgeProcessEntry {
    @Test
    func runOwnedHelper() throws {
        let env = ProcessInfo.processInfo.environment
        guard let encoded = env["GL_HISTORY_CHILD_RECEIPT"] else { return }
        guard let receipt = Data(base64Encoded: encoded),
              let rawOperation = env["GL_HISTORY_CHILD_OPERATION"], let operation = UUID(uuidString: rawOperation),
              let rawFault = env["GL_HISTORY_CHILD_FAULT"], let number = Int(rawFault),
              let fault = StorageRootAdmission.TransitionFault(rawValue: number), fault != .none,
              let rawAbort = env["GL_HISTORY_CHILD_ABORT"], ["0", "1"].contains(rawAbort) else {
            throw StorageRootAdmissionError.invalidPermit
        }
        let owned = try M3HistoryExampleOwnership.resumeChild(receipt: receipt, operationID: operation)
        let binding = try #require(owned.admission.pendingHistory)
        owned.admission.setTransitionFaultForTesting(fault, ready: rawAbort == "1")
        do {
            try owned.admission.withPendingHistoryClear(binding: binding) { permit in
                if rawAbort == "1" {
                    let repository = try CoreDataM3DataRepository.reopenManagedHistory(ownership: owned.ownership,
                        admission: owned.admission, permit: permit)
                    _ = try repository.abortManagedHistoryBeforeActions(ownership: owned.ownership, permit: permit,
                        request: .init(binding: binding, observedSourceDigest: binding.sourceObservationDigest))
                } else {
                    try ManagedHistoryFixture.initial.write(to: owned.ownership.root.appending(path: binding.journalPath))
                    try owned.admission.markHistoryExecuting(using: permit)
                }
            }
        } catch StorageRootAdmissionError.unavailable {
            FileHandle.standardOutput.write(Data("ROOT_HELPER:interrupted\n".utf8))
            // Only this harness-created process exits. It deliberately skips
            // orderly SDK/owner cleanup, so the parent tests real OS release.
            Darwin._exit(0)
        }
        throw StorageRootAdmissionError.invalidPair
    }
}
#endif
