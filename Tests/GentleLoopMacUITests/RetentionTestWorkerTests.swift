import Foundation
import Testing

@Suite("Retention test worker lifecycle", .serialized)
struct RetentionTestWorkerTests {
    @Test("Explicit start writes once, completion is repeatable, and a joined worker cannot restart")
    func completion() throws {
        let root = try fixtureRoot(), payload = root.appending(path: "payload")
        var safeToClean = true
        defer { if safeToClean { try? FileManager.default.removeItem(at: root) } }
        let worker = RetentionTestWorker { try Data("complete".utf8).write(to: payload) }
        defer {
            safeToClean = worker.join(timeout: .now() + 5)
            #expect(safeToClean, "Retaining unfinished synthetic worker fixture \(root.path)")
        }
        #expect(!FileManager.default.fileExists(atPath: payload.path))
        try worker.start()
        try #require(worker.started.wait(timeout: .now() + 5) == .success)
        try #require(worker.join(timeout: .now() + 5))
        #expect(worker.wait(timeout: .now()) == .success)
        #expect(worker.join(timeout: .now()))
        #expect(worker.error == nil)
        #expect(try Data(contentsOf: payload) == Data("complete".utf8))
        #expect(throws: RetentionTestWorker.StartError.alreadyStartedOrJoined) { try worker.start() }
    }

    @Test("Early throw releases and joins before cleanup, including cancellation before start", arguments: [false, true])
    func earlyExit(_ start: Bool) throws {
        let root = try fixtureRoot(), payload = root.appending(path: "payload")
        let release = DispatchSemaphore(value: 0)
        let worker = RetentionTestWorker {
            guard release.wait(timeout: .now() + 5) == .success else { throw WorkerLifecycleError.timeout }
            try Data("finished before cleanup".utf8).write(to: payload)
        }
        func parentScope() throws {
            var safeToClean = true
            defer { if safeToClean { try? FileManager.default.removeItem(at: root) } }
            defer {
                safeToClean = worker.join(releasing: { release.signal() }, timeout: .now() + 5)
                #expect(safeToClean, "Retaining unfinished synthetic worker fixture \(root.path)")
            }
            if start {
                try worker.start()
                try #require(worker.started.wait(timeout: .now() + 5) == .success)
            }
            throw WorkerLifecycleError.injected
        }
        #expect(throws: WorkerLifecycleError.injected) { try parentScope() }
        #expect(worker.error == nil, "If cleanup raced the worker, its actual file write would fail")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(worker.join(timeout: .now()))
        #expect(throws: RetentionTestWorker.StartError.alreadyStartedOrJoined) { try worker.start() }
    }

    @Test("A timed-out join preserves fixture bytes until the controlled late worker finishes")
    func timeoutPreservesFixture() throws {
        let root = try fixtureRoot(), payload = root.appending(path: "payload")
        let original = Data("retain while worker lives".utf8)
        try original.write(to: payload)
        let release = DispatchSemaphore(value: 0)
        let worker = RetentionTestWorker {
            guard release.wait(timeout: .now() + 5) == .success else { throw WorkerLifecycleError.timeout }
            try Data("late write completed".utf8).write(to: payload)
        }
        defer {
            let joined = worker.join(releasing: { release.signal() }, timeout: .now() + 5)
            #expect(joined, "Retaining unfinished synthetic worker fixture \(root.path)")
            if joined { try? FileManager.default.removeItem(at: root) }
        }
        try worker.start()
        try #require(worker.started.wait(timeout: .now() + 5) == .success)
        let joined = worker.join(timeout: .now())
        if joined { try FileManager.default.removeItem(at: root) }
        #expect(!joined)
        #expect(try Data(contentsOf: payload) == original)
        release.signal()
        try #require(worker.join(timeout: .now() + 5))
        #expect(worker.error == nil)
        #expect(try Data(contentsOf: payload) == Data("late write completed".utf8))
    }
}

private enum WorkerLifecycleError: Error, Equatable { case timeout, injected }

private func fixtureRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "GentleLoopRetentionTestWorker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}
