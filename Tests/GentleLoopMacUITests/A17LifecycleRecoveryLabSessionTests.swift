#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A17 lifecycle recovery example selection") @MainActor
struct A17LifecycleRecoveryLabSessionTests {
    @Test("new example preserves prior data and selected store survives reopen")
    func newExampleKeepsPriorAndPersistsSelection() throws {
        let root = temporaryRoot()
        var sessions: [A17LifecycleRecoveryLabSession] = []
        var repositories: [CoreDataM3DataRepository] = []
        defer {
            sessions.forEach { try? $0.shutdownForTesting() }
            repositories.forEach { try? $0.shutdown() }
            try? FileManager.default.removeItem(at: root)
        }

        let session = try A17LifecycleRecoveryLabSession.openForTesting(in: root)
        sessions.append(session)
        let firstStorePath = session.storePath
        session.currentTime = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60)
        try session.recordRunningCheckpoint()
        let firstSnapshot = session.snapshot

        try session.createNewExample()
        let secondStorePath = session.storePath
        let secondSeed = session.snapshot
        #expect(secondStorePath != firstStorePath)
        #expect(FileManager.default.fileExists(atPath: firstStorePath))
        #expect(session.snapshot.actualIntervals.contains { $0.endedAt == nil && $0.kind == .focus })
        #expect(session.clock.read().wallTime == A17LifecycleRecoveryLabScenario.initialTime)

        let firstRepository = try CoreDataM3DataRepository.open(
            storeURL: URL(fileURLWithPath: firstStorePath)
        )
        repositories.append(firstRepository)
        #expect(try firstRepository.loadSnapshot() == firstSnapshot)

        session.currentTime = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60)
        try session.recordRunningCheckpoint()
        let secondSnapshot = session.snapshot
        try session.shutdownForTesting()

        let reopened = try A17LifecycleRecoveryLabSession.openForTesting(in: root)
        sessions.append(reopened)
        #expect(reopened.storePath == secondStorePath)
        #expect(reopened.snapshot == secondSnapshot)
        #expect(reopened.snapshot != secondSeed)
    }

    @Test("selection write failure keeps prior example selected and intact")
    func selectionFailurePreservesPreviousSelection() throws {
        let root = temporaryRoot()
        var sessions: [A17LifecycleRecoveryLabSession] = []
        defer {
            sessions.forEach { try? $0.shutdownForTesting() }
            try? FileManager.default.removeItem(at: root)
        }

        let session = try A17LifecycleRecoveryLabSession.openForTesting(in: root)
        sessions.append(session)
        let priorStorePath = session.storePath
        let selectionURL = root.appending(path: "selected-example-v1.json")
        let priorSelectionData = try Data(contentsOf: selectionURL)
        session.currentTime = A17LifecycleRecoveryLabScenario.initialTime.addingTimeInterval(60)
        try session.recordRunningCheckpoint()
        let priorSnapshot = session.snapshot
        session.failNextSelectionCommitForTesting()

        #expect(throws: A17LifecycleRecoveryLabSessionError.selectionCommitFailedForTesting) {
            try session.createNewExample()
        }
        #expect(session.storePath == priorStorePath)
        #expect(session.snapshot == priorSnapshot)
        #expect(FileManager.default.fileExists(atPath: priorStorePath))
        #expect(try Data(contentsOf: selectionURL) == priorSelectionData)
        let retainedExamples = try FileManager.default.contentsOfDirectory(
            at: root.appending(path: "Examples"),
            includingPropertiesForKeys: nil
        )
        #expect(retainedExamples.count == 1)

        try session.shutdownForTesting()
        let reopened = try A17LifecycleRecoveryLabSession.openForTesting(in: root)
        sessions.append(reopened)
        #expect(reopened.storePath == priorStorePath)
        #expect(reopened.snapshot == priorSnapshot)
    }

    private func temporaryRoot() -> URL {
        URL(fileURLWithPath: "/private/tmp/gentle-loop-a17-session-" + UUID().uuidString)
    }
}
#endif
