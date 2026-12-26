import CryptoKit
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A19 real launch admission", .serialized)
struct ProductionExecutorAdmissionTests {
    #if DEBUG
    // Debug only: these cases launch owned subprocesses in
    // OwnedTestScope.make(), which Release does not have.
    @Test("Simultaneous first launches construct exactly one runtime and one fresh store")
    func freshRootRace() throws {
        let f = try LaunchProcessFixture()
        let a = try f.start("race", name: "a"), b = try f.start("race", name: "b")
        defer { _ = a.join(); _ = b.join() }
        try a.expect("waiting"); try b.expect("waiting")
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        a.send("go"); b.send("go")
        try a.expect("result"); try b.expect("result")
        let results = try [f.result("a"), f.result("b")]
        #expect(results.sorted() == ["duplicate", "owner"])
        let owner = results[0] == "owner" ? a : b
        let loser = results[0] == "owner" ? b : a
        try #require(loser.join()); #expect(loser.status == 0)
        try owner.expect("activated")
        let events = try f.events()
        for event in ["monitor", "scheduler", "bootstrap", "store-open", "activation"] {
            #expect(events.filter { $0 == event }.count == 1)
        }
        #expect(FileManager.default.fileExists(atPath: f.root.appending(path: StorageRootAdmission.namespace).path))
        owner.send("close"); try owner.expect("drained")
        // Even after durable detach, this live process still owns launch admission.
        let afterDrain = try f.start("duplicate", name: "after-drain")
        defer { _ = afterDrain.join() }
        try afterDrain.expect("result"); try #require(afterDrain.join())
        #expect(try f.result("after-drain") == "duplicate")
        owner.send("exit"); try #require(owner.join()); #expect(owner.status == 0)
        let reopen = try f.start("owner", name: "reopen")
        defer { _ = reopen.join() }
        try reopen.expect("result"); #expect(try f.result("reopen") == "owner")
        reopen.send("close"); try reopen.expect("drained"); reopen.send("exit")
        try #require(reopen.join())
    }

    @Test("A starting owner queues authenticated activation before any root is created")
    func startingOwner() throws {
        let f = try LaunchProcessFixture()
        let owner = try f.start("starting", name: "owner")
        defer { _ = owner.join() }
        try owner.expect("admitted")
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        let contender = try f.start("duplicate", name: "contender")
        defer { _ = contender.join() }
        try contender.expect("result"); try #require(contender.join())
        #expect(try f.result("contender") == "duplicate")
        #expect(try f.events().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        owner.send("ready"); try owner.expect("result"); try owner.expect("activated")
        #expect(try f.events().filter { $0 == "activation" }.count == 1)
        owner.send("close"); try owner.expect("drained"); owner.send("exit")
        try #require(owner.join())
    }

    @Test("Process loss releases the kernel guard; stale sockets cannot prevent a new owner")
    func crashRelease() throws {
        let f = try LaunchProcessFixture()
        let first = try f.start("starting", name: "first")
        defer { _ = first.join() }
        try first.expect("admitted"); first.send("crash")
        try #require(first.join()); #expect(first.status == 0)
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        let second = try f.start("owner", name: "second")
        defer { _ = second.join() }
        try second.expect("result"); #expect(try f.result("second") == "owner")
        second.send("close"); try second.expect("drained"); second.send("exit")
        try #require(second.join())
    }

    @Test("Unknown lock holder refuses without bootstrap, data alert, or takeover")
    func unknownOwner() throws {
        let f = try LaunchProcessFixture()
        let unknown = try f.start("unknown", name: "unknown")
        defer { _ = unknown.join() }
        try unknown.expect("admitted")
        let contender = try f.start("refused", name: "contender")
        defer { _ = contender.join() }
        try contender.expect("result"); try #require(contender.join())
        #expect(try f.result("contender") == "refused")
        #expect(try f.events().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        unknown.send("exit"); try #require(unknown.join())
    }

    @Test("A second same-process call cannot close the winning POSIX lock")
    func reentryAndIndependentScopes() throws {
        let f = try LaunchProcessFixture(), other = try LaunchProcessFixture()
        let owner = try f.start("reentry", name: "owner")
        let independent = try other.start("owner", name: "lab-equivalent")
        defer { _ = owner.join(); _ = independent.join() }
        try owner.expect("result"); try owner.expect("reentry-refused")
        try independent.expect("result")
        #expect(try other.result("lab-equivalent") == "owner")
        let duplicate = try f.start("duplicate", name: "duplicate")
        defer { _ = duplicate.join() }
        try duplicate.expect("result"); try #require(duplicate.join())
        #expect(try f.result("duplicate") == "duplicate")
        #expect(try other.events().filter { $0 == "activation" }.isEmpty)
        owner.send("close"); try owner.expect("drained"); owner.send("exit")
        independent.send("close"); try independent.expect("drained"); independent.send("exit")
        try #require(owner.join()); try #require(independent.join())
    }

    @Test("Stale process identities and conflicting scopes are refused over the actual socket")
    func forgedIdentityAndScope() throws {
        let f = try LaunchProcessFixture()
        let owner = try f.start("owner", name: "owner")
        defer { _ = owner.join() }
        try owner.expect("result")
        let before = try f.storeBytes()
        for fault in ["start", "scope", "missing", "negative"] { try f.sendInvalidRequest(fault) }
        #expect(try f.events().filter { $0 == "activation" }.isEmpty)
        #expect(try f.storeBytes() == before)
        // Delayed first byte exercises Darwin accept's inherited O_NONBLOCK.
        try f.sendValidRequestAfterDelay()
        try owner.expect("activated")
        #expect(try f.storeBytes() == before)
        owner.send("close"); try owner.expect("drained"); owner.send("exit")
        try #require(owner.join())
    }

    @Test("A bootstrap failure retains launch ownership and lower-layer busy is not a duplicate")
    func failedBootstrapRetainsOwnership() throws {
        let f = try LaunchProcessFixture()
        let owner = try f.start("bootstrap-failure", name: "owner")
        defer { _ = owner.join() }
        try owner.expect("admitted")
        let duplicate = try f.start("duplicate", name: "duplicate")
        defer { _ = duplicate.join() }
        try duplicate.expect("result"); try #require(duplicate.join())
        #expect(try f.result("duplicate") == "duplicate")
        #expect(try f.events().isEmpty)
        owner.send("exit"); try #require(owner.join())
    }

    @Test("Malformed authenticated ACK is a launch refusal; checkpoint failure keeps ownership")
    func malformedAndCheckpointFailure() throws {
        for mode in ["malformed", "checkpoint-failure"] {
            let f = try LaunchProcessFixture()
            let owner = try f.start(mode, name: "owner")
            defer { _ = owner.join() }
            try owner.expect("admitted")
            let contender = try f.start(mode == "malformed" ? "refused" : "duplicate", name: "contender")
            defer { _ = contender.join() }
            try contender.expect("result"); try #require(contender.join())
            #expect(try f.result("contender") == (mode == "malformed" ? "refused" : "duplicate"))
            #expect(try f.events().isEmpty)
            owner.send("exit"); try #require(owner.join())
        }
    }

    @Test("Managed CLI commands and an actual UI fixture coexist with the admitted owner")
    func cliAndFixture() throws {
        let f = try LaunchProcessFixture()
        let owner = try f.start("owner", name: "owner")
        defer { _ = owner.join() }
        try owner.expect("result")
        let cli = try f.cli()
        defer { _ = cli.join() }
        try #require(cli.join()); #expect(cli.status == 0)
        #expect(String(data: try cli.capturedOutput(), encoding: .utf8)?.contains("inspected") == true)
        let fixture = try f.start("fixture", name: "fixture")
        defer { _ = fixture.join() }
        try fixture.expect("result"); try #require(fixture.join()); #expect(fixture.status == 0)
        #expect(try f.result("fixture") == "fixture")
        #expect(try f.events().filter { $0 == "activation" }.isEmpty)
        owner.send("close"); try owner.expect("drained"); owner.send("exit")
        try #require(owner.join())
    }

    @Test("A real same-user process with unrelated executable identity cannot receive activation")
    func unrelatedExecutable() throws {
        let f = try LaunchProcessFixture()
        let python = """
        import os,sys,socket,fcntl
        scope=sys.argv[1]
        with open(os.path.join(scope,'test-owner-pid'),'w') as out: out.write(str(os.getpid()))
        print('ROOT_HELPER:pid',flush=True)
        endpoint=sys.stdin.readline().strip()
        server=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM)
        server.bind(os.path.join(scope,endpoint)); server.listen(1); server.settimeout(3)
        lock=os.open(os.path.join(scope,'executor.lock'),os.O_CREAT|os.O_RDWR,0o600)
        fcntl.lockf(lock,fcntl.LOCK_EX|fcntl.LOCK_NB,1)
        print('ROOT_HELPER:admitted',flush=True)
        client,_=server.accept(); client.settimeout(3)
        data=client.recv(1024)
        with open(os.path.join(scope,'received-count'),'w') as out: out.write(str(len(data)))
        client.close()
        print('ROOT_HELPER:rejected',flush=True)
        sys.stdin.readline()
        """
        let unknown = try OwnedRootProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", python, f.scope.directory.path], environment: [:], log: f.scope.directory.appending(path: "unrelated.log"))
        defer { _ = unknown.join() }
        try unknown.expect("pid")
        let pid = try #require(Int32(String(contentsOf: f.scope.directory.appending(path: "test-owner-pid"), encoding: .utf8)))
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
        let key = "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
        unknown.send(SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() + ".s")
        try unknown.expect("admitted")
        let contender = try f.start("refused", name: "contender")
        defer { _ = contender.join() }
        try contender.expect("result"); try #require(contender.join())
        try unknown.expect("rejected")
        #expect(try String(contentsOf: f.scope.directory.appending(path: "received-count"), encoding: .utf8) == "0")
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
        unknown.send("exit"); try #require(unknown.join()); #expect(unknown.status == 0)
    }
    #endif

    @Test("Shipping constructor order and Release-independent scope resolution remain explicit")
    func entryOrderAndScopes() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let entry = try String(contentsOf: repository.appending(path: "Apps/GentleLoopMac/App/GentleLoopApp.swift"), encoding: .utf8)
        let admission = try #require(entry.range(of: "M3ProductionExecutorAdmission.start("))
        for constructor in ["SystemClockSource()", "SystemDeadlinePresenceMonitor(", "ContinuousRuntimeWakeScheduler()", "LiveDataStoreRoot.defaultURL()", "AppBootstrap.make(", "SystemScheduleNotificationScheduler()", "PersistentStatusItemController("] {
            #expect(admission.lowerBound < (try #require(entry.range(of: constructor))).lowerBound)
        }
        let plain = try M3ExecutorLaunchScope.resolve(arguments: [])
        let hostile = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-temporary-store", "/private/tmp/not-a-scope", "--gl-history-production-check-root", "/private/tmp/old-profile"])
        #expect(plain.identity == hostile.identity)
        #expect(plain.isolatedDataRoot == nil)
        #expect(throws: M3ExecutorAdmissionError.unsafeScope) {
            _ = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", "/private/tmp/not-a-scope"])
        }
    }
}

#if DEBUG
// Debug only: the subprocess entry and fixture for the cases above.
@Suite("A19 owned subprocess entry")
struct ProductionExecutorProcessEntry {
    @Test @MainActor func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_A19_SCOPE"], let mode = env["GL_A19_MODE"], let name = env["GL_A19_NAME"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        let root = try #require(scope.isolatedDataRoot)
        func signal(_ value: String) { FileHandle.standardOutput.write(Data("ROOT_HELPER:\(value)\n".utf8)) }
        func result(_ value: String) throws {
            try Data(value.utf8).write(to: scope.directory.appending(path: "result-\(name)"))
            signal("result")
        }
        func command() async -> String? { await Task.detached { readLine() }.value }
        func event(_ value: String) {
            let fd = Darwin.open(scope.directory.appending(path: "events").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            let bytes = Array("\(value)\n".utf8)
            _ = write(fd, bytes, bytes.count)
        }
        if mode == "fixture" {
            let fixtureURL = URL(fileURLWithPath: "/private/tmp/gentle-loop-a19-fixture-\(UUID())")
            defer { try? FileManager.default.removeItem(at: fixtureURL) }
            let configuration = UIFixtureConfiguration(host: .popover, fixture: .focusAfternoon,
                wallTime: Date(timeIntervalSince1970: 1_785_100_680), timeZoneIdentifier: "America/Vancouver",
                appearance: .light, temporaryStoreURL: fixtureURL)
            let app = try AppBootstrap.make(configuration: .uiTest(configuration),
                liveClock: { configuration.clockReading }, liveTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init)
            #expect(app.host == .popover)
            await app.store.prepareForOrderlyShutdown()
            try result("fixture"); return
        }
        if mode == "malformed" || mode == "checkpoint-failure" {
            guard case .owner(let owner) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
            if mode == "malformed" { owner.sendMalformedAcknowledgmentForTesting() }
            else {
                let snapshots = FailingLaunchShutdownSnapshots()
                let reading = ClockReading(wallTime: Date(timeIntervalSince1970: 1_789_344_000), continuousTime: .init(scopeID: UUID(), seconds: 0))
                let initial = SessionState(activeIntent: nil, automation: .running,
                    completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:])
                let coordinator = try SessionPersistenceCoordinator.open(fileStore: snapshots, initialState: initial,
                    launchReading: reading, timeZoneIdentifier: "GMT", makeID: UUID.init)
                let timeline = try TodayTimelineSeedFactory.empty(at: reading.wallTime, timeZone: TimeZone(secondsFromGMT: 0)!)
                let store = GentleLoopAppStore(sessionState: coordinator.launchState, sessionPersistence: coordinator,
                    timeline: timeline, timeZone: TimeZone(secondsFromGMT: 0)!, clock: { reading }, makeID: UUID.init)
                await store.prepareForOrderlyShutdown()
                #expect(try snapshots.load()?.processLifecycle == .running)
                #expect(snapshots.failed)
            }
            signal("admitted"); _ = await command(); return
        }
        if mode == "unknown" {
            let fd = Darwin.open(scope.directory.appending(path: "executor.lock").path, O_RDWR | O_CREAT, 0o600)
            defer { Darwin.close(fd) }
            var lock = flock(); lock.l_type = Int16(F_WRLCK); lock.l_whence = Int16(SEEK_SET); lock.l_len = 1
            try #require(fcntl(fd, F_SETLK, &lock) == 0)
            signal("admitted"); _ = await command(); return
        }
        if mode == "race" { signal("waiting"); _ = await command() }
        if mode == "bootstrap-failure" {
            #expect(throws: StorageRootAdmissionError.busy) {
                _ = try M3ProductionExecutorAdmission.start(scope: scope) { _ -> Bool in
                    throw StorageRootAdmissionError.busy
                }
            }
            signal("admitted"); _ = await command(); return
        }
        if mode == "starting" {
            guard case .owner(let owner) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
            signal("admitted")
            if await command() == "crash" { Darwin._exit(0) }
            let bootstrap = try makeBootstrap(owner)
            try result("owner")
            owner.readyToActivate { event("activation"); signal("activated") }
            _ = await command()
            bootstrap.store.beginOrderlySubmissionDrain(); await bootstrap.store.prepareForOrderlyShutdown()
            signal("drained"); _ = await command(); return
        }
        do {
            guard let pair = try M3ProductionExecutorAdmission.start(scope: scope, construct: { owner in
                (owner, try makeBootstrap(owner))
            }) else { try result("duplicate"); return }
            try result("owner")
            pair.0.readyToActivate { event("activation"); signal("activated") }
            if mode == "reentry" {
                #expect(throws: M3ExecutorAdmissionError.unavailable) { _ = try M3ProductionExecutorAdmission.enter(scope: scope) }
                signal("reentry-refused")
            }
            _ = await command()
            pair.1.store.beginOrderlySubmissionDrain(); await pair.1.store.prepareForOrderlyShutdown()
            signal("drained"); _ = await command()
        } catch let error as M3ExecutorAdmissionError {
            guard mode == "refused" else { throw error }
            try result("refused")
        }
        func makeBootstrap(_ owner: M3ProductionExecutorAdmission) throws -> AppBootstrap {
            event("monitor") // Injected monitor factory: no global GUI observers.
            let scheduler = ContinuousRuntimeWakeScheduler()
            event("scheduler"); event("bootstrap")
            let now = Date(timeIntervalSince1970: 1_789_344_000)
            let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 0))
            let result = try AppBootstrap.make(configuration: .live, liveClock: { reading },
                liveTimeZone: TimeZone(secondsFromGMT: 0)!, liveDataStoreURL: root,
                liveRuntimeScheduler: scheduler,
                liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
            event("store-open")
            try Data(String(getpid()).utf8).write(to: scope.directory.appending(path: "test-owner-pid"))
            return result
        }
    }
}

private final class LaunchProcessBundle: NSObject {}
private struct LaunchProcessFixture {
    let scope: M3ExecutorLaunchScope
    var root: URL { scope.isolatedDataRoot! }
    init() throws { scope = try OwnedTestScope.make() }
    func start(_ mode: String, name: String) throws -> OwnedRootProcess {
        let bundle = Bundle(for: LaunchProcessBundle.self)
        return try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
            "--test-bundle-path", try #require(bundle.executableURL).path,
            "--testing-library", "swift-testing", "--filter", "ProductionExecutorProcessEntry/run"
        ], environment: ["GL_A19_SCOPE": scope.directory.path, "GL_A19_MODE": mode, "GL_A19_NAME": name],
           log: scope.directory.appending(path: "\(name).log"))
    }
    func cli() throws -> OwnedRootProcess {
        let executable = Bundle(for: LaunchProcessBundle.self).bundleURL.deletingLastPathComponent().appending(path: "GentleLoopPlanCLI")
        return try OwnedRootProcess(executable: executable, arguments: ["inspect", "--date", "2026-09-14", "--json"],
            environment: ["GENTLE_LOOP_CLI_TEST_STORE": root.path, "GENTLE_LOOP_CLI_TEST_NOW": "1789344000", "GENTLE_LOOP_CLI_TEST_TIME_ZONE": "GMT"],
            log: scope.directory.appending(path: "cli.log"))
    }
    func result(_ name: String) throws -> String {
        try String(contentsOf: scope.directory.appending(path: "result-\(name)"), encoding: .utf8)
    }
    func storeBytes() throws -> [String: Data] {
        var bytes: [String: Data] = [:]
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in files where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            bytes[url.path] = try Data(contentsOf: url)
        }
        return bytes
    }
    func sendInvalidRequest(_ fault: String) throws { try rawRequest(fault: fault, delay: false) }
    func sendValidRequestAfterDelay() throws { try rawRequest(fault: nil, delay: true) }
    private func rawRequest(fault: String?, delay: Bool) throws {
        let pid = try #require(Int32(String(contentsOf: scope.directory.appending(path: "test-owner-pid"), encoding: .utf8)))
        var owner = proc_bsdinfo(), client = proc_bsdinfo(), directory = stat()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &owner, infoSize) == infoSize)
        try #require(proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &client, infoSize) == infoSize)
        try #require(lstat(scope.directory.path, &directory) == 0)
        let key = "\(pid):\(owner.pbi_start_tvsec):\(owner.pbi_start_tvusec)"
        let endpoint = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() + ".s"
        let path = scope.directory.appending(path: endpoint).path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0); defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0), one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(connected == 0)
        if delay { Thread.sleep(forTimeInterval: 0.15) }
        let nonce = UUID().uuidString
        let message: [String: Any] = [
            "scope": fault == "scope" ? "production:conflict" : "\(scope.identity):\(directory.st_dev):\(directory.st_ino)",
            "nonce": nonce,
            "process": ["pid": fault == "missing" ? Int32.max : fault == "negative" ? -1 : getpid(),
                        "seconds": fault == "start" ? 0 : client.pbi_start_tvsec,
                        "microseconds": client.pbi_start_tvusec],
        ]
        var bytes = try JSONSerialization.data(withJSONObject: message); bytes.append(10)
        try #require(bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) } == bytes.count)
        var response = [UInt8](repeating: 0, count: 1024)
        let count = recv(fd, &response, response.count, 0)
        if fault != nil { #expect(count == 0) }
        else {
            try #require(count > 0)
            let object = try #require(JSONSerialization.jsonObject(with: Data(response.prefix(count))) as? [String: Any])
            #expect(object["nonce"] as? String == nonce)
        }
    }
    func events() throws -> [String] {
        let url = scope.directory.appending(path: "events")
        if !FileManager.default.fileExists(atPath: url.path) { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}

private final class FailingLaunchShutdownSnapshots: SessionSnapshotStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: SessionSnapshot?
    private var didFail = false
    var failed: Bool { lock.withLock { didFail } }
    func load() throws -> SessionSnapshot? { lock.withLock { snapshot } }
    func save(_ value: SessionSnapshot) throws {
        try lock.withLock {
            if snapshot != nil { didFail = true; throw SessionSnapshotStoreError.invalidSnapshot }
            snapshot = value
        }
    }
}
#endif
