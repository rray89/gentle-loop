import CoreData
import CryptoKit
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

/// Uses only children launched here, an exclusive fresh parent and a per-run
/// nonce. No process discovery, production root, native App or GUI is involved.
@Suite("A01 owned root helper processes", .serialized)
struct RootAdmissionProcessTests {
    @Test("A real peer pin blocks replacement until close; process loss releases its pin")
    func peerDrainAndExit() throws {
        let f = try ProcessRootFixture(); var safe = true
        defer { if safe { f.remove() } }
        let app = try f.start(mode: "app")
        defer { safe = app.join() && safe }
        try app.expect("ready"); app.send("close"); try app.expect("closed")
        try #require(app.join())
        #expect(app.status == 0)
        let owner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let repository = try f.open(owner)
        let peer = try f.start(mode: "peer")
        defer { safe = peer.join() && safe }
        try peer.expect("attached")
        #expect(throws: StorageRootAdmissionError.busy) { _ = try repository.validateManagedRootProtocol(detaching: true) }
        peer.send("probe"); try peer.expect("refused")
        peer.send("close"); try peer.expect("closed"); try #require(peer.join())
        #expect(peer.status == 0)
        try owner.close()
        let recovery = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let reopened = try CoreDataM3DataRepository.resumeManagedRootProtocol(storeURL: repository.storeURL, admission: recovery)
        let nextOwner = try #require(reopened.rootAdmission)
        let crashing = try f.start(mode: "peer")
        defer { safe = crashing.join() && safe }
        try crashing.expect("attached")
        #expect(throws: StorageRootAdmissionError.busy) { _ = try reopened.validateManagedRootProtocol(detaching: true) }
        crashing.send("exit"); try #require(crashing.join()); #expect(crashing.status == 0)
        try nextOwner.close()
        // Actual AppBootstrap owns pending recovery, starts fresh adapters and
        // checkpoints/detaches through the production termination method.
        let recoveredApp = try f.start(mode: "app")
        defer { safe = recoveredApp.join() && safe }
        try recoveredApp.expect("ready"); recoveredApp.send("close")
        try recoveredApp.expect("closed"); try #require(recoveredApp.join())
        #expect(recoveredApp.status == 0)
        let finalOwner = try #require(try StorageRootAdmission.join(at: f.root, role: .application))
        let final = try f.open(finalOwner)
        #expect(finalOwner.stamp.generation == 3)
        #expect(try final.loadSnapshot().runtime != nil)
        try final.shutdown(); try finalOwner.close()
    }

    @Test("Real CLI command/error paths run beside App and cannot become a second App owner")
    func appAndCLI() throws {
        let f = try ProcessRootFixture(); var safe = true
        defer { if safe { f.remove() } }
        let app = try f.start(mode: "app")
        defer { safe = app.join() && safe }
        try app.expect("ready")
        let denied = try f.start(mode: "owner-refusal")
        defer { safe = denied.join() && safe }
        try denied.expect("busy"); try #require(denied.join()); #expect(denied.status == 0)
        let cli = try f.cli(["inspect", "--date", "2026-09-14", "--json"])
        defer { safe = cli.join() && safe }
        try #require(cli.join()); #expect(cli.status == 0)
        let successfulErrors = try cli.capturedErrors()
        let successfulOutput = try cli.capturedOutput()
        #expect(String(data: successfulOutput, encoding: .utf8)?.contains("inspected") == true)
        let originalRequest = try f.cli(["inspect", "--date", "2026-09-13", "--json"])
        defer { safe = originalRequest.join() && safe }
        try #require(originalRequest.join()); #expect(originalRequest.status == 1)
        let rejectedErrors = try originalRequest.capturedErrors()
        let rejected = try originalRequest.capturedOutput()
        #expect(String(data: rejected, encoding: .utf8)?.contains("unsupported_date") == true)
        // Reproduce the original request verbatim and retain exact output and
        // the protocol stamp separately from successful fixture cleanup.
        let evidence = URL(fileURLWithPath: "/private/tmp/gl-root-cli-date-repro-evidence.log")
        let stamp = try Data(contentsOf: f.root.appending(path: StorageRootAdmission.namespace).appending(path: "state.json"))
        var report = Data("NOW=1789344000 (2026-09-14T00:00:00Z); zone=GMT\nrequested=2026-09-14; status=0\nstdout:\n".utf8)
        report.append(successfulOutput); report.append(Data("\nstderr:\n".utf8)); report.append(successfulErrors)
        report.append(Data("\nrequested=2026-09-13; status=1\nstdout:\n".utf8))
        report.append(rejected); report.append(Data("\nstderr:\n".utf8)); report.append(rejectedErrors)
        report.append(Data("\nroot protocol stamp: ".utf8)); report.append(stamp)
        try report.write(to: evidence)
        let failed = try f.cli(["inspect", "--date", "2000-01-01", "--json"])
        defer { safe = failed.join() && safe }
        try #require(failed.join()); #expect(failed.status == 1)
        app.send("close"); try app.expect("closed"); try #require(app.join())
    }
    #if DEBUG
    @Test("Frozen original V1/V2 binaries refuse V3 while their original formats remain usable",
          .enabled(if: ProcessInfo.processInfo.environment["GL_FROZEN_V1_READER"] != nil &&
                   ProcessInfo.processInfo.environment["GL_FROZEN_V2_READER"] != nil))
    func frozenReaderFence() throws {
        let parent = URL(fileURLWithPath: "/private/tmp/gl-root-fence-\(UUID())")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        var safe = true
        defer { if safe { try? FileManager.default.removeItem(at: parent) } }
        var evidence = Data("Each original binary receives its own untouched V3.\n".utf8)
        for name in ["V1", "V2"] {
            let root = parent.appending(path: "managed-\(name)")
            let owner = try #require(try StorageRootAdmission.join(at: root, role: .application))
            let repository = try M3DataBootstrap.open(dataRootURL: root, now: Date(timeIntervalSince1970: 1_789_344_000),
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: owner).repository
            let store = repository.storeURL
            let actual = M3ActualInterval(executionID: UUID(), kind: .focus,
                startedAt: Date(timeIntervalSince1970: 10), endedAt: Date(timeIntervalSince1970: 20), plannedOccurrenceID: nil)
            let content = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [actual], runtime: nil, quarantine: [])
            try repository.install(content)
            try repository.shutdown(); try owner.close()
            let bytes = try Data(contentsOf: store)
            try bytes.write(to: parent.appending(path: "\(name)-v3-before.sqlite"))
            let original = parent.appending(path: "control-\(name).sqlite")
            let control = try name == "V1"
                ? CoreDataM3DataRepository.createV1Fixture(storeURL: original)
                : CoreDataM3DataRepository.open(storeURL: original)
            try control.shutdown()
            let raw = try #require(ProcessInfo.processInfo.environment["GL_FROZEN_\(name)_READER"])
            try #require(raw.hasPrefix("/private/tmp/gl-root-frozen-"))
            for (target, expected) in [(store, Int32(0)), (original, Int32(2))] {
                let beforeNames = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
                let child = try OwnedRootProcess(executable: URL(fileURLWithPath: raw), arguments: [target.path],
                    environment: [:], log: parent.appending(path: "\(name)-\(expected).stderr"))
                defer { safe = child.join() && safe }
                try #require(child.join()); #expect(child.status == expected)
                let errors = try child.capturedErrors(), output = try child.capturedOutput()
                try output.write(to: parent.appending(path: "\(name)-\(expected).stdout"))
                evidence.append(Data("\(name) target=\(target.lastPathComponent) status=\(child.status)\nstdout:\n".utf8))
                evidence.append(output); evidence.append(Data("\nstderr:\n".utf8)); evidence.append(errors)
                let after = try Data(contentsOf: store)
                let unchanged = after == bytes
                if !unchanged { safe = false }
                #expect(unchanged, "Frozen reader must refuse before rewriting the managed authority")
                #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == beforeNames)
                try after.write(to: parent.appending(path: "\(name)-v3-after-\(expected).sqlite"))
                let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType,
                    at: store, options: [NSReadOnlyPersistentStoreOption: true])
                let version = metadata[NSStoreModelVersionIdentifiersKey] as? [String]
                #expect(version == ["M3DataV3"])
                let hashes = [bytes, after].map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
                evidence.append(Data("\nmodel=\(version ?? []) before/after SHA256=\(hashes)\nfiles=\(beforeNames)\nfixture=\(parent.path)\n".utf8))
            }
            if safe {
                let reopenedOwner = try #require(try StorageRootAdmission.join(at: root, role: .application))
                let reopened = try CoreDataM3DataRepository.open(storeURL: store, admission: reopenedOwner)
                #expect(try reopened.loadSnapshot() == content)
                #expect(try reopened.loadStoreMetadata().schemaVersion == 3)
                try reopened.shutdown(); try reopenedOwner.close()
            }
        }
        try evidence.write(to: parent.appending(path: "frozen-reader-evidence.log"))
        try evidence.write(to: URL(fileURLWithPath: "/private/tmp/gl-root-frozen-reader-evidence.log"))
    }
    #endif

}

@Suite("Owned root admission subprocess entry")
struct RootAdmissionProcessEntry {
    @Test @MainActor
    func runOwnedHelper() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raw = environment["GL_ROOT_ADMISSION_OWNED_PARENT"],
              let nonce = environment["GL_ROOT_ADMISSION_NONCE"],
              let mode = environment["GL_ROOT_ADMISSION_MODE"] else { return }
        let parent = URL(fileURLWithPath: raw, isDirectory: true)
        guard parent.path.hasPrefix("/private/tmp/gl-root-process-"),
              try String(contentsOf: parent.appending(path: "harness-nonce"), encoding: .utf8) == nonce else {
            throw StorageRootAdmissionError.invalidPermit
        }
        let root = parent.appending(path: "managed")
        let now = Date(timeIntervalSince1970: 1_789_344_000)
        func signal(_ value: String) { FileHandle.standardOutput.write(Data("ROOT_HELPER:\(value)\n".utf8)) }
        if mode == "owner-refusal" {
            #expect(throws: StorageRootAdmissionError.busy) { _ = try StorageRootAdmission.join(at: root, role: .application) }
            signal("busy"); return
        }
        if mode == "app" {
            let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 0))
            let bootstrap = try AppBootstrap.make(configuration: .live, liveClock: { reading },
                liveTimeZone: TimeZone(secondsFromGMT: 0)!, liveDataStoreURL: root,
                liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
            signal("ready")
            _ = readLine()
            bootstrap.store.beginOrderlySubmissionDrain()
            await bootstrap.store.prepareForOrderlyShutdown()
            signal("closed"); return
        }
        guard mode == "peer" else { throw StorageRootAdmissionError.invalidPermit }
        let owner = try #require(try StorageRootAdmission.join(at: root, role: .command))
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now,
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: owner).repository
        signal("attached")
        while let command = readLine() {
            if command == "exit" { Darwin._exit(0) }
            if command == "probe" {
                #expect(throws: StorageRootAdmissionError.pending) { _ = try repository.loadSnapshot() }
                signal("refused")
            } else { break }
        }
        try repository.shutdown(); try owner.close(); signal("closed")
    }
}

private final class RootProcessBundle: NSObject {}
private final class ProcessRootFixture {
    let parent: URL
    let nonce = UUID().uuidString
    var root: URL { parent.appending(path: "managed") }
    init() throws {
        parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: "gl-root-process-\(UUID())")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        try Data(nonce.utf8).write(to: parent.appending(path: "harness-nonce"))
    }
    func open(_ owner: StorageRootAdmission) throws -> CoreDataM3DataRepository {
        try M3DataBootstrap.open(dataRootURL: root, now: Date(timeIntervalSince1970: 1_789_344_000),
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: owner).repository
    }
    func start(mode: String) throws -> OwnedRootProcess {
        let bundle = Bundle(for: RootProcessBundle.self)
        return try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
            "--test-bundle-path", try #require(bundle.executableURL).path,
            "--testing-library", "swift-testing", "--filter", "RootAdmissionProcessEntry/runOwnedHelper"
        ], environment: ["GL_ROOT_ADMISSION_OWNED_PARENT": parent.path, "GL_ROOT_ADMISSION_NONCE": nonce,
                         "GL_ROOT_ADMISSION_MODE": mode], log: parent.appending(path: "\(UUID()).log"))
    }
    func cli(_ arguments: [String]) throws -> OwnedRootProcess {
        let executable = Bundle(for: RootProcessBundle.self).bundleURL.deletingLastPathComponent().appending(path: "GentleLoopPlanCLI")
        return try OwnedRootProcess(executable: executable, arguments: arguments,
            environment: ["GENTLE_LOOP_CLI_TEST_STORE": root.path, "GENTLE_LOOP_CLI_TEST_NOW": "1789344000",
                          "GENTLE_LOOP_CLI_TEST_TIME_ZONE": "GMT"], log: parent.appending(path: "\(UUID()).log"))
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
        }
        try? FileManager.default.removeItem(at: parent)
    }
}

final class OwnedRootProcess: @unchecked Sendable {
    private let process: Process
    private let input: Pipe
    private let output: Pipe
    private let finished = DispatchSemaphore(value: 0)
    private var joined = false
    private var readers: [RetentionTestWorker] = []
    private let log: FileHandle
    private let logURL: URL
    var status: Int32 { process.terminationStatus }
    init(executable: URL, arguments: [String], environment: [String: String], log url: URL) throws {
        process = Process(); input = Pipe(); output = Pipe(); logURL = url
        FileManager.default.createFile(atPath: url.path, contents: nil)
        log = try FileHandle(forWritingTo: url)
        process.executableURL = executable; process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        process.standardInput = input; process.standardOutput = output; process.standardError = log
        let completion = finished
        process.terminationHandler = { _ in completion.signal() }
        try process.run()
    }
    func capturedErrors() throws -> Data {
        guard joined else { throw StorageRootAdmissionError.busy }
        try log.synchronize()
        return try Data(contentsOf: logURL)
    }
    func capturedOutput() throws -> Data {
        guard joined else { throw StorageRootAdmissionError.busy }
        let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
        try log.write(contentsOf: bytes)
        return bytes
    }
    func send(_ value: String) { try? input.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8)) }
    func expect(_ value: String) throws {
        let output = output.fileHandleForReading, log = log
        let reader = RetentionTestWorker {
            var line = Data()
            while let byte = try output.read(upToCount: 1), !byte.isEmpty {
                line.append(byte)
                if byte == Data([10]) {
                    try log.write(contentsOf: line)
                    if String(data: line, encoding: .utf8) == "ROOT_HELPER:\(value)\n" { return }
                    line.removeAll(keepingCapacity: true)
                }
            }
            throw StorageRootAdmissionError.unavailable
        }
        readers.append(reader)
        try reader.start()
        let complete = reader.join(timeout: .now() + 10)
        try #require(complete, "Owned helper output did not complete; fixture is retained by failed join (a launch-check folder only with GENTLE_LOOP_KEEP_TEST_SCOPES=1)")
        if let error = reader.error { throw error }
    }
    func join() -> Bool {
        if joined { return true }
        try? input.fileHandleForWriting.close()
        guard !process.isRunning || finished.wait(timeout: .now() + 10) == .success else {
            Issue.record("Owned helper did not exit; preserving its fixture (a launch-check folder only with GENTLE_LOOP_KEEP_TEST_SCOPES=1)")
            return false
        }
        guard readers.allSatisfy({ $0.join(timeout: .now() + 10) }) else {
            Issue.record("Owned helper reader did not join; preserving fixture (a launch-check folder only with GENTLE_LOOP_KEEP_TEST_SCOPES=1)")
            return false
        }
        joined = true
        return true
    }
}
