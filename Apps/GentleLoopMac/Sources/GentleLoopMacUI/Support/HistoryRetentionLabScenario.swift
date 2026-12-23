#if DEBUG
import Foundation
import GentleLoopCore

/// Always creates its own data. It has no path/import initializer and never
/// borrows the live app store, Lab timeline, preferences or Mac time zone.
final class HistoryRetentionLabScenario {
    static let now = ISO8601DateFormatter().date(from: "2026-09-18T18:00:00Z")!
    static let cutoff = ISO8601DateFormatter().date(from: "2026-09-14T07:00:00Z")!
    static let deletedMarker = "synthetic-old-history-payload-a01"
    let ownership: M3HistoryExampleOwnership
    let service: M3HistoryRetention
    var repository: CoreDataM3DataRepository { service.repository }
    let original: M3DataSnapshot

    init(managed: Bool = false) throws {
        let pair = try managed ? M3HistoryExampleOwnership.createManaged() : nil
        let ownership = try pair?.ownership ?? M3HistoryExampleOwnership.create()
        self.ownership = ownership
        let original = try Self.sample()
        if let admission = pair?.admission { try M3RetentionCopyRegistry.createFresh(ownership: ownership, admission: admission) }
        let repository = try pair.map {
            try M3DataBootstrap.open(dataRootURL: ownership.root, now: Self.now,
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: $0.admission).repository
        } ?? M3DataBootstrap.openHistoryExample(ownership: ownership, now: Self.now).repository
        try repository.install(original)
        service = M3HistoryRetention(repository: repository, ownership: ownership)
        self.original = try repository.loadSnapshot()
        let files = M3HistoryFiles(root: ownership.root, ownership: ownership)
        let configuration = original.runtime!.configuration
        try files.durableWrite(M3HistoryFiles.encode(M3HistoryTrackingContext(configuration: configuration,
            anchorTimeZoneIdentifier: "America/Vancouver")), to: ownership.root.appending(path: M3HistoryRetention.contextFilename))
        // Synthetic legacy source + backup + unreadable retained copy exercise
        // privacy deletion without ever reading an actual user's legacy source.
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: original.runtime!.session!)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let legacy = try encoder.encode(session)
        if let admission = pair?.admission {
            // The real legacy writer correctly refuses an already adopted
            // authority. Generate fixture bytes in its own fresh source root;
            // do not bypass that production refusal or import an old root.
            let producerOwnership = try M3HistoryExampleOwnership.create()
            defer { try? FileManager.default.removeItem(at: producerOwnership.root) }
            let producer = FileSessionSnapshotStore(url: producerOwnership.root.appending(path: "session-v1.json"))
            try producer.save(session); try producer.save(session)
            let primary = try Data(contentsOf: producer.url)
            let backupBytes = try Data(contentsOf: producerOwnership.root.appending(path: "session-v1.backup.json"))
            try StorageRootAdmission.withCall(at: ownership.root, admission: admission) { _ in
                try M3AuthorityLock.withLock(at: ownership.root) {
                    try files.durableWrite(primary, to: ownership.root.appending(path: "session-v1.json"))
                    try files.durableWrite(backupBytes, to: ownership.root.appending(path: "session-v1.backup.json"))
                }
            }
            _ = try M3DataBootstrap.backUpHistoryExampleSources(repository: repository, ownership: ownership, now: Self.now)
            try M3RetentionCopyRegistry.createRetiredSessionExample(ownership: ownership, admission: admission,
                bytes: Data(Self.deletedMarker.utf8))
            return
        }
        try files.durableWrite(legacy, to: ownership.root.appending(path: "session-v1.json"))
        try files.durableWrite(legacy, to: ownership.root.appending(path: "session-v1.backup.json"))
        let backup = ownership.root.appending(path: "legacy-json-backups/2026-09-18T18-00-00Z-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try files.durableWrite(legacy, to: backup.appending(path: "session-v1.json"))
        try files.durableWrite(configuration, to: backup.appending(path: "configuration-v1.json"))
        try files.durableWrite(Data(Self.deletedMarker.utf8), to: ownership.root.appending(path: "session-v1.corrupt-example.json"))
    }

    func reopen() throws -> M3DataSnapshot {
        let admission = repository.rootAdmission
        try repository.shutdown()
        try admission?.close()
        if admission != nil {
            guard let joined = try StorageRootAdmission.join(at: ownership.root, role: .application) else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            do { service.replaceRepository(try M3HistoryRetention.openManaged(ownership: ownership, admission: joined)) }
            catch { try? joined.close(); throw error }
        } else {
            service.replaceRepository(try M3DataBootstrap.openHistoryExample(ownership: ownership, now: Self.now).repository)
        }
        let snapshot = try repository.loadSnapshot()
        try verify(snapshot)
        return snapshot
    }

    private func verify(_ snapshot: M3DataSnapshot) throws {
        guard let retention = snapshot.retentionState else {
            guard snapshot == original else { throw M3HistoryRetentionError.verificationFailed }
            return
        }
        let expectedActuals = original.actualIntervals.filter {
            !M3HistoryRetention.eligible($0, cutoff: retention.historyClearedBefore)
        }
        let originalSession = try JSONDecoder().decode(SessionSnapshot.self, from: original.runtime!.session!)
        let currentSession = try JSONDecoder().decode(SessionSnapshot.self, from: snapshot.runtime!.session!)
        guard Set(snapshot.actualIntervals.map(\.executionID)) == Set(expectedActuals.map(\.executionID)),
              expectedActuals.allSatisfy(snapshot.actualIntervals.contains),
              snapshot.plannedOccurrences == original.plannedOccurrences,
              snapshot.runtime?.configuration == original.runtime?.configuration,
              currentSession.state.activeIntent == originalSession.state.activeIntent,
              currentSession.state.pendingScheduleOccurrence == originalSession.state.pendingScheduleOccurrence,
              currentSession.state.protectionSuppression == originalSession.state.protectionSuppression,
              currentSession.state.commandResultsByID == originalSession.state.commandResultsByID,
              snapshot.deviceIdentities == original.deviceIdentities else {
            throw M3HistoryRetentionError.verificationFailed
        }
        for document in original.planDocuments {
            guard let saved = snapshot.planDocuments.first(where: { $0.dateKey == document.dateKey }) else {
                throw M3HistoryRetentionError.verificationFailed
            }
            let before = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            let after = try JSONDecoder().decode(SelectedDayPlan.self, from: saved.payload)
            guard before.blocks == after.blocks, before.revision == after.revision,
                  before.tombstonedBlockIDs == after.tombstonedBlockIDs,
                  document.dateKey != "2026-09-16" || after.immutableBlockIDs.contains(TemporalLabScheduleInspectorSample.boundID) else {
                throw M3HistoryRetentionError.verificationFailed
            }
        }
        try StorageRootAdmission.withCall(at: ownership.root, admission: repository.rootAdmission) { _ in
            let files = M3HistoryFiles(root: ownership.root,
                coordination: try M3HistoryRetention.coordinationFiles(repository))
            guard try files.verifiedBackup() == snapshot else { throw M3HistoryRetentionError.verificationFailed }
            try files.verifyRetiredCopies(cutoff: retention.historyClearedBefore)
        }
    }

    func close() throws { try repository.shutdown(); try repository.rootAdmission?.close() }

    func clearOwnedExample() throws {
        try ownership.validate()
        try StorageRootAdmission.withCall(at: ownership.root, admission: repository.rootAdmission) { _ in
            try M3HistoryFiles(root: ownership.root, ownership: ownership,
                coordination: M3HistoryRetention.coordinationFiles(repository)).validateTree()
        }
        try close()
        try FileManager.default.removeItem(at: ownership.root)
    }

    static func sample() throws -> M3DataSnapshot {
        let foundation = try TemporalLabScheduleInspectorSample.make(identity: UUID())
        let completed = [(cutoff.addingTimeInterval(-7_200), cutoff.addingTimeInterval(-6_000)),
                         (cutoff.addingTimeInterval(-3_600), cutoff),
                         (cutoff.addingTimeInterval(3_600), cutoff.addingTimeInterval(4_200))].enumerated().map { index, times in
            CompletedIntent(intent: Intent(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: IntentClockAnchor(wallStartedAt: times.0,
                    continuousStartedAt: .init(scopeID: UUID(), seconds: 0),
                    plannedDuration: times.1.timeIntervalSince(times.0))), endedAt: times.1, reason: .completed)
        }
        let activeScope = UUID()
        let active = Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: IntentClockAnchor(wallStartedAt: now.addingTimeInterval(-600),
                continuousStartedAt: .init(scopeID: activeScope, seconds: 0), plannedDuration: 1_800))
        var state = SessionState(activeIntent: active, automation: .running,
            completedIntents: completed, routineCompletedFocusCount: 7, commandResultsByID: [UUID(): .applied])
        state.historyRetentionPolicy = .forever
        state.protectionSuppression = ProtectionSuppressionRecord(source: .schedule, confidence: .blocked,
            suppressedAt: now.addingTimeInterval(-500))
        state.pendingScheduleOccurrence = PendingScheduleOccurrence(occurrence: ScheduleOccurrence(
            id: .init(ruleID: UUID(), ruleRevision: 0, logicalLocalDate: "2026-09-18"),
            kind: .focus, startPolicy: .notify, scheduledStartAt: now.addingTimeInterval(-60),
            scheduledEndAt: now.addingTimeInterval(1_800), graceEndsAt: now.addingTimeInterval(240),
            timeZoneIdentifier: "America/Vancouver", utcOffsetAtStart: -25_200),
            reason: .protectionBlocked, eligibleAt: now, totalProtectionDeferredDuration: 60)
        state.lastScheduleEvaluationAt = now
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: activeScope, seconds: 600))
        let session = SessionSnapshot(state: state, lastDurableObservation: reading,
            greatestTrustedWallTime: now, processLifecycle: .running, timeZoneIdentifier: "America/Vancouver")
        // Crossing Actual is typed-only; the compatibility session does not
        // have to manufacture an impossible same-kind overlapping intent.
        var actuals = try M3SessionSnapshotStore.actuals(from: session)
        // Move the equality record earlier so a separate crossing interval can
        // straddle Monday without overlapping it (equality is tested separately).
        actuals.remove(at: 1)
        var adjustedState = state
        adjustedState.completedIntents.remove(at: 1)
        let equalityEnd = cutoff.addingTimeInterval(-120)
        let equality = CompletedIntent(intent: Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: cutoff.addingTimeInterval(-3_600),
                              continuousStartedAt: .init(scopeID: UUID(), seconds: 0), plannedDuration: 3_480)),
            endedAt: equalityEnd, reason: .completed)
        adjustedState.completedIntents.insert(equality, at: 1)
        let adjustedSession = SessionSnapshot(state: adjustedState, lastDurableObservation: reading,
            greatestTrustedWallTime: now, processLifecycle: .running, timeZoneIdentifier: "America/Vancouver")
        actuals = try M3SessionSnapshotStore.actuals(from: adjustedSession)
        actuals.append(M3ActualInterval(executionID: UUID(), kind: .away,
            startedAt: cutoff.addingTimeInterval(-60), endedAt: cutoff.addingTimeInterval(60),
            plannedOccurrenceID: nil, reasonCode: "example.crossing"))
        // This deliberately pre-start bound block must keep its A06 immutable
        // latch after old Actual evidence is deleted, even after clock rollback.
        let bound = M3ActualInterval(executionID: UUID(), kind: .focus,
            startedAt: cutoff.addingTimeInterval(-5_000), endedAt: cutoff.addingTimeInterval(-4_500),
            plannedOccurrenceID: TemporalLabScheduleInspectorSample.boundID,
            reasonCode: "example.bound", evidencePayload: Data(deletedMarker.utf8))
        actuals.append(bound)
        return M3DataSnapshot(plannedOccurrences: foundation.plannedOccurrences, actualIntervals: actuals,
            runtime: M3RuntimeState(deviceID: foundation.runtime!.deviceID,
                configuration: foundation.runtime!.configuration, session: try M3HistoryFiles.encode(adjustedSession),
                onboarding: nil, activeExecutionID: active.id),
            quarantine: [M3QuarantineRecord(id: UUID(), sourceName: "example", reason: "malformed-history",
                                          payload: Data(deletedMarker.utf8))],
            planDocuments: foundation.planDocuments, deviceIdentities: foundation.deviceIdentities)
    }
}
#endif
