import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 nested session retention", .serialized)
struct NestedSessionRetentionTests {
    @Test("Presence-only historical session is refused atomically by all four writers",
          arguments: NestedWriter.allCases)
    func presenceOnlyRejection(_ writer: NestedWriter) throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let before = try f.repository.loadSnapshot()
        let bytes = try Data(contentsOf: f.repository.storeURL)
        let session = nestedSession(presenceEndingAt: 2_000)
        try FileSessionSnapshotStore.validate(session)
        #expect(try M3SessionSnapshotStore.actuals(from: session).isEmpty)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try f.write(session, through: writer)
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        #expect(try f.reopen() == before)
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("Unprojected routine, schedule and presence boundaries use end rather than start",
          arguments: ["routine", "schedule", "presence"], [1_999.0, 2_000.0, 2_001.0])
    func nonIntentBoundaries(_ family: String, end: Double) throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let before = try f.repository.loadSnapshot()
        let session = familySession(family, end: end)
        try FileSessionSnapshotStore.validate(session)
        #expect(try M3SessionSnapshotStore.actuals(from: session).isEmpty)
        if end <= 2_000 {
            #expect(throws: M3DataRepositoryError.invalidRetentionState) { try f.write(session, through: .save) }
            #expect(try f.reopen() == before)
        } else {
            try f.write(session, through: .save)
            let after = try f.reopen()
            #expect(try after.runtime?.session == nestedBytes(session))
            #expect(after.runtime?.sessionRevision == (before.runtime?.sessionRevision ?? 0) + 1)
            #expect(after.planDocuments == before.planDocuments)
            #expect(after.runtime?.configuration == before.runtime?.configuration)
        }
    }

    @Test("Presence uses same Workday successor, preserves crossings, and sanitization reaches a typed fixed point",
          arguments: [false, true])
    func presenceSuccessorAndIdempotence(_ differentLocalDay: Bool) throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let a = nestedWorkday(end: 4_000)
        let b = nestedWorkday(end: 4_000, localDay: differentLocalDay ? "2001-01-02" : "2001-01-01")
        var state = nestedSession().state; state.workdayInstances = [a, b]
        let crossing = PresenceTransition(id: UUID(), workdayInstanceID: a.id, at: nestedInstant(1_500), bucket: .away)
        let other = PresenceTransition(id: UUID(), workdayInstanceID: b.id, at: nestedInstant(1_600), bucket: .unknown)
        state.presenceTransitions = [crossing, other]
        // The other Workday's early transition must not close the first one.
        try f.write(nestedSnapshot(state), through: .save)
        let before = try f.repository.loadSnapshot()
        let successor = PresenceTransition(id: UUID(), workdayInstanceID: a.id, at: nestedInstant(2_000), bucket: .activeUse)
        state.presenceTransitions.append(successor)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) {
            try f.write(nestedSnapshot(state), through: .save)
        }
        #expect(try f.repository.loadSnapshot() == before)
        let sanitized = try M3HistoryRetention.sanitizedSession(nestedBytes(nestedSnapshot(state)), cutoff: nestedInstant(2_000))
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: sanitized)
        #expect(decoded.state.presenceTransitions == [other, successor])
        #expect(decoded.state.workdayInstances == [a, b])
        #expect(!M3HistoryRetention.containsEligibleSessionHistory(decoded.state, cutoff: nestedInstant(2_000)))
        let repeated = try M3HistoryRetention.sanitizedSession(sanitized, cutoff: nestedInstant(2_000))
        #expect(try JSONDecoder().decode(SessionSnapshot.self, from: repeated) == decoded)
        try f.write(decoded, through: .save)
        #expect(try JSONDecoder().decode(SessionSnapshot.self, from: #require(f.reopen().runtime?.session)) == decoded)
    }

    @Test("Accepted raw bytes, unknown fields and Runtime/Pending/tracking state are never rewritten",
          arguments: NestedWriter.allCases)
    func acceptedBytesAndState(_ writer: NestedWriter) throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let before = try f.repository.loadSnapshot()
        var state = familySession("routine", end: 3_000).state
        state.routineCompletedFocusCount = 7; state.routineCadenceSequence = 9
        state.routineLogicalWorkdayID = state.workdayInstances[0].logicalWorkdayID
        state.currentWorkdayInstanceID = state.workdayInstances[0].id
        state.pendingRoutineRest = routineOccurrence(state.workdayInstances[0], start: 1_200)
        state.pendingScheduleOccurrence = .init(occurrence: scheduleOccurrence(start: 1_200),
            reason: .protectionBlocked, eligibleAt: nestedInstant(1_300), totalProtectionDeferredDuration: 60)
        state.lastScheduleEvaluationAt = nestedInstant(1_300)
        state.historyRetentionPolicy = .forever
        state.protectionSuppression = .init(source: .schedule, confidence: .blocked, suppressedAt: nestedInstant(1_100))
        state.commandResultsByID = [UUID(): .applied]
        let session = nestedSnapshot(state)
        try FileSessionSnapshotStore.validate(session)
        var object = try #require(JSONSerialization.jsonObject(with: nestedBytes(session)) as? [String: Any])
        var stateObject = try #require(object["state"] as? [String: Any])
        stateObject["unrecognizedNested"] = ["payload": "retained, not certified"]
        object["state"] = stateObject; object["unrecognizedTop"] = [1, 2, 3]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try f.writeRaw(data, through: writer)
        let after = try f.reopen()
        #expect(after.runtime?.session == data)
        #expect(try JSONDecoder().decode(SessionSnapshot.self, from: #require(after.runtime?.session)) == session)
        #expect(after.runtime?.configuration == before.runtime?.configuration)
        #expect(after.runtime?.onboarding == before.runtime?.onboarding)
        #expect(after.retentionState == before.retentionState)
        if writer != .resetAuthority {
            #expect(after.planDocuments == before.planDocuments)
            #expect(after.quarantine == before.quarantine)
            #expect(after.reminderDocuments == before.reminderDocuments)
        } else {
            #expect(after.planDocuments.isEmpty && after.quarantine.isEmpty)
        }
        #expect(try Data(contentsOf: f.unknownURL) == f.unknownBytes)
    }

    @Test("Nil watermark keeps prior behavior and first/higher retained install uses incoming cutoff")
    func cutoffSelectionAndNilCompatibility() throws {
        for writer in NestedWriter.allCases {
            let f = try NestedSessionFixture(); defer { f.remove() }
            try f.repository.install(f.snapshot(cutoff: nil))
            let session = nestedSession(presenceEndingAt: 2_000)
            try f.write(session, through: writer, cutoff: nil)
            #expect(try f.reopen().runtime?.session == nestedBytes(session))
            #expect(try f.repository.loadSnapshot().retentionState == nil)
        }
        for oldCutoff: Double? in [nil, 1_000] {
            let f = try NestedSessionFixture(); defer { f.remove() }
            try f.repository.install(f.snapshot(cutoff: oldCutoff))
            let before = try f.repository.loadSnapshot()
            #expect(throws: M3DataRepositoryError.invalidRetentionState) {
                try f.write(nestedSession(presenceEndingAt: 2_000), through: .install)
            }
            #expect(try f.repository.loadSnapshot() == before)
            try f.write(nestedSession(presenceEndingAt: 2_001), through: .install)
            #expect(try f.reopen().retentionState?.historyClearedBefore == nestedInstant(2_000))
        }
    }

    @Test("Malformed, unsupported and semantically invalid session bytes cannot be treated as empty history",
          arguments: NestedWriter.allCases, ["malformed", "unsupported", "invalid-presence"])
    func invalidPayload(_ writer: NestedWriter, payload: String) throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let before = try f.repository.loadSnapshot(), bytes = try Data(contentsOf: f.repository.storeURL)
        var object = try #require(JSONSerialization.jsonObject(with: nestedBytes(nestedSession(presenceEndingAt: 3_000))) as? [String: Any])
        if payload == "unsupported" { object["schemaVersion"] = SessionSnapshot.currentSchemaVersion + 1 }
        if payload == "invalid-presence" {
            var state = try #require(object["state"] as? [String: Any])
            var transitions = try #require(state["presenceTransitions"] as? [[String: Any]])
            transitions[0]["at"] = 4_000; state["presenceTransitions"] = transitions; object["state"] = state
        }
        let data = payload == "malformed" ? Data("not-json".utf8) : try JSONSerialization.data(withJSONObject: object)
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try f.writeRaw(data, through: writer) }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try Data(contentsOf: f.repository.storeURL) == bytes)
        try f.requireReleasedLease()
        try f.write(nestedSession(), through: writer)
        _ = try f.reopen()
    }

    @Test("Peer advance is observed inside each current-watermark mutation",
          arguments: [NestedWriter.save, .replaceSession, .resetAuthority])
    func peerAdvance(_ writer: NestedWriter) throws {
        let f = try NestedSessionFixture(); var safeToClean = true
        defer { if safeToClean { f.remove() } }
        try f.repository.install(f.snapshot(cutoff: 1_000))
        let adapter = try M3SessionSnapshotStore(repository: f.repository)
        let peer = try CoreDataM3DataRepository.open(storeURL: f.repository.storeURL)
        defer { if safeToClean { try? peer.shutdown() } }
        let advanced = try f.snapshot(cutoff: 2_000), session = nestedSession(presenceEndingAt: 2_000)
        let worker = RetentionTestWorker {
            switch writer {
            case .save: try adapter.save(session)
            case .replaceSession: try adapter.replaceForReset(session)
            default: try f.write(session, through: .resetAuthority)
            }
        }
        defer {
            safeToClean = worker.join(timeout: .now() + 5)
            #expect(safeToClean, "Unfinished worker: retaining synthetic root \(f.root.path)")
        }
        try peer.withHistoryAccess { _ in
            try worker.start()
            try #require(worker.started.wait(timeout: .now() + 5) == .success)
            #expect(worker.wait(timeout: .now() + 0.15) == .timedOut)
            try peer.install(advanced)
        }
        try #require(worker.wait(timeout: .now() + 5) == .success)
        #expect(worker.error as? M3DataRepositoryError == .invalidRetentionState)
        #expect(try f.repository.loadSnapshot() == advanced)
        #expect(try peer.loadSnapshot() == advanced)
        try f.requireReleasedLease()
        try f.write(nestedSession(presenceEndingAt: 2_001), through: writer)
        let retried = try f.repository.loadSnapshot()
        try peer.shutdown()
        #expect(try f.reopen() == retried)
    }

    @Test("Stale revision still wins; a refused current writer can retry without consuming revision")
    func staleRevisionAndRetry() throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let stale = try M3SessionSnapshotStore(repository: f.repository)
        let valid = nestedSession(presenceEndingAt: 2_001)
        try f.write(valid, through: .save)
        let before = try f.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) { try stale.save(nestedSession(presenceEndingAt: 2_000)) }
        #expect(try f.repository.loadSnapshot() == before)
        _ = try stale.load()
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try stale.save(nestedSession(presenceEndingAt: 2_000)) }
        #expect(try f.repository.loadSnapshot() == before)
        try stale.save(valid)
        #expect(try f.reopen().runtime?.sessionRevision == (before.runtime?.sessionRevision ?? 0) + 1)
    }

    @Test("Low-level reset rejects completed intent history while existing fresh normal/recovery sessions still work")
    func resetIntentAndFreshCompatibility() throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        var state = nestedSession().state
        let intent = Intent(id: UUID(), kind: .focus, source: .manual, clockAnchor: .init(
            wallStartedAt: nestedInstant(1_000), continuousStartedAt: .init(scopeID: UUID(), seconds: 0), plannedDuration: 600))
        state.completedIntents = [.init(intent: intent, endedAt: nestedInstant(2_000), reason: .completed)]
        let before = try f.repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try f.write(nestedSnapshot(state), through: .resetAuthority) }
        #expect(try f.repository.loadSnapshot() == before)
        for lifecycle in [SessionProcessLifecycle.running, .orderlyShutdown] {
            let fresh = nestedSnapshot(ResetRecoveryCoordinator.freshSessionState(), lifecycle: lifecycle)
            try f.write(fresh, through: .resetAuthority)
            #expect(try f.reopen().retentionState == before.retentionState)
            #expect(try f.repository.loadSnapshot().runtime?.session == nestedBytes(fresh))
        }
    }

    @Test("Open and crossing compatibility intents stay whole in install, save and session replacement",
          arguments: [NestedWriter.install, .save, .replaceSession])
    func openAndCrossingIntents(_ writer: NestedWriter) throws {
        let f = try NestedSessionFixture(); defer { f.remove() }
        try f.repository.install(f.snapshot(cutoff: 2_000))
        let scope = UUID()
        func intent(start: Double) -> Intent {
            .init(id: UUID(), kind: .focus, source: .manual, clockAnchor: .init(
                wallStartedAt: nestedInstant(start), continuousStartedAt: .init(scopeID: scope, seconds: 0),
                plannedDuration: 600))
        }
        var state = nestedSession().state
        state.activeIntent = intent(start: 3_000)
        state.completedIntents = [.init(intent: intent(start: 1_000), endedAt: nestedInstant(2_001), reason: .completed)]
        let session = SessionSnapshot(state: state, lastDurableObservation: .init(wallTime: nestedInstant(10_000),
            continuousTime: .init(scopeID: scope, seconds: 0)), greatestTrustedWallTime: nestedInstant(10_000),
            processLifecycle: .running, timeZoneIdentifier: "UTC")
        try f.write(session, through: writer)
        let after = try f.reopen()
        #expect(try after.actualIntervals == M3SessionSnapshotStore.actuals(from: session))
        #expect(after.runtime?.activeExecutionID == state.activeIntent?.id)
        #expect(try after.runtime?.session == nestedBytes(session))
        #expect(after.retentionState?.historyClearedBefore == nestedInstant(2_000))
    }
}

enum NestedWriter: String, CaseIterable, Sendable {
    case install, save, replaceSession, resetAuthority
}

private func nestedInstant(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

private func nestedWorkday(start: Double = 1_000, end: Double, localDay: String = "2001-01-01") -> WorkdayInstance {
    .init(id: UUID(), logicalWorkdayID: UUID(), ruleID: UUID(), ruleRevision: 0,
          lineageSegment: 0, localDayKey: localDay, startAt: nestedInstant(start),
          endAt: nestedInstant(end), timeZoneIdentifier: "UTC", utcOffsetAtStart: 0)
}

private func nestedSession(presenceEndingAt end: Double? = nil) -> SessionSnapshot {
    var state = ResetRecoveryCoordinator.freshSessionState()
    if let end {
        let day = nestedWorkday(end: end)
        state.workdayInstances = [day]
        state.presenceTransitions = [.init(id: UUID(), workdayInstanceID: day.id,
                                          at: nestedInstant(1_500), bucket: .away)]
    }
    return nestedSnapshot(state)
}

private func nestedSnapshot(_ state: SessionState, lifecycle: SessionProcessLifecycle = .running) -> SessionSnapshot {
    .init(state: state, lastDurableObservation: .init(wallTime: nestedInstant(10_000),
        continuousTime: .init(scopeID: UUID(), seconds: 0)), greatestTrustedWallTime: nestedInstant(10_000),
        processLifecycle: lifecycle, timeZoneIdentifier: "UTC")
}

private func routineOccurrence(_ day: WorkdayInstance, start: Double = 1_500) -> RoutineRestOccurrence {
    .init(id: UUID(), revision: 0, workdayInstanceID: day.id, logicalWorkdayID: day.logicalWorkdayID,
          cadenceSequence: 1, kind: .short, plannedDuration: 300, scheduledStartAt: nestedInstant(start),
          latestStartAt: nestedInstant(start + 300), totalSnoozedDuration: 0, totalExtendedDuration: 0)
}

private func scheduleOccurrence(start: Double = 1_500) -> ScheduleOccurrence {
    .init(id: .init(ruleID: UUID(), ruleRevision: 0, logicalLocalDate: "2001-01-01"), kind: .focus,
          startPolicy: .notify, scheduledStartAt: nestedInstant(start), scheduledEndAt: nestedInstant(4_000),
          graceEndsAt: nestedInstant(start + 300), timeZoneIdentifier: "UTC", utcOffsetAtStart: 0)
}

private func familySession(_ family: String, end: Double) -> SessionSnapshot {
    if family == "presence" { return nestedSession(presenceEndingAt: end) }
    var state = nestedSession().state
    let day = nestedWorkday(end: 4_000); state.workdayInstances = [day]
    if family == "routine" {
        state.completedRoutineOccurrences = [.init(occurrence: routineOccurrence(day), endedAt: nestedInstant(end), reason: .completed)]
    } else {
        state.completedScheduleOccurrences = [.init(occurrence: scheduleOccurrence(), endedAt: nestedInstant(end), reason: .completed)]
        state.lastScheduleEvaluationAt = nestedInstant(10_000)
    }
    return nestedSnapshot(state)
}

private func nestedBytes(_ session: SessionSnapshot) throws -> Data {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(session)
}

private final class NestedSessionFixture: @unchecked Sendable {
    let ownership: RetentionTestDirectory
    let root: URL
    var repository: CoreDataM3DataRepository
    let base: M3DataSnapshot
    let onboarding: Data
    let unknownBytes = Data("synthetic unclassified evidence".utf8)
    var unknownURL: URL { root.appending(path: "unknown-evidence") }

    init() throws {
        ownership = try .create(); root = ownership.root.appending(path: "data")
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
        base = try RetentionTestData.planSnapshot(identity: UUID())
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self,
                                                     from: #require(base.runtime).configuration)
        onboarding = try JSONEncoder().encode(OnboardingProgress.fresh(configuration: configuration,
                                                                       launchAtLoginEnabled: false))
        try unknownBytes.write(to: unknownURL)
    }

    func snapshot(cutoff: Double?, session: Data? = nil, actuals: [M3ActualInterval] = []) throws -> M3DataSnapshot {
        let runtime = try #require(base.runtime)
        return .init(plannedOccurrences: base.plannedOccurrences, actualIntervals: actuals,
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration, session: session,
                onboarding: onboarding, activeExecutionID: actuals.first { $0.endedAt == nil }?.executionID,
                sessionRevision: runtime.sessionRevision),
            quarantine: [.init(id: runtime.deviceID, sourceName: "opaque-evidence", reason: "synthetic", payload: unknownBytes)],
            planDocuments: base.planDocuments, reminderDocuments: base.reminderDocuments,
            actionReceipts: base.actionReceipts, lifecycleIntervals: base.lifecycleIntervals,
            actionEvents: base.actionEvents, deviceIdentities: base.deviceIdentities,
            retentionState: cutoff.map { .init(historyClearedBefore: nestedInstant($0),
                sampledTimeZoneIdentifier: "UTC", configurationRevision: 0, resolutionCode: "synthetic-cutoff") },
            planProposals: base.planProposals)
    }

    func write(_ session: SessionSnapshot, through writer: NestedWriter, cutoff: Double? = 2_000) throws {
        switch writer {
        case .install: try repository.install(snapshot(cutoff: cutoff, session: nestedBytes(session),
                                                       actuals: M3SessionSnapshotStore.actuals(from: session)))
        case .save: try M3SessionSnapshotStore(repository: repository).save(session)
        case .replaceSession: try M3SessionSnapshotStore(repository: repository).replaceForReset(session)
        case .resetAuthority:
            let runtime = try #require(base.runtime)
            try repository.resetAuthority(configuration: runtime.configuration, onboarding: onboarding,
                                          session: nestedBytes(session))
        }
    }

    func writeRaw(_ data: Data, through writer: NestedWriter) throws {
        switch writer {
        case .install: try repository.install(snapshot(cutoff: 2_000, session: data))
        case .save:
            let revision = try #require(repository.loadSnapshot().runtime).sessionRevision
            _ = try repository.updateSession(data, actualIntervals: [], expectedRevision: revision,
                deletingActuals: { _ in .retention(policy: .forever, through: nestedInstant(10_000)) })
        case .replaceSession: _ = try repository.replaceSessionForReset(data, actualIntervals: [])
        case .resetAuthority:
            try repository.resetAuthority(configuration: #require(base.runtime).configuration,
                                          onboarding: onboarding, session: data)
        }
    }

    func requireReleasedLease() throws {
        let fd = open(root.appending(path: ".gentle-loop-v1.lock").path, O_RDWR | O_NOFOLLOW)
        defer { if fd >= 0 { close(fd) } }
        try #require(fd >= 0)
        let result = flock(fd, LOCK_EX | LOCK_NB)
        #expect(result == 0)
        if result == 0 { flock(fd, LOCK_UN) }
    }

    func reopen() throws -> M3DataSnapshot {
        let url = repository.storeURL; try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: url)
        return try repository.loadSnapshot()
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: ownership.root)
    }
}
