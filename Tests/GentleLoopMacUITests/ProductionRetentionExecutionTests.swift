import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

/// Portable production checks complement the Debug-only app-observation and
/// interrupted-example tests without introducing Release fixture entry points.
@Suite("A01 production retention execution", .serialized)
struct ProductionRetentionExecutionTests {
    @Test("Production preview and Settings cancel leave the saved authority untouched")
    @MainActor
    func previewAndCancel() async throws {
        let f = try RetentionProductionFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot()
        let bytes = try Data(contentsOf: f.repository.storeURL)
        let service = f.service
        let model = HistorySettingsModel(prepare: { try service.preview(at: RetentionTestData.now) },
            commit: { try service.commit($0) })
        await model.openPreview()
        let preview = try #require(model.preview)
        #expect(preview.sampledCutoff == RetentionTestData.cutoff)
        #expect(preview.context.anchorTimeZoneIdentifier == "America/Vancouver")
        #expect(preview.eligibleCount == 3 && preview.retainedCount == 3)
        model.cancel()
        #expect(model.preview == nil && model.result == nil)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        #expect(try M3HistoryFiles(root: f.root).manifest() == nil)
    }

    @Test("Production clear retains current and crossing history, authored plans and runtime across reopen")
    func clearAndReopen() throws {
        let f = try RetentionProductionFixture(); defer { f.remove() }
        let before = f.original
        let preview = try f.service.preview(at: RetentionTestData.now)
        let result = try f.service.commit(preview)
        #expect(result.removedCount == 3 && result.retainedCount == 3)
        let after = try f.repository.loadSnapshot()
        #expect(after.retentionState?.historyClearedBefore == RetentionTestData.cutoff)
        #expect(after.actualIntervals.contains { $0.startedAt < RetentionTestData.cutoff && $0.endedAt.map { $0 > RetentionTestData.cutoff } == true })
        #expect(after.actualIntervals.contains { $0.endedAt == nil })
        #expect(after.plannedOccurrences == before.plannedOccurrences)
        #expect(after.runtime?.configuration == before.runtime?.configuration)
        #expect(after.runtime?.activeExecutionID == before.runtime?.activeExecutionID)
        #expect(after.deviceIdentities == before.deviceIdentities)
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: #require(after.runtime?.session))
        let oldSession = try JSONDecoder().decode(SessionSnapshot.self, from: #require(before.runtime?.session))
        #expect(session.state.activeIntent == oldSession.state.activeIntent)
        #expect(session.state.commandResultsByID == oldSession.state.commandResultsByID)
        #expect(session.state.completedIntents.count == 1)
        for document in before.planDocuments {
            let retained = try #require(after.planDocuments.first { $0.dateKey == document.dateKey })
            let originalPlan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            let retainedPlan = try JSONDecoder().decode(SelectedDayPlan.self, from: retained.payload)
            #expect(retainedPlan.blocks == originalPlan.blocks && retainedPlan.revision == originalPlan.revision)
            if document.dateKey == "2026-09-16" {
                #expect(retainedPlan.immutableBlockIDs.contains(RetentionTestData.boundID))
            }
        }
        #expect(try M3HistoryFiles(root: f.root).verifiedBackup() == after)
        #expect(try f.reopen() == after)
        #expect(try f.service.commit(preview).removedCount == 0)
    }

    @Test("Production authority deletes before and equal endpoints, retaining whole crossing/current/open intervals",
        arguments: [false, true])
    func exactCutoffInProduction(crossingBoundary: Bool) throws {
        let base = try RetentionTestData.planSnapshot(identity: UUID())
        let runtime = try #require(base.runtime), cutoff = RetentionTestData.cutoff
        func interval(_ start: Double, _ end: Double?, kind: M3ActualKind = .focus) -> M3ActualInterval {
            .init(executionID: UUID(), kind: kind, startedAt: cutoff.addingTimeInterval(start),
                endedAt: end.map { cutoff.addingTimeInterval($0) }, plannedOccurrenceID: nil)
        }
        let old = interval(-300, -200), equal = interval(-120, 0)
        let crossing = interval(-10, 10, kind: .away), current = interval(20, 30), open = interval(40, nil)
        // Equality and crossing cannot coexist in one valid non-overlapping
        // Actual history, so exercise each boundary in its own ordinary store.
        let snapshot = M3DataSnapshot(plannedOccurrences: base.plannedOccurrences,
            actualIntervals: [old, crossingBoundary ? crossing : equal, current, open],
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration,
                session: nil, onboarding: nil, activeExecutionID: open.executionID),
            quarantine: [], planDocuments: base.planDocuments, deviceIdentities: base.deviceIdentities)
        let f = try RetentionProductionFixture(snapshot: snapshot); defer { f.remove() }
        let result = try f.service.commit(f.service.preview(at: RetentionTestData.now))
        #expect(result.removedCount == (crossingBoundary ? 1 : 2))
        let retained = crossingBoundary ? [crossing, current, open] : [current, open]
        #expect(result.retainedCount == retained.count)
        #expect(Set(try f.repository.loadSnapshot().actualIntervals.map(\.executionID)) == Set(retained.map(\.executionID)))
        #expect(try f.reopen().actualIntervals.count == retained.count)
    }

    @Test("A second independent preview becomes stale after the first clear and ordinary saving remains available")
    @MainActor
    func secondPreviewAfterClear() async throws {
        let f = try RetentionProductionFixture(); defer { f.remove() }
        let reading = try JSONDecoder().decode(SessionSnapshot.self, from: #require(f.original.runtime?.session))
            .lastDurableObservation
        try f.close()
        let app = try AppBootstrap.make(configuration: .live, liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "America/Vancouver")!, liveDataStoreURL: f.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init).store
        do {
            let first = app.makeHistorySettingsModel(), second = app.makeHistorySettingsModel()
            await first.openPreview(); await second.openPreview()
            try #require(first.preview != nil && second.preview != nil)
            #expect(first.preview?.id != second.preview?.id)
            await first.confirm()
            try #require(first.result != nil, Comment(rawValue: first.error ?? "first clear failed"))
            await second.confirm()
            #expect(second.result == nil)
            #expect(!second.requiresRecovery)
            #expect(second.error?.contains("changed") == true)
            #expect(second.error?.contains("Open Clear History again") == true)
            var draft = GentleLoopConfigurationDraft(app.configuration)
            draft.appearance = draft.appearance == .dark ? .light : .dark
            let saved = try draft.configuration()
            try await app.updateConfiguration(saved)
            #expect(app.configuration == saved)
        } catch {
            await app.prepareForOrderlyShutdown()
            throw error
        }
        await app.prepareForOrderlyShutdown()
    }
}
