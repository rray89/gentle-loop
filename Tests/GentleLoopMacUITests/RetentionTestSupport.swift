import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

#if DEBUG
typealias RetentionTestDirectory = M3HistoryExampleOwnership
#else
/// A fresh directory for test bytes. It grants no History ownership capability.
struct RetentionTestDirectory: Sendable {
    let root: URL
    private let marker: Data

    static func create() throws -> Self {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "gentle-loop-retention-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let marker = Data(UUID().uuidString.utf8)
        // Inventory tests classify this synthetic artifact; it is never passed
        // to the production ownership/admission implementation.
        try marker.write(to: root.appending(path: ".history-example-owner"))
        return Self(root: root, marker: marker)
    }

    func validate() throws {
        guard try Data(contentsOf: root.appending(path: ".history-example-owner")) == marker else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}
#endif

enum RetentionTestData {
    static let now = ISO8601DateFormatter().date(from: "2026-09-18T18:00:00Z")!
    static let cutoff = ISO8601DateFormatter().date(from: "2026-09-14T07:00:00Z")!
    static let boundID = UUID(uuidString: "A0600000-0000-0000-0000-000000000099")!

    static func planSnapshot(identity: UUID) throws -> M3DataSnapshot {
        #if DEBUG
        return try TemporalLabScheduleInspectorSample.make(identity: identity)
        #else
        let date = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
        let zone = TimeZone(identifier: "America/Vancouver")!
        let block = SelectedDayPlanBlock(id: boundID, kind: .focus,
            startMinute: 780, endMinute: 810, note: "Retained authored plan")
        let plan = SelectedDayPlan(date: date, revision: 1, blocks: [block])
        let configuration = GentleLoopConfiguration(workdayRules: Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 18, minute: 0))
        }, routineCadence: .recommended, scheduleRules: [])
        return try M3DataSnapshot(plannedOccurrences: [
            .init(occurrenceID: block.id, dateKey: date.storageKey, planRevision: plan.revision, kind: .focus,
                startsAt: SelectedDayPlanTime.instant(on: date, minute: block.startMinute, in: zone),
                endsAt: SelectedDayPlanTime.instant(on: date, minute: block.endMinute, in: zone),
                anchorTimeZoneIdentifier: zone.identifier)
        ], actualIntervals: [], runtime: .init(deviceID: identity,
            configuration: M3HistoryFiles.encode(configuration), session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: [], planDocuments: [.init(dateKey: date.storageKey, payload: M3HistoryFiles.encode(plan))],
            deviceIdentities: [.init(deviceID: identity, createdAt: now)])
        #endif
    }

    static func historySnapshot() throws -> M3DataSnapshot {
        #if DEBUG
        return try HistoryRetentionLabScenario.sample()
        #else
        let base = try planSnapshot(identity: UUID()), scope = UUID()
        func intent(start: Date, duration: TimeInterval) -> Intent {
            .init(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: .init(wallStartedAt: start,
                    continuousStartedAt: .init(scopeID: scope, seconds: 0), plannedDuration: duration))
        }
        let active = intent(start: now.addingTimeInterval(-600), duration: 1_800)
        let completed: [CompletedIntent] = [(-7_200.0, -6_000.0), (-3_600, -120), (3_600, 4_200)].map { start, end in
            .init(intent: intent(start: cutoff.addingTimeInterval(start), duration: end - start),
                endedAt: cutoff.addingTimeInterval(end), reason: .completed)
        }
        let state = SessionState(activeIntent: active, automation: .running, completedIntents: completed,
            routineCompletedFocusCount: 7, commandResultsByID: [UUID(): .applied])
        let session = SessionSnapshot(state: state, lastDurableObservation: .init(wallTime: now,
            continuousTime: .init(scopeID: scope, seconds: 600)), greatestTrustedWallTime: now,
            processLifecycle: .running, timeZoneIdentifier: "America/Vancouver")
        var actuals = try M3SessionSnapshotStore.actuals(from: session)
        actuals.append(.init(executionID: UUID(), kind: .away, startedAt: cutoff.addingTimeInterval(-60),
            endedAt: cutoff.addingTimeInterval(60), plannedOccurrenceID: nil))
        actuals.append(.init(executionID: UUID(), kind: .focus, startedAt: cutoff.addingTimeInterval(-5_000),
            endedAt: cutoff.addingTimeInterval(-4_500), plannedOccurrenceID: boundID))
        let runtime = try #require(base.runtime)
        return try .init(plannedOccurrences: base.plannedOccurrences, actualIntervals: actuals,
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration,
                session: M3HistoryFiles.encode(session), onboarding: nil, activeExecutionID: active.id),
            quarantine: [], planDocuments: base.planDocuments, deviceIdentities: base.deviceIdentities)
        #endif
    }
}

/// The ordinary production admission and bootstrap on an absent synthetic root.
/// No Lab marker, arbitrary-root adoption, UI hook or fault injection is used.
final class RetentionProductionFixture {
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appending(path: "gentle-loop-production-retention-test-\(UUID().uuidString)")
    let service: M3HistoryRetention
    let ownership: M3ProductionHistoryOwnership
    let original: M3DataSnapshot
    var repository: CoreDataM3DataRepository { service.repository }

    init(snapshot: M3DataSnapshot? = nil) throws {
        let admission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        try M3RetentionCopyRegistry.createProductionFresh(admission: admission)
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: RetentionTestData.now,
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!, makeID: UUID.init,
            admission: admission).repository
        do {
            let sample = try snapshot ?? RetentionTestData.historySnapshot()
            let runtime = try #require(sample.runtime)
            var configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            configuration.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: "America/Vancouver",
                baselineRules: configuration.workdayRules)
            try repository.install(.init(plannedOccurrences: sample.plannedOccurrences,
                actualIntervals: sample.actualIntervals,
                runtime: .init(deviceID: runtime.deviceID, configuration: M3HistoryFiles.encode(configuration),
                    session: runtime.session, onboarding: runtime.onboarding, activeExecutionID: runtime.activeExecutionID),
                quarantine: sample.quarantine, planDocuments: sample.planDocuments,
                deviceIdentities: sample.deviceIdentities))
            original = try repository.loadSnapshot()
            ownership = try M3ProductionHistoryOwnership(admission: admission)
            service = M3HistoryRetention(repository: repository, ownership: ownership)
        } catch {
            try? repository.shutdown(); try? admission.close()
            throw error
        }
    }

    func close() throws { try repository.shutdown(); try repository.rootAdmission?.close() }

    func reopen() throws -> M3DataSnapshot {
        try close()
        let admission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        do {
            let repository = try M3DataBootstrap.open(dataRootURL: root, now: RetentionTestData.now,
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!, makeID: UUID.init,
                admission: admission).repository
            service.replaceRepository(repository)
            return try repository.loadSnapshot()
        } catch { try? admission.close(); throw error }
    }

    func remove() { try? close(); try? FileManager.default.removeItem(at: root) }
}
