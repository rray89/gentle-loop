#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Isolated legacy migration Lab")
struct LegacyMigrationLabTests {
    @Test("copied fixed example imports, reopens and retires JSON writers")
    func successfulExample() throws {
        let scenario = try LegacyMigrationLabScenario()
        defer { try? scenario.clear() }
        let evidence = try scenario.migrate()

        #expect(evidence == .init(plannedCount: 2, actualCount: 2, quarantinedCount: 0, backupCount: 1))
        #expect(!scenario.canRetry)
        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) {
            try FileGentleLoopConfigurationStore(url: scenario.copyURL.appending(path: "configuration-v1.json"))
                .save(LegacyMigrationLabScenario.configuration)
        }
        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) {
            try FileSelectedDayPlanStore(rootURL: scenario.copyURL.appending(path: "selected-day-plans-v1"))
                .replace(LegacyMigrationLabScenario.plan, expectedRevision: 1)
        }
        let session = try FileSessionSnapshotStore.decodeSnapshot(
            from: Data(contentsOf: scenario.copyURL.appending(path: "session-v1.json"))
        )
        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) {
            try FileSessionSnapshotStore(url: scenario.copyURL.appending(path: "session-v1.json")).save(session)
        }
        try scenario.verifySources()
    }

    @Test("pre-adoption failure preserves both copies and Retry imports the same root")
    func failureAndRetry() throws {
        let scenario = try LegacyMigrationLabScenario()
        defer { try? scenario.clear() }
        let originalRoot = scenario.root
        #expect(throws: M3DataBootstrapError.injectedFailure) {
            try scenario.migrate(failBeforeAdoption: true)
        }
        #expect(scenario.canRetry)
        try scenario.verifyNoAdoption()
        try scenario.verifySources()

        let evidence = try scenario.retry()
        #expect(scenario.root == originalRoot)
        #expect(evidence == .init(plannedCount: 2, actualCount: 2, quarantinedCount: 0, backupCount: 2))
        #expect(!scenario.canRetry)
        #expect(throws: LegacyMigrationLabError.retryUnavailable) { try scenario.retry() }
    }

    @Test("malformed noncritical history is quarantined; active identity survives")
    func quarantinedHistory() throws {
        let scenario = try LegacyMigrationLabScenario(example: .malformedHistory)
        defer { try? scenario.clear() }
        #expect(try scenario.migrate() == .init(plannedCount: 2, actualCount: 1, quarantinedCount: 1, backupCount: 1))
        try scenario.verifySources()
    }

    @Test("critical active linkage blocks adoption without modifying source")
    func brokenLinkage() throws {
        let scenario = try LegacyMigrationLabScenario(example: .brokenLinkage)
        defer { try? scenario.clear() }
        #expect(throws: M3DataBootstrapError.criticalLegacyData("runtime")) {
            try scenario.migrate()
        }
        #expect(!scenario.canRetry)
        try scenario.verifyNoAdoption()
        try scenario.verifySources()
    }

    @Test("an unimplemented retention manifest cannot be silently demonstrated as migrated")
    func unknownRetentionEvidenceFailsClosed() throws {
        let scenario = try LegacyMigrationLabScenario()
        defer { try? scenario.clear() }
        let evidence = Data(#"{"historyClearedBefore":1789376400}"#.utf8)
        let manifest = scenario.copyURL.appending(path: "recovery-manifest.json")
        try evidence.write(to: manifest)
        #expect(throws: LegacyMigrationLabError.unsafeExample) { try scenario.migrate() }
        #expect(try Data(contentsOf: manifest) == evidence)
        try scenario.verifyNoAdoption()
    }

    @Test("nested symlinks fail closed for import and cleanup without touching target")
    func rejectsSymlinks() throws {
        let scenario = try LegacyMigrationLabScenario()
        let other = try LegacyMigrationLabScenario()
        defer { try? scenario.clear(); try? other.clear() }
        let link = scenario.copyURL.appending(path: "external-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other.root)
        #expect(throws: LegacyMigrationLabError.unsafeExample) { try scenario.migrate() }
        #expect(throws: LegacyMigrationLabError.unsafeExample) { try scenario.clear() }
        try other.verifySources()
        try FileManager.default.removeItem(at: link)
        try scenario.clear()
        #expect(!FileManager.default.fileExists(atPath: scenario.root.path))
        try other.verifySources()
    }

    @Test("clear removes the owned example, copied source, backups and result store only")
    func clearsOwnedCopies() throws {
        let scenario = try LegacyMigrationLabScenario()
        let independent = try LegacyMigrationLabScenario()
        defer { try? scenario.clear(); try? independent.clear() }
        _ = try scenario.migrate()
        try scenario.clear()
        #expect(!FileManager.default.fileExists(atPath: scenario.root.path))
        try independent.verifySources()
        try scenario.clear() // idempotent
    }

    @Test("scope exit cleans up the current temporary example")
    func scopedCleanup() throws {
        let root: URL
        do {
            let scenario = try LegacyMigrationLabScenario()
            root = scenario.root
            _ = try scenario.migrate()
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor @Test("presentation uses one run, recoverable failure, Retry and Clear")
    func sessionFlow() async throws {
        let session = LegacyMigrationLabSession()
        #expect(session.phase == .ready)
        await session.retry()
        #expect(session.phase == .ready)
        await session.runRecoverableFailure()
        #expect(session.phase == .retryAvailable)
        #expect(!session.isBusy)
        await session.retry()
        #expect(session.phase == .succeeded(.init(plannedCount: 2, actualCount: 2, quarantinedCount: 0, backupCount: 2)))
        try await session.clearLabData()
        #expect(session.phase == .ready)
        await session.runSuccess()
        #expect(session.phase == .succeeded(.init(plannedCount: 2, actualCount: 2, quarantinedCount: 0, backupCount: 1)))
        try await session.clearLabData()
    }
}
#endif
