#if DEBUG
// Every case uses BackupContentFixture and its private V2 owned-example journal; production V4 coverage is separate.
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 backup known-history content", .serialized)
struct BackupKnownRetentionTests {
    @Test("Matching-digest completed and pending backups reject eligible lifecycle or unprojected presence",
          arguments: ["lifecycle", "presence"], [false, true])
    func knownHistoryAdmission(_ family: String, _ completed: Bool) throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        let candidate = try f.adding(family, end: f.cutoff)
        try CoreDataM3DataRepository.validateHistorySnapshot(candidate)
        #expect(candidate.actualIntervals == f.cleared.actualIntervals)
        try f.inject(candidate, completed: completed)
        let before = try f.tree(), authority = try f.example.repository.loadSnapshot()
        if completed {
            #expect(throws: M3HistoryRetentionError.verificationFailed) { try f.files.verifiedBackup() }
        }
        #expect(throws: M3HistoryRetentionError.verificationFailed) {
            try f.files.validatedRetentionEvidence(storeRetention: authority.retentionState, allowsPendingRequest: true)
        }
        #expect(try f.tree() == before)
        #expect(try f.example.repository.loadSnapshot() == authority)
        #expect(throws: M3HistoryRetentionError.verificationFailed) {
            try M3HistoryRetention.replayIfNeeded(repository: f.example.repository, ownership: f.example.ownership)
        }
        #expect(try f.tree() == before)
        try f.example.close()
        let closed = try f.tree()
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: f.example.ownership, now: HistoryRetentionLabScenario.now)
        }
        #expect(try f.tree() == closed)
        // Restore exact supported content, then exercise the existing owned
        // retry/reopen path. No invalid candidate was installed in authority.
        try f.inject(f.cleared, completed: true)
        #expect(try f.example.reopen() == authority)
    }

    @Test("Writer and reader use end-before/equal/after for all newly checked known families",
          arguments: ["lifecycle", "routine", "schedule", "presence"], [-1.0, 0.0, 1.0])
    func cutoffBoundaries(_ family: String, _ offset: Double) throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        let candidate = try f.adding(family, end: f.cutoff.addingTimeInterval(offset))
        try CoreDataM3DataRepository.validateHistorySnapshot(candidate)
        let before = try f.tree()
        if offset <= 0 {
            #expect(throws: M3HistoryRetentionError.verificationFailed) { try f.files.writeVerifiedBackup(candidate) }
            #expect(try f.tree() == before, "Invalid content must be refused before overwriting the prior backup")
            try f.inject(candidate, completed: true)
            let injected = try f.tree()
            #expect(throws: M3HistoryRetentionError.verificationFailed) { try f.files.verifiedBackup() }
            #expect(try f.tree() == injected)
        } else {
            try f.publish(candidate)
            #expect(try f.files.verifiedBackup() == candidate)
            #expect(try Data(contentsOf: f.backupURL)
                    == M3HistoryFiles.encode(BackupContentEnvelope(version: 1, snapshot: candidate)))
        }
        #expect(try f.example.repository.loadSnapshot() == f.cleared)
    }

    @Test("Presence ends at its own Workday's next transition or end, not another day's transition",
          arguments: [false, true])
    func presenceSelection(_ sameDay: Bool) throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        var state = try f.session().state
        let day = f.day(end: f.cutoff.addingTimeInterval(600))
        let other = f.day(end: f.cutoff.addingTimeInterval(1_200))
        state.workdayInstances += [day, other]
        state.presenceTransitions = [
            .init(id: UUID(), workdayInstanceID: day.id, at: f.cutoff.addingTimeInterval(-100), bucket: .away),
            .init(id: UUID(), workdayInstanceID: sameDay ? day.id : other.id, at: f.cutoff, bucket: .activeUse)
        ]
        let candidate = try f.withState(state)
        try CoreDataM3DataRepository.validateHistorySnapshot(candidate)
        if sameDay {
            let before = try f.tree()
            #expect(throws: M3HistoryRetentionError.verificationFailed) { try f.files.writeVerifiedBackup(candidate) }
            #expect(try f.tree() == before)
        } else {
            try f.publish(candidate)
            #expect(try f.files.verifiedBackup() == candidate)
        }
    }

    @Test("Open/crossing/current content and raw runtime, plans and opaque bytes stay unchanged and uncertified")
    func preservedContent() throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        let opaque = Data("unclassified synthetic evidence".utf8)
        let priorSession = try #require(f.cleared.runtime?.session)
        var session = try #require(JSONSerialization.jsonObject(with: priorSession) as? [String: Any])
        session["unknownRetainedField"] = ["payload": "not certified by the known-history guard"]
        let rawSession = try JSONSerialization.data(withJSONObject: session, options: [.prettyPrinted, .sortedKeys])
        let candidate = replacing(f.cleared, lifecycle: [
            .init(intervalID: UUID(), kind: .away, startedAt: f.cutoff.addingTimeInterval(-60),
                  endedAt: f.cutoff.addingTimeInterval(60), reasonCode: "crossing", evidencePayload: opaque),
            .init(intervalID: UUID(), kind: .unavailable, startedAt: f.cutoff.addingTimeInterval(60),
                  endedAt: f.cutoff.addingTimeInterval(120), reasonCode: "current"),
            .init(intervalID: UUID(), kind: .unknown, startedAt: f.cutoff.addingTimeInterval(120),
                  endedAt: nil, reasonCode: "open")
        ], runtime: try f.runtime(session: rawSession), quarantine: [
            .init(id: UUID(), sourceName: "synthetic", reason: "opaque", payload: opaque)
        ], events: [.init(eventID: UUID(), idempotencyKey: UUID(), occurredAt: f.cutoff,
                         kind: "synthetic.opaque", payload: opaque)])
        // The direct synthetic repository factory has not run legacy bootstrap.
        // Supply its missing empty coordination file only in this owned fixture.
        try f.files.durableWrite(Data(), to: f.root.appending(path: ".selected-day-plans-v1.lock"))
        // Bind only this newly owned fixture's canonical physical spelling;
        // the production reader deliberately refuses Foundation's /var alias.
        guard let physical = realpath(f.root.path, nil) else { throw CocoaError(.fileReadUnknown) }
        let root = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        free(physical)
        let peer = try CoreDataM3DataRepository.open(storeURL: root.appending(path: M3DataBootstrap.storeFilename))
        defer { try? peer.shutdown() }
        let reader = try M3RetentionInventoryReader(repository: peer)
        let before = try reader.sample()
        try f.publish(candidate)
        let preserved = try f.files.verifiedBackup()
        #expect(preserved == candidate)
        #expect(preserved.runtime?.session == rawSession)
        #expect(preserved.runtime?.configuration == f.cleared.runtime?.configuration)
        #expect(preserved.planDocuments == f.cleared.planDocuments)
        #expect(preserved.actualIntervals == f.cleared.actualIntervals)
        #expect(try JSONDecoder().decode(SessionSnapshot.self, from: #require(preserved.runtime?.session)) == f.session())
        let after = try reader.sample()
        #expect(after.inventory.requiredProof == before.inventory.requiredProof)
        let backup = try #require(after.inventory.entries.first { $0.role == .retentionBackup })
        #expect(backup.payload == .unknown)
        #expect(backup.requiredProof == before.inventory.entries.first { $0.role == .retentionBackup }?.requiredProof)
        #expect(backup.requiredProof.contains(.nestedHistoryClassification))
        #expect(backup.requiredProof.contains(.authorityAndRetentionWatermarks))
        #expect(try f.example.repository.loadSnapshot() == f.cleared)
    }

    @Test("Absent session remains absent while current typed Actual and runtime links are preserved")
    func absentSession() throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        let candidate = replacing(f.cleared, runtime: try f.runtime(session: nil))
        try f.publish(candidate)
        let verified = try f.files.verifiedBackup()
        #expect(verified == candidate)
        #expect(verified.runtime?.session == nil)
        #expect(verified.runtime?.activeExecutionID == f.cleared.runtime?.activeExecutionID)
        #expect(verified.actualIntervals == f.cleared.actualIntervals)
    }

    @Test("Read-only validation accepts a supported older backup, but an unbound newer V2 operation cannot execute")
    func pendingOlderBackup() throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        let candidate = try f.adding("lifecycle", end: f.cutoff.addingTimeInterval(1))
        let newer = M3RetentionState(historyClearedBefore: f.cutoff.addingTimeInterval(7 * 86_400),
            sampledTimeZoneIdentifier: f.originalManifest.retention.sampledTimeZoneIdentifier,
            configurationRevision: f.originalManifest.retention.configurationRevision,
            resolutionCode: f.originalManifest.retention.resolutionCode)
        try f.inject(candidate, completed: false, retention: newer)
        let before = try f.tree()
        #expect(try f.files.validatedRetentionEvidence(storeRetention: f.cleared.retentionState,
            allowsPendingRequest: true)?.retention == newer)
        #expect(try f.tree() == before)
        #expect(try f.files.writeVerifiedBackup(candidate) == M3HistoryFiles.digest(Data(contentsOf: f.backupURL)))
        let pending = try f.tree()
        #expect(throws: M3DataBootstrapError.authorityUnavailable) { try f.example.reopen() }
        #expect(try f.tree() == pending)
    }

    @Test("Completed backup may have a newer cutoff than its manifest, but cannot be older")
    func completedCutoffOrder() throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        for offset in [-1.0, 0.0, 1.0] {
            let retention = M3RetentionState(historyClearedBefore: f.cutoff.addingTimeInterval(offset),
                sampledTimeZoneIdentifier: f.originalManifest.retention.sampledTimeZoneIdentifier,
                configurationRevision: f.originalManifest.retention.configurationRevision,
                resolutionCode: f.originalManifest.retention.resolutionCode)
            try f.inject(f.cleared, completed: true, retention: retention)
            let before = try f.tree()
            if offset > 0 {
                #expect(throws: M3HistoryRetentionError.verificationFailed) { try f.files.verifiedBackup() }
            } else { #expect(try f.files.verifiedBackup() == f.cleared) }
            #expect(try f.tree() == before)
        }
    }

    @Test("Malformed known payload, missing/nonfinite retention and eligible top-level Actual never overwrite a backup",
          arguments: ["malformed-session", "invalid-session", "missing-retention", "nonfinite-retention", "eligible-actual"])
    func invalidCandidates(_ fault: String) throws {
        let f = try BackupContentFixture(); defer { f.remove() }
        let candidate: M3DataSnapshot
        switch fault {
        case "malformed-session": candidate = replacing(f.cleared, runtime: try f.runtime(session: Data("not JSON".utf8)))
        case "invalid-session":
            let session = try f.session()
            let invalid = SessionSnapshot(state: session.state, lastDurableObservation: session.lastDurableObservation,
                greatestTrustedWallTime: session.lastDurableObservation.wallTime.addingTimeInterval(-1),
                processLifecycle: session.processLifecycle, timeZoneIdentifier: session.timeZoneIdentifier)
            candidate = replacing(f.cleared, runtime: try f.runtime(session: M3HistoryFiles.encode(invalid)))
        case "missing-retention": candidate = replacing(f.cleared, retention: .some(nil))
        case "nonfinite-retention":
            candidate = replacing(f.cleared, retention: .some(.init(historyClearedBefore: Date(timeIntervalSinceReferenceDate: .infinity),
                sampledTimeZoneIdentifier: "UTC", configurationRevision: 0, resolutionCode: "iso-monday-first")))
        default:
            let actual = M3ActualInterval(executionID: UUID(), kind: .away,
                startedAt: f.cutoff.addingTimeInterval(-600), endedAt: f.cutoff.addingTimeInterval(-300),
                plannedOccurrenceID: nil)
            candidate = replacing(f.cleared, actuals: f.cleared.actualIntervals + [actual])
        }
        let before = try f.tree()
        #expect(throws: (any Error).self) { try f.files.writeVerifiedBackup(candidate) }
        #expect(try f.tree() == before)
        if fault != "nonfinite-retention" { // JSONEncoder itself cannot encode infinity.
            try f.inject(candidate, completed: true)
            let injected = try f.tree()
            #expect(throws: (any Error).self) { try f.files.verifiedBackup() }
            #expect(try f.tree() == injected)
        }
        try f.publish(f.cleared)
        #expect(try f.example.reopen() == f.cleared)
    }
}

private struct BackupContentEnvelope: Codable {
    let version: Int
    let snapshot: M3DataSnapshot
}

private final class BackupContentFixture {
    let example: HistoryRetentionLabScenario
    let cleared: M3DataSnapshot
    let originalManifest: M3HistoryRecoveryManifest
    var root: URL { example.ownership.root }
    var cutoff: Date { cleared.retentionState!.historyClearedBefore }
    var backupURL: URL { root.appending(path: M3HistoryRetention.backupFilename) }
    var files: M3HistoryFiles { .init(root: root, ownership: example.ownership) }

    init() throws {
        example = try HistoryRetentionLabScenario()
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        cleared = try example.repository.loadSnapshot()
        originalManifest = try #require(try M3HistoryFiles(root: example.ownership.root).manifest())
        #expect(try M3HistoryFiles(root: example.ownership.root).verifiedBackup() == cleared)
    }

    func remove() { try? example.clearOwnedExample() }

    func adding(_ family: String, end: Date) throws -> M3DataSnapshot {
        if family == "lifecycle" {
            return replacing(cleared, lifecycle: [.init(intervalID: UUID(), kind: .away,
                startedAt: cutoff.addingTimeInterval(-600), endedAt: end, reasonCode: "synthetic.closed")])
        }
        let session = try session()
        var state = session.state
        let day = day(end: family == "presence" ? end : cutoff.addingTimeInterval(600))
        state.workdayInstances.append(day)
        switch family {
        case "routine":
            let occurrence = RoutineRestOccurrence(id: UUID(), revision: 0, workdayInstanceID: day.id,
                logicalWorkdayID: day.logicalWorkdayID, cadenceSequence: 1, kind: .short, plannedDuration: 300,
                scheduledStartAt: cutoff.addingTimeInterval(-300), latestStartAt: cutoff,
                totalSnoozedDuration: 0, totalExtendedDuration: 0)
            state.completedRoutineOccurrences.append(.init(occurrence: occurrence, endedAt: end, reason: .completed))
        case "schedule":
            let occurrence = ScheduleOccurrence(id: .init(ruleID: UUID(), ruleRevision: 0, logicalLocalDate: "2026-09-14"),
                kind: .focus, startPolicy: .notify, scheduledStartAt: cutoff.addingTimeInterval(-300),
                scheduledEndAt: cutoff.addingTimeInterval(600), graceEndsAt: cutoff,
                timeZoneIdentifier: "UTC", utcOffsetAtStart: 0)
            state.completedScheduleOccurrences.append(.init(occurrence: occurrence, endedAt: end, reason: .completed))
        default:
            state.presenceTransitions.append(.init(id: UUID(), workdayInstanceID: day.id,
                at: cutoff.addingTimeInterval(-300), bucket: .away))
        }
        return try withState(state)
    }

    func session() throws -> SessionSnapshot {
        try JSONDecoder().decode(SessionSnapshot.self, from: #require(cleared.runtime?.session))
    }

    func day(end: Date) -> WorkdayInstance {
        .init(id: UUID(), logicalWorkdayID: UUID(), ruleID: UUID(), ruleRevision: 0,
              lineageSegment: 0, localDayKey: "2026-09-14", startAt: cutoff.addingTimeInterval(-600),
              endAt: end, timeZoneIdentifier: "UTC", utcOffsetAtStart: 0)
    }

    func withState(_ state: SessionState) throws -> M3DataSnapshot {
        let session = try session()
        let updated = SessionSnapshot(state: state, lastDurableObservation: session.lastDurableObservation,
            greatestTrustedWallTime: session.greatestTrustedWallTime, processLifecycle: session.processLifecycle,
            timeZoneIdentifier: session.timeZoneIdentifier)
        try FileSessionSnapshotStore.validate(updated)
        #expect(try M3SessionSnapshotStore.actuals(from: updated) == M3SessionSnapshotStore.actuals(from: session))
        return replacing(cleared, runtime: try runtime(session: M3HistoryFiles.encode(updated)))
    }

    func runtime(session: Data?) throws -> M3RuntimeState {
        let value = try #require(cleared.runtime)
        return .init(deviceID: value.deviceID, configuration: value.configuration, session: session,
            onboarding: value.onboarding, activeExecutionID: value.activeExecutionID, sessionRevision: value.sessionRevision)
    }

    func publish(_ candidate: M3DataSnapshot) throws {
        let digest = try files.writeVerifiedBackup(candidate)
        var execution = originalManifest.execution
        execution?.backupResultDigest = digest
        try files.writeManifest(.init(version: originalManifest.version, operationID: originalManifest.operationID,
            retention: originalManifest.retention, completed: true, backupDigest: digest, execution: execution))
    }

    func inject(_ snapshot: M3DataSnapshot, completed: Bool, retention: M3RetentionState? = nil) throws {
        let bytes = try M3HistoryFiles.encode(BackupContentEnvelope(version: 1, snapshot: snapshot))
        try files.durableWrite(bytes, to: backupURL)
        var execution = originalManifest.execution
        execution?.backupResultDigest = M3HistoryFiles.digest(bytes)
        try files.writeManifest(.init(version: originalManifest.version, operationID: originalManifest.operationID,
            retention: retention ?? originalManifest.retention, completed: completed,
            backupDigest: completed ? M3HistoryFiles.digest(bytes) : nil, execution: execution))
    }

    func tree() throws -> [String: Data] {
        var result: [String: Data] = [:]
        func read(_ directory: URL, prefix: String) throws {
            for child in try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey]) {
                let relative = prefix + child.lastPathComponent
                if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    try read(child, prefix: relative + "/")
                } else { result[relative] = try Data(contentsOf: child) }
            }
        }
        try read(root, prefix: "")
        return result
    }
}

private func replacing(_ snapshot: M3DataSnapshot, lifecycle: [M3LifecycleInterval]? = nil,
                       runtime: M3RuntimeState? = nil, quarantine: [M3QuarantineRecord]? = nil,
                       events: [M3ActionEvent]? = nil, actuals: [M3ActualInterval]? = nil,
                       retention: M3RetentionState?? = nil) -> M3DataSnapshot {
    .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: actuals ?? snapshot.actualIntervals,
        runtime: runtime ?? snapshot.runtime, quarantine: quarantine ?? snapshot.quarantine,
        planDocuments: snapshot.planDocuments, reminderDocuments: snapshot.reminderDocuments,
        actionReceipts: snapshot.actionReceipts, lifecycleIntervals: lifecycle ?? snapshot.lifecycleIntervals,
        actionEvents: events ?? snapshot.actionEvents, deviceIdentities: snapshot.deviceIdentities,
        retentionState: retention ?? snapshot.retentionState, planProposals: snapshot.planProposals)
}
#endif
