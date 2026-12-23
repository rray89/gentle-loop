#if DEBUG
// Both cases run the Debug serialized example/child capability and producer hooks.
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

private struct HistoryChildReceipt: Codable {
    let operationID: UUID
    let receipt: Data
}
private final class ManagedHistoryProcessBundle: NSObject {}

@Suite("Owned managed History process exit")
struct ManagedHistoryProcessTests {
    @Test("Actual process exit leaves only declared content slots and reopens the original operation",
          arguments: ["initial-opened", "initial-written", "initial-synced", "initial-renamed", "journal-written",
                      "authority-saved", "backup-written", "backup-renamed", "session-written", "session-renamed",
                      "removed", "generation-removed", "completed", "ready"])
    func processExit(_ point: String) throws {
        let harness = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: "gl-all-copy-child-\(UUID())")
        try FileManager.default.createDirectory(at: harness, withIntermediateDirectories: false)
        let nonce = UUID().uuidString
        try Data(nonce.utf8).write(to: harness.appending(path: "nonce"))
        let bundle = Bundle(for: ManagedHistoryProcessBundle.self)
        let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
            "--test-bundle-path", try #require(bundle.executableURL).path,
            "--testing-library", "swift-testing", "--filter", "ManagedHistoryProcessEntry/runOwnedHelper"
        ], environment: ["GL_COPY_HISTORY_PARENT": harness.path, "GL_COPY_HISTORY_NONCE": nonce,
                         "GL_COPY_HISTORY_POINT": point], log: harness.appending(path: "child.log"))
        var safe = false
        defer {
            if !child.join() { Issue.record("Retaining History child harness: \(harness.path)") }
            else if safe { try? FileManager.default.removeItem(at: harness) }
        }
        try child.expect("content-interrupted")
        try #require(child.join()); try #require(child.status == 0)
        let data = try Data(contentsOf: harness.appending(path: "receipt.json"))
        try #require(data.count <= 4096)
        let receipt = try JSONDecoder().decode(HistoryChildReceipt.self, from: data)
        let pair = try M3HistoryExampleOwnership.resumeChild(receipt: receipt.receipt, operationID: receipt.operationID)
        let repository: CoreDataM3DataRepository
        do { repository = try M3HistoryRetention.openManaged(ownership: pair.ownership, admission: pair.admission) }
        catch {
            try? pair.admission.close()
            Issue.record("Retaining actual interrupted root \(pair.ownership.root.path), point \(point): \(error)")
            throw error
        }
        defer { try? repository.shutdown(); try? repository.rootAdmission?.close() }
        let sourceGeneration: UInt64 = 1
        let admission = try #require(repository.rootAdmission)
        #expect(admission.stamp.generation == sourceGeneration + 1)
        let snapshot = try repository.loadSnapshot()
        if ["initial-opened", "initial-written", "initial-synced"].contains(point) {
            #expect(snapshot.retentionState == nil && snapshot.actualIntervals.count == 6)
            #expect(admission.abortedHistoryOperationID == receipt.operationID)
            #expect(admission.completedHistory == nil)
        } else {
            #expect(snapshot.actualIntervals.count == 3)
            #expect(admission.completedHistory?.binding.operationID == receipt.operationID)
            let files = M3HistoryFiles(root: pair.ownership.root, ownership: pair.ownership)
            #expect(try files.manifest()?.completed == true)
            #expect(try files.verifiedBackup() == snapshot)
            let registry = try #require(try M3RetentionCopyRegistry.load(at: pair.ownership.root))
            for unit in registry.units where unit.producer == .ownedExampleStore || unit.producer == .ownedExampleSession {
                #expect(!FileManager.default.fileExists(atPath: pair.ownership.root.appending(path: unit.path).path))
            }
        }
        try repository.shutdown(); try admission.close()
        let again = try M3HistoryExampleOwnership.resumeChild(receipt: receipt.receipt, operationID: receipt.operationID)
        let reopened = try M3HistoryRetention.openManaged(ownership: again.ownership, admission: again.admission)
        #expect(try reopened.loadSnapshot() == snapshot)
        #expect(reopened.rootAdmission?.stamp.generation == sourceGeneration + 1)
        try reopened.shutdown(); try reopened.rootAdmission?.close()
        try pair.ownership.validate()
        try FileManager.default.removeItem(at: pair.ownership.root)
        safe = true
    }
}

@Suite("Owned managed History subprocess entry")
struct ManagedHistoryProcessEntry {
    @Test
    func runOwnedHelper() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["GL_COPY_HISTORY_PARENT"] else { return }
        let parent = URL(fileURLWithPath: path, isDirectory: true)
        guard let nonce = environment["GL_COPY_HISTORY_NONCE"],
              let requested = environment["GL_COPY_HISTORY_POINT"] else { throw M3HistoryRetentionError.unsafeEvidence }
        try #require(parent.deletingLastPathComponent().path == "/private/tmp")
        try #require(parent.lastPathComponent.hasPrefix("gl-all-copy-child-"))
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        try #require(String(cString: resolved) == path)
        try #require(try Data(contentsOf: parent.appending(path: "nonce")) == Data(nonce.utf8))
        let example = try HistoryRetentionLabScenario(managed: true)
        let admission = try #require(example.repository.rootAdmission)
        _ = try M3RetentionCopyRegistry.createRetiredStoreExample(ownership: example.ownership,
            admission: admission, snapshot: example.original)
        if requested == "generation-removed" {
            let source = example.ownership.root.appending(path: "session-v1.json")
            let original = try Data(contentsOf: source)
            try StorageRootAdmission.withCall(at: example.ownership.root, admission: admission) { _ in
                try M3AuthorityLock.withLock(at: example.ownership.root) {
                    try M3HistoryFiles(root: example.ownership.root, ownership: example.ownership)
                        .durableWrite(Data("owned retired malformed history".utf8), to: source)
                }
            }
            _ = try M3DataBootstrap.backUpHistoryExampleSources(repository: example.repository,
                ownership: example.ownership, now: HistoryRetentionLabScenario.now)
            try StorageRootAdmission.withCall(at: example.ownership.root, admission: admission) { _ in
                try M3AuthorityLock.withLock(at: example.ownership.root) {
                    try M3HistoryFiles(root: example.ownership.root, ownership: example.ownership).durableWrite(original, to: source)
                }
            }
        }
        let ownedRoot = example.ownership.root
        let hook = M3HistoryExecutionHooks { event in
            let point: String
            switch event {
            case let .bound(operationID, receipt):
                let bytes = try M3HistoryFiles.encode(HistoryChildReceipt(operationID: operationID, receipt: receipt))
                let url = parent.appending(path: "receipt.json")
                try bytes.write(to: url, options: .atomic)
                let handle = try FileHandle(forWritingTo: url); try handle.synchronize(); try handle.close()
                return
            case let .write(path, phase):
                if path == M3HistoryRetention.manifestFilename {
                    let existing = try? M3HistoryFiles(root: ownedRoot).manifest()
                    point = (existing == nil ? "initial-" : "journal-") + phase.rawValue
                    // A renamed first manifest is already visible at this hook.
                    if requested == "initial-renamed", phase == .renamed,
                       existing?.execution?.authorityResultDigest == nil {
                        try FileHandle.standardOutput.write(contentsOf: Data("ROOT_HELPER:content-interrupted\n".utf8)); Darwin._exit(0)
                    }
                } else if path == M3HistoryRetention.backupFilename { point = "backup-" + phase.rawValue }
                else if path.hasSuffix("session-v1.json") || path.hasSuffix("session-v1.backup.json") {
                    point = "session-" + phase.rawValue
                } else { return }
            case .authoritySaved: point = "authority-saved"
            case let .removed(path):
                point = requested == "generation-removed" && path.hasPrefix("legacy-json-backups/")
                    && path.split(separator: "/").count == 2 ? "generation-removed" : "removed"
            case .directorySync: return
            case .completed: point = "completed"
            case .ready: point = "ready"
            }
            if point == requested {
                try FileHandle.standardOutput.write(contentsOf: Data("ROOT_HELPER:content-interrupted\n".utf8))
                Darwin._exit(0)
            }
        }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now), fault: .none, hooks: hook)
        throw M3HistoryRetentionError.verificationFailed // The requested boundary must have exited.
    }
}
#endif
