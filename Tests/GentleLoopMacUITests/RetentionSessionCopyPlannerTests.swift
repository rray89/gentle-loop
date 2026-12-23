import CryptoKit
import Darwin
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 pure legacy session copy planning", .serialized)
struct RetentionSessionCopyPlannerTests {
    private typealias Planner = M3RetentionSessionCopyPlanner
    private let cutoff = Date(timeIntervalSince1970: 1_789_344_000)

    @Test("Real primary, last-good backup and generation copies plan exact known histories without writes")
    func productionCopies() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        let original = try session()
        try f.store.save(original)
        var next = original.state; next.routineCompletedFocusCount += 1
        try f.store.save(replacing(original, state: next))
        try f.write(f.generation + "/session-v1.backup.json", f.bytes("session-v1.backup.json"))
        let before = try f.tree(), sample = try f.sample()
        for entry in sample.entries where entry.role == .legacySession {
            let source = try f.bytes(entry.relativePath)
            let decoded = try FileSessionSnapshotStore.decodeSnapshot(from: source)
            let observation = Planner.Observation(sample: sample, entry: entry)
            let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
            let (bytes, evidence) = try candidate(plan)
            #expect(plan.observation == observation)
            #expect(evidence.removed == .init(intents: 2, routines: 2, schedules: 2, presence: 3))
            #expect(evidence.retained == .init(intents: 2, routines: 1, schedules: 1, presence: 3))
            #expect(try Planner.verify(plan, observation: observation, source: source, cutoff: cutoff) == evidence)
            let result = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
            #expect(result.state.completedIntents == Array(decoded.state.completedIntents.suffix(2)))
            #expect(result.state.completedRoutineOccurrences == Array(decoded.state.completedRoutineOccurrences.suffix(1)))
            #expect(result.state.completedScheduleOccurrences == Array(decoded.state.completedScheduleOccurrences.suffix(1)))
            #expect(result.state.presenceTransitions == Array(decoded.state.presenceTransitions.suffix(3)))
            #expect(result.state.activeIntent == decoded.state.activeIntent)
            #expect(result.state.pendingRoutineRest == decoded.state.pendingRoutineRest)
            #expect(result.state.pendingScheduleOccurrence == decoded.state.pendingScheduleOccurrence)
            #expect(result.state.protectionSuppression == decoded.state.protectionSuppression)
            #expect(result.state.workdayInstances == decoded.state.workdayInstances)
            #expect(result.state.commandResultsByID == decoded.state.commandResultsByID)
            #expect(result.lastDurableObservation == decoded.lastDurableObservation)
            #expect(entry.requiredProof.contains(.copyProvenance))
            #expect(entry.requiredProof.contains(.nestedHistoryClassification))
            #expect(plan.observation.sample.requiredProof == [.rootAuthorityOwnership, .serializedAuthoritySnapshot])
            let persisted = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let clock = try #require(persisted["lastDurableObservation"] as? [String: Any])
            #expect(try #require(clock["wallTime"] as? Double) == decoded.lastDurableObservation.wallTime.timeIntervalSince1970 * 1_000)
        }
        #expect(try f.tree() == before)
    }

    @Test("Already-selected content preserves exact noncanonical bytes and fractional dates")
    func unchangedAndPrecision() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        let value = try session(fraction: 0.123456)
        try f.store.save(value)
        let source = try f.bytes("session-v1.json"), observation = try f.observation()
        let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
        let (bytes, _) = try candidate(plan)
        let original = try FileSessionSnapshotStore.decodeSnapshot(from: source)
        let decoded = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
        #expect(decoded.lastDurableObservation == original.lastDurableObservation)
        #expect(decoded.state.activeIntent == original.state.activeIntent)
        let formatted = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: bytes),
            options: [.prettyPrinted, .sortedKeys])
        try f.write("session-v1.json", formatted)
        let current = try f.observation(), before = try f.tree()
        let unchanged = Planner.plan(observation: current, source: formatted, cutoff: cutoff)
        guard case let .unchanged(result, evidence) = unchanged.disposition else {
            Issue.record("Expected an unchanged exact-byte plan"); return
        }
        #expect(result == formatted && evidence.removed.total == 0)
        #expect(evidence.sourceDigest == evidence.resultDigest)
        try Planner.verify(unchanged, observation: current, source: formatted, cutoff: cutoff)
        #expect(try f.tree() == before)
    }

    @Test("Independent verifier rejects over-deletion, reintroduction, ordering and protected-state changes")
    func tamperedContent() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        try f.store.save(session())
        let source = try f.bytes("session-v1.json"), observation = try f.observation()
        let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
        let (bytes, _) = try candidate(plan)
        let original = try FileSessionSnapshotStore.decodeSnapshot(from: source)
        let result = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
        var mutations: [SessionSnapshot] = []
        var state = result.state
        state.completedIntents.removeFirst(); mutations.append(replacing(result, state: state))
        state = result.state; state.completedIntents.insert(original.state.completedIntents[0], at: 0)
        mutations.append(replacing(result, state: state))
        state = result.state; state.completedIntents.reverse(); mutations.append(replacing(result, state: state))
        state = result.state; state.completedRoutineOccurrences = []; mutations.append(replacing(result, state: state))
        state = result.state; state.completedScheduleOccurrences = []; mutations.append(replacing(result, state: state))
        state = result.state; state.presenceTransitions.removeFirst(); mutations.append(replacing(result, state: state))
        state = result.state; state.pendingScheduleOccurrence = nil; mutations.append(replacing(result, state: state))
        state = result.state; state.pendingRoutineRest = nil; mutations.append(replacing(result, state: state))
        state = result.state; state.protectionSuppression = nil; mutations.append(replacing(result, state: state))
        state = result.state; state.activeIntent = nil; mutations.append(replacing(result, state: state))
        state = result.state; state.routineCompletedFocusCount += 1; mutations.append(replacing(result, state: state))
        state = result.state; state.commandResultsByID = [:]; mutations.append(replacing(result, state: state))
        mutations.append(SessionSnapshot(state: result.state, lastDurableObservation: result.lastDurableObservation,
            greatestTrustedWallTime: result.greatestTrustedWallTime.addingTimeInterval(0.0001),
            processLifecycle: result.processLifecycle, timeZoneIdentifier: result.timeZoneIdentifier))
        let before = try f.tree()
        for mutation in mutations {
            try FileSessionSnapshotStore.validate(mutation)
            let changed = try legacyBytes(mutation)
            // Recompute the advertised digest so the semantic check, rather
            // than a stale digest alone, must detect the tampering.
            #expect(throws: Planner.Failure.self) {
                try Planner.verify(changing(plan, bytes: changed), observation: observation, source: source, cutoff: cutoff)
            }
        }
        let wrongCodec = try M3HistoryFiles.encode(result)
        #expect(throws: Planner.Failure.self) {
            try Planner.verify(changing(plan, bytes: wrongCodec), observation: observation, source: source, cutoff: cutoff)
        }
        #expect(try f.tree() == before)
    }

    @Test("Observation membership, source digest, cutoff and peer blockers cannot be substituted")
    func bindingsAndProofs() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        try f.store.save(session())
        try f.write("unknown-evidence", Data("preserve synthetic evidence".utf8))
        let source = try f.bytes("session-v1.json"), observation = try f.observation()
        let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
        _ = try candidate(plan)
        #expect(plan.observation.sample.entries.contains { $0.issues.contains(.unknownPath) })
        #expect(plan.observation == observation)
        #expect(blocked(Planner.plan(observation: observation, source: source + Data(" ".utf8), cutoff: cutoff)) == .sourceMismatch)
        let peer = try SessionCopyFixture(); defer { peer.remove() }
        try peer.write("session-v1.json", source)
        let foreign = try peer.observation()
        let mismatched = Planner.Observation(sample: foreign.sample, entry: observation.entry)
        #expect(blocked(Planner.plan(observation: mismatched, source: source, cutoff: cutoff)) == .observationMismatch)
        #expect(throws: Planner.Failure.observationMismatch) {
            try Planner.verify(plan, observation: foreign, source: source, cutoff: cutoff)
        }
        #expect(throws: Planner.Failure.observationMismatch) {
            try Planner.verify(plan, observation: observation, source: source, cutoff: cutoff.addingTimeInterval(1))
        }
        let unstable = Planner.Observation(sample: .init(root: observation.sample.root,
            entries: observation.sample.entries, fingerprint: observation.sample.fingerprint,
            issues: [.changedDuringSample]), entry: observation.entry)
        let refusal = Planner.plan(observation: unstable, source: source, cutoff: cutoff)
        #expect(blocked(refusal) == .unsafeObservation && refusal.observation == unstable)
        for invalid in [Date(timeIntervalSinceReferenceDate: .infinity), Date(timeIntervalSinceReferenceDate: -.infinity),
                        Date(timeIntervalSinceReferenceDate: .nan)] {
            #expect(blocked(Planner.plan(observation: observation, source: source, cutoff: invalid)) == .invalidCutoff)
        }
    }

    @Test("Evidence counts and unchanged disposition cannot authorize a different candidate")
    func evidenceIntegrity() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        try f.store.save(session())
        let source = try f.bytes("session-v1.json"), observation = try f.observation()
        let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
        let (bytes, evidence) = try candidate(plan)
        let falseCounts = Planner.Evidence(sourceDigest: evidence.sourceDigest, resultDigest: evidence.resultDigest,
            removed: evidence.retained, retained: evidence.removed)
        for disposition in [Planner.Disposition.candidate(bytes, falseCounts), .unchanged(bytes, evidence)] {
            let changed = Planner.Plan(observation: observation, cutoff: cutoff, disposition: disposition)
            #expect(throws: Planner.Failure.candidateMismatch) {
                try Planner.verify(changed, observation: observation, source: source, cutoff: cutoff)
            }
        }
        let earlier = cutoff.addingTimeInterval(-100_000)
        let unchanged = Planner.plan(observation: observation, source: source, cutoff: earlier)
        guard case let .unchanged(originalBytes, noChanges) = unchanged.disposition else {
            Issue.record("Earlier finite cutoff should preserve all original bytes"); return
        }
        #expect(originalBytes == source && noChanges.removed.total == 0)
        try Planner.verify(unchanged, observation: observation, source: source, cutoff: earlier)
    }

    @Test("Original schema header refuses migrated versions without tightening ordinary loading", arguments: 1...5)
    func originalSchema(_ version: Int) throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        let bytes = try modified(legacyBytes(session()), path: ["schemaVersion"], value: version)
        #expect(try FileSessionSnapshotStore.decodeSnapshot(from: bytes).schemaVersion == 6)
        try f.write("session-v1.json", bytes)
        let observation = try f.observation(), before = try f.tree()
        #expect(blocked(Planner.plan(observation: observation, source: bytes, cutoff: cutoff)) == .unsupportedOriginalSchema)
        #expect(try f.tree() == before)
    }

    @Test("Original unknown, duplicate, malformed, depth and size evidence never becomes a candidate")
    func unsupportedBytes() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        let bytes = try legacyBytes(session()), text = try #require(String(data: bytes, encoding: .utf8))
        let variants = [
            try modified(bytes, path: ["future"], value: ["history": [1]]),
            try modified(bytes, path: ["state", "activeIntent", "future"], value: [1]),
            try modified(bytes, path: ["schemaVersion"], value: 99),
            try modified(bytes, path: ["state", "routineCompletedFocusCount"], value: -1),
            Data((String(text.dropLast()) + ",\"schemaVersion\":6}").utf8),
            Data(("{\"\\u0073chemaVersion\":{\"history\":[1]}," + text.dropFirst()).utf8),
            Data((String(repeating: "[", count: 130) + "0" + String(repeating: "]", count: 130)).utf8),
            Data(repeating: 32, count: M3RetentionPayloadInspection.maximumBytes + 1),
            Data(), Data("null".utf8), Data(bytes.dropLast())]
        for value in variants {
            try f.write("session-v1.json", value)
            let observation = try f.observation(), before = try f.tree()
            let result = Planner.plan(observation: observation, source: value, cutoff: cutoff)
            #expect(blocked(result) != nil)
            #expect(result.observation == observation)
            #expect(try f.tree() == before)
        }
        try f.write("session-v1.corrupt-unproven.json", bytes)
        let sample = try f.sample(), entry = try #require(sample.entries.first { $0.relativePath == "session-v1.corrupt-unproven.json" })
        #expect(entry.role == .unknown)
        #expect(blocked(Planner.plan(observation: .init(sample: sample, entry: entry), source: bytes, cutoff: cutoff)) == .unsupportedRole)
    }

    @Test("Strict candidate inspection rejects unknown fields even with updated evidence digests")
    func unsupportedCandidate() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        try f.store.save(session())
        let source = try f.bytes("session-v1.json"), observation = try f.observation()
        let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
        let (bytes, _) = try candidate(plan)
        let text = try #require(String(data: bytes, encoding: .utf8))
        for value in [try modified(bytes, path: ["state", "future"], value: [1]),
                      try modified(bytes, path: ["schemaVersion"], value: 5),
                      Data((String(text.dropLast()) + ",\"schemaVersion\":6}").utf8),
                      Data(repeating: 32, count: M3RetentionPayloadInspection.maximumBytes + 1)] {
            #expect(throws: Planner.Failure.self) {
                try Planner.verify(changing(plan, bytes: value), observation: observation, source: source, cutoff: cutoff)
            }
        }
    }

    @Test("Real settings, authored plans, proposals and reminder copies retain exact bytes and blockers")
    func preservedRoles() throws {
        let f = try SessionCopyFixture(); defer { f.remove() }
        try f.store.save(session())
        let proposal = try f.writePreservedRoles()
        let before = try f.tree(), sample = try f.sample()
        #expect(sample.entries.contains { $0.relativePath == "selected-day-plans-v1/selected-day-2026-09-13.json" })
        #expect(sample.entries.filter { $0.role == .proposal }.count == 2)
        #expect(sample.entries.filter { $0.role == .reminderLedger }.count == 2)
        for entry in sample.entries where [.configuration, .onboarding, .plan, .proposal, .reminderLedger].contains(entry.role) {
            let source = try f.bytes(entry.relativePath)
            let observation = Planner.Observation(sample: sample, entry: entry)
            let plan = Planner.plan(observation: observation, source: source, cutoff: cutoff)
            #expect(blocked(plan) == .unsupportedRole && plan.observation == observation)
            if [.proposal, .reminderLedger].contains(entry.role) {
                #expect(entry.payload == .supportedHistoryAndRuntime)
                #expect(entry.requiredProof.contains(.nestedHistoryClassification))
            } else { #expect(entry.payload == .supportedPreservedData) }
        }
        let proposalBytes = try f.bytes("selected-day-plans-v1/proposals-v1/proposal-\(try #require(proposal.id).uuidString.lowercased()).json")
        #expect(SHA256.hash(data: proposalBytes).map { String(format: "%02x", $0) }.joined() == proposal.hash)
        #expect(try f.tree() == before)
    }

    private func session(fraction: Double = 0) throws -> SessionSnapshot {
        let now = cutoff.addingTimeInterval(3_600 + fraction), scope = UUID()
        let old = workday(start: -86_400, end: 0), current = workday(start: -7_200, end: 7_200)
        let active = Intent(id: UUID(), kind: .focus, source: .manual,
            clockAnchor: .init(wallStartedAt: now.addingTimeInterval(-600),
                continuousStartedAt: .init(scopeID: scope, seconds: 0), plannedDuration: 1_800))
        let completions = [(-300.0, -120.0), (-60, 0), (-30, 120), (1_000, 1_200)].map { start, end in
            CompletedIntent(intent: .init(id: UUID(), kind: .focus, source: .manual,
                clockAnchor: .init(wallStartedAt: cutoff.addingTimeInterval(start),
                    continuousStartedAt: .init(scopeID: UUID(), seconds: 0), plannedDuration: end - start)),
                endedAt: cutoff.addingTimeInterval(end), reason: .completed)
        }
        var state = SessionState(activeIntent: active, automation: .running, completedIntents: completions,
            routineCompletedFocusCount: 7, commandResultsByID: [UUID(): .applied])
        state.workdayInstances = [old, current]; state.currentWorkdayInstanceID = current.id
        state.routineLogicalWorkdayID = current.logicalWorkdayID
        state.historyRetentionPolicy = .forever
        state.completedRoutineOccurrences = [-120.0, 0, 120].map {
            .init(occurrence: routine(current, start: $0 > 0 ? -30 : $0 - 60), endedAt: cutoff.addingTimeInterval($0), reason: .completed)
        }
        state.completedScheduleOccurrences = [-120.0, 0, 120].map {
            .init(occurrence: schedule(start: $0 > 0 ? -30 : $0 - 60), endedAt: cutoff.addingTimeInterval($0), reason: .completed)
        }
        state.pendingRoutineRest = routine(current, start: 3_600)
        state.pendingScheduleOccurrence = .init(occurrence: schedule(start: 3_540), reason: .protectionBlocked,
            eligibleAt: now, totalProtectionDeferredDuration: 60)
        state.protectionSuppression = .init(source: .schedule, confidence: .blocked, suppressedAt: now)
        state.lastScheduleEvaluationAt = now
        state.presenceTransitions = [-600.0, -300].map {
            PresenceTransition(id: UUID(), workdayInstanceID: old.id, at: cutoff.addingTimeInterval($0), bucket: .activeUse)
        } + [-120.0, -60, 60, 300].map {
            PresenceTransition(id: UUID(), workdayInstanceID: current.id, at: cutoff.addingTimeInterval($0), bucket: .activeUse)
        }
        let value = SessionSnapshot(state: state,
            lastDurableObservation: .init(wallTime: now, continuousTime: .init(scopeID: scope, seconds: 600)),
            greatestTrustedWallTime: now, processLifecycle: .running, timeZoneIdentifier: "America/Vancouver")
        try FileSessionSnapshotStore.validate(value)
        return value
    }

    private func workday(start: Double, end: Double) -> WorkdayInstance {
        .init(id: UUID(), logicalWorkdayID: UUID(), ruleID: UUID(), ruleRevision: 0, lineageSegment: 0,
            localDayKey: "2026-09-14", startAt: cutoff.addingTimeInterval(start), endAt: cutoff.addingTimeInterval(end),
            timeZoneIdentifier: "America/Vancouver", utcOffsetAtStart: -25_200)
    }
    private func routine(_ workday: WorkdayInstance, start: Double) -> RoutineRestOccurrence {
        .init(id: UUID(), revision: 0, workdayInstanceID: workday.id, logicalWorkdayID: workday.logicalWorkdayID,
            cadenceSequence: 1, kind: .short, plannedDuration: 60, scheduledStartAt: cutoff.addingTimeInterval(start),
            latestStartAt: cutoff.addingTimeInterval(start + 120), totalSnoozedDuration: 0,
            totalProtectionDeferredDuration: 30, pendingProtectionConfidence: .blocked, totalExtendedDuration: 0)
    }
    private func schedule(start: Double) -> ScheduleOccurrence {
        .init(id: .init(ruleID: UUID(), ruleRevision: 0, logicalLocalDate: "2026-09-14"), kind: .focus,
            startPolicy: .notify, scheduledStartAt: cutoff.addingTimeInterval(start),
            scheduledEndAt: cutoff.addingTimeInterval(start + 600), graceEndsAt: cutoff.addingTimeInterval(start + 300),
            timeZoneIdentifier: "America/Vancouver", utcOffsetAtStart: -25_200)
    }
    private func replacing(_ value: SessionSnapshot, state: SessionState) -> SessionSnapshot {
        .init(state: state, lastDurableObservation: value.lastDurableObservation,
            greatestTrustedWallTime: value.greatestTrustedWallTime, processLifecycle: value.processLifecycle,
            timeZoneIdentifier: value.timeZoneIdentifier)
    }
    private func legacyBytes(_ value: SessionSnapshot) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(value)
    }
    private func candidate(_ plan: Planner.Plan) throws -> (Data, Planner.Evidence) {
        guard case let .candidate(bytes, evidence) = plan.disposition else {
            Issue.record("Expected candidate, got \(plan.disposition)"); throw CocoaError(.coderInvalidValue)
        }
        return (bytes, evidence)
    }
    private func blocked(_ plan: Planner.Plan) -> Planner.Failure? {
        if case let .blocked(reason) = plan.disposition { return reason }; return nil
    }
    private func changing(_ plan: Planner.Plan, bytes: Data) throws -> Planner.Plan {
        let (_, evidence) = try candidate(plan)
        return .init(observation: plan.observation, cutoff: plan.cutoff,
            disposition: .candidate(bytes, .init(sourceDigest: evidence.sourceDigest,
                resultDigest: M3HistoryFiles.digest(bytes), removed: evidence.removed, retained: evidence.retained)))
    }
    private func modified(_ bytes: Data, path: [String], value: Any) throws -> Data {
        func replacing(_ object: Any, path: ArraySlice<String>) throws -> Any {
            guard let key = path.first else { return value }
            var object = try #require(object as? [String: Any])
            object[key] = try replacing(object[key] ?? NSNull(), path: path.dropFirst()); return object
        }
        return try JSONSerialization.data(withJSONObject: replacing(JSONSerialization.jsonObject(with: bytes), path: path[...]))
    }
}

private final class SessionCopyFixture: M3RetentionInventoryReading {
    let ownership: RetentionTestDirectory
    let generation = "legacy-json-backups/2026-09-19T03-00-00Z-51A79FF2-5550-4ECD-B2C2-C5241A405900"
    init() throws { ownership = try .create() }
    var store: FileSessionSnapshotStore { .init(url: url("session-v1.json")) }
    func url(_ path: String) -> URL { ownership.root.appending(path: path) }
    func remove() { try? FileManager.default.removeItem(at: ownership.root) }
    func bytes(_ path: String) throws -> Data { try Data(contentsOf: url(path)) }
    func write(_ path: String, _ bytes: Data) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url(path))
    }
    func sample() throws -> M3RetentionCopySample { try M3RetentionCopyInventory.sample(using: self) }
    func observation() throws -> M3RetentionSessionCopyPlanner.Observation {
        let sample = try sample()
        return .init(sample: sample, entry: try #require(sample.entries.first { $0.relativePath == "session-v1.json" }))
    }
    func children(_ path: [String]) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url(path.joined(separator: "/")).path)
    }
    func contents(_ path: [String], maximumBytes: Int) throws -> Data {
        let value = try bytes(path.joined(separator: "/"))
        guard value.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }; return value
    }
    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata {
        var info = stat()
        guard lstat(url(path.joined(separator: "/")).path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return .init(kind: info.st_mode & S_IFMT == S_IFDIR ? .directory : .regular,
            device: UInt64(bitPattern: Int64(info.st_dev)), inode: info.st_ino, links: UInt64(info.st_nlink), size: info.st_size,
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changedSeconds: Int64(info.st_ctimespec.tv_sec), changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
    }
    struct State: Equatable { let metadata: M3RetentionFileMetadata; let bytes: Data? }
    func tree() throws -> [String: State] {
        var result: [String: State] = [:]
        func walk(_ path: [String]) throws {
            let info = try metadata(path)
            result[path.joined(separator: "/")] = .init(metadata: info,
                bytes: info.kind == .regular ? try bytes(path.joined(separator: "/")) : nil)
            if info.kind == .directory { for name in try children(path) { try walk(path + [name]) } }
        }
        try walk([]); return result
    }
    func writePreservedRoles() throws -> PlanProposal {
        let config = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let configStore = FileGentleLoopConfigurationStore(url: url("configuration-v1.json"))
        try configStore.save(config); try configStore.save(config)
        let onboardingStore = FileOnboardingProgressStore(url: url("onboarding-v1.json"))
        let progress = OnboardingProgress.fresh(configuration: config, launchAtLoginEnabled: false)
        try onboardingStore.save(progress); try onboardingStore.save(progress)
        let day = SelectedDayPlanDate(year: 2026, month: 9, day: 19), sourceID = UUID(), nextID = UUID()
        let blocks: [SelectedDayPlanBlock] = [.init(id: sourceID, kind: .focus, startMinute: 540, endMinute: 600, note: "Keep"),
                                             .init(id: nextID, kind: .rest, startMinute: 600, endMinute: 615, note: "Keep")]
        let planStore = FileSelectedDayPlanStore(rootURL: url("selected-day-plans-v1"))
        let service = PlanCommandService(store: planStore, workdayProvider: CopyPlanWorkday())
        let saved = try service.save(blocks: blocks, for: day, expectedRevision: 0, within: CopyPlanWorkday().workday(for: day))
        _ = try service.save(blocks: blocks, for: day, expectedRevision: saved.revision, within: CopyPlanWorkday().workday(for: day))
        let earlier = SelectedDayPlanDate(year: 2026, month: 9, day: 13)
        _ = try service.save(blocks: blocks, for: earlier, expectedRevision: 0, within: CopyPlanWorkday().workday(for: earlier))
        let proposalService = PlanProposalService(planService: service,
            proposalStore: FilePlanProposalStore(rootURL: url("selected-day-plans-v1/proposals-v1")))
        let proposal = try proposalService.propose(.init(date: day, operation: .move,
            block: .init(id: sourceID, kind: .focus, startMinute: 530, endMinute: 590, note: "Keep")))
        var runtime = try SelectedDayPlanReminderRuntime(plan: .init(date: day, revision: 1, blocks: blocks), currentBlockID: sourceID)
        runtime.advance(to: 600)
        try FileSelectedDayPlanReminderOccurrenceStore(rootURL: url("selected-day-reminder-occurrences-v1"))
            .save(try #require(runtime.occurrence))
        for path in ["configuration-v1.json", "configuration-v1.backup.json", "onboarding-v1.json", "onboarding-v1.backup.json",
                     "selected-day-plans-v1", "selected-day-reminder-occurrences-v1"] {
            try FileManager.default.createDirectory(at: url(generation), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url(path), to: url(generation + "/" + path))
        }
        return proposal
    }
}

private struct CopyPlanWorkday: SelectedDayPlanWorkdayProviding {
    func workday(for date: SelectedDayPlanDate) -> SelectedDayPlanWorkday {
        .init(isEnabled: true, startMinute: 480, endMinute: 1_200)
    }
}
