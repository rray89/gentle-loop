#if GL_HISTORY_RELEASE_PROBE && !DEBUG
import Foundation
import GentleLoopCore
@testable import GentleLoopMacUI

/// Built only by the separate optimized, enable-testing probe command. DEBUG
/// stays undefined; this file adds no hook or override to the application.
@MainActor
enum ProductionHistoryReleaseProbe {
    enum Failure: Error { case unexpected(String) }
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure.unexpected(message) }
    }

    static func run() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appending(path: "gentle-loop-history-production-check-\(UUID().uuidString)")
        let now = ISO8601DateFormatter().date(from: "2026-09-18T18:00:00Z")!
        let zone = TimeZone(identifier: "America/Vancouver")!
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 1_000))
        func bootstrap() throws -> GentleLoopAppStore {
            try AppBootstrap.make(configuration: .live, liveClock: { reading }, liveTimeZone: zone,
                liveDataStoreURL: root, liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init).store
        }
        // The normal Release bootstrap creates provenance before any fixture
        // data exists. Only this absent isolated path is ever opened.
        let first = try bootstrap()
        await first.prepareForOrderlyShutdown()
        let owner = try StorageRootAdmission.join(at: root, role: .application)!
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now,
            fallbackTimeZone: zone, makeID: UUID.init, admission: owner).repository
        let initial = try repository.loadSnapshot()
        var configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: initial.runtime!.configuration)
        configuration.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: zone.identifier,
            baselineRules: configuration.workdayRules)
        let oldID = UUID()
        try repository.install(M3DataSnapshot(plannedOccurrences: [], actualIntervals: [
            .init(executionID: oldID, kind: .focus, startedAt: now.addingTimeInterval(-700_000),
                  endedAt: now.addingTimeInterval(-699_000), plannedOccurrenceID: nil)
        ], runtime: .init(deviceID: initial.runtime!.deviceID, configuration: JSONEncoder().encode(configuration),
            session: initial.runtime!.session,
            onboarding: JSONEncoder().encode(OnboardingProgress.completed(configuration: configuration, launchAtLoginEnabled: false)),
            activeExecutionID: nil),
            quarantine: [], deviceIdentities: initial.deviceIdentities))
        try repository.shutdown(); try owner.close()
        if CommandLine.arguments.contains("--prepare-history-fixture") {
            print("Prepared unlaunched production fixture: \(root.path)")
            return
        }
        let app = try bootstrap()
        let model = app.makeHistorySettingsModel()
        await model.openPreview()
        try require(model.preview?.eligibleCount == 1, model.error ?? "Release preview missing")
        await model.confirm()
        try require(model.result != nil && !model.requiresRecovery, model.error ?? "Release clear missing")
        var draft = GentleLoopConfigurationDraft(app.configuration); draft.appearance = .dark
        try await app.updateConfiguration(draft.configuration())
        await app.prepareForOrderlyShutdown()
        let reopened = try bootstrap()
        try require(reopened.configuration.appearance == .dark, "Release successor configuration lost")
        await reopened.prepareForOrderlyShutdown()
        let nextOwner = try StorageRootAdmission.join(at: root, role: .application)!
        let ownership = try M3ProductionHistoryOwnership(admission: nextOwner)
        let next = try M3HistoryRetention.openManaged(ownership: ownership, admission: nextOwner)
        let service = M3HistoryRetention(repository: next, ownership: ownership)
        let preview = try service.preview(at: now)
        // Fault selection is inert in Release, including the actual engine.
        _ = try service.commit(preview, fault: .afterPending)
        let result = try service.repository.loadSnapshot()
        try require(!result.actualIntervals.contains { $0.executionID == oldID }, "Release resurrected history")
        try require(service.repository.rootAdmission?.stamp.generation == 3, "Release second generation missing")
        try service.repository.shutdown(); try service.repository.rootAdmission?.close()
        try FileManager.default.removeItem(at: root)
        print("Release production Settings clear, successor write, relaunch, second clear and inert fault passed")
    }
}
#endif
