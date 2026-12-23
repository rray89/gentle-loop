import Foundation
import GentleLoopCore

/// Pure content planning for a supported legacy session observation. Neither
/// an observation nor a candidate grants ownership or permission to write.
enum M3RetentionSessionCopyPlanner {
    struct Observation: Equatable, Sendable {
        let sample: M3RetentionCopySample
        let entry: M3RetentionCopyEntry
    }

    struct Counts: Equatable, Sendable {
        let intents: Int
        let routines: Int
        let schedules: Int
        let presence: Int
        var total: Int { intents + routines + schedules + presence }
    }

    struct Evidence: Equatable, Sendable {
        let sourceDigest: String
        let resultDigest: String
        let removed: Counts
        let retained: Counts
    }

    enum Failure: Error, Equatable, Sendable {
        case invalidCutoff, observationMismatch, unsafeObservation, sourceMismatch
        case unsupportedRole, unsupportedPayload, unsupportedOriginalSchema
        case candidateMismatch, transformationFailed
    }

    enum Disposition: Equatable, Sendable {
        case unchanged(Data, Evidence)
        case candidate(Data, Evidence)
        case blocked(Failure)
    }

    /// Keeps the complete observation, including every issue/proof on peer
    /// entries. Content evidence never discharges those independent blockers.
    /// Deliberately not Codable: candidate history is not a metadata receipt.
    struct Plan: Equatable, Sendable {
        let observation: Observation
        let cutoff: Date
        let disposition: Disposition
    }

    static func plan(observation: Observation, source: Data, cutoff: Date) -> Plan {
        let disposition: Disposition
        do {
            let original = try validateSource(observation, source: source, cutoff: cutoff)
            // The existing selector accepts repository default-date encoding;
            // the observed legacy file and candidate use milliseconds instead.
            let selected = try M3HistoryRetention.sanitizedSession(
                M3HistoryFiles.encode(original), cutoff: cutoff)
            let value = try JSONDecoder().decode(SessionSnapshot.self, from: selected)
            let bytes: Data
            if value == original {
                bytes = source // Preserve noncanonical but supported input verbatim.
            } else {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .millisecondsSince1970
                encoder.outputFormatting = [.sortedKeys]
                bytes = try encoder.encode(value)
            }
            let evidence = try verifyContent(original: original, source: source,
                candidate: bytes, cutoff: cutoff)
            disposition = evidence.removed.total == 0
                ? .unchanged(bytes, evidence) : .candidate(bytes, evidence)
        } catch let error as Failure {
            disposition = .blocked(error)
        } catch {
            disposition = .blocked(.transformationFailed)
        }
        return Plan(observation: observation, cutoff: cutoff, disposition: disposition)
    }

    /// Independently checks a proposed plan against the caller's exact source,
    /// observation and cutoff. It does not call the planner or sanitizer.
    @discardableResult
    static func verify(_ plan: Plan, observation: Observation, source: Data,
                       cutoff: Date) throws -> Evidence {
        guard cutoff.timeIntervalSinceReferenceDate.isFinite else { throw Failure.invalidCutoff }
        guard plan.observation == observation, plan.cutoff == cutoff else {
            throw Failure.observationMismatch
        }
        let original = try validateSource(observation, source: source, cutoff: cutoff)
        let bytes: Data, recorded: Evidence, isUnchanged: Bool
        switch plan.disposition {
        case let .unchanged(data, evidence):
            bytes = data; recorded = evidence; isUnchanged = true
        case let .candidate(data, evidence):
            bytes = data; recorded = evidence; isUnchanged = false
        case let .blocked(reason): throw reason
        }
        let actual = try verifyContent(original: original, source: source,
            candidate: bytes, cutoff: cutoff)
        guard actual == recorded, isUnchanged == (actual.removed.total == 0),
              !isUnchanged || bytes == source else { throw Failure.candidateMismatch }
        return actual
    }

    private static func validateSource(_ observation: Observation, source: Data,
                                       cutoff: Date) throws -> SessionSnapshot {
        guard cutoff.timeIntervalSinceReferenceDate.isFinite else { throw Failure.invalidCutoff }
        let sample = observation.sample, entry = observation.entry
        guard sample.entries.filter({ $0.relativePath == entry.relativePath }) == [entry] else {
            throw Failure.observationMismatch
        }
        guard entry.role == .legacySession else { throw Failure.unsupportedRole }
        guard sample.issues.isEmpty, sample.root.kind == .directory,
              entry.issues.isEmpty, let metadata = entry.metadata,
              metadata.kind == .regular, metadata.links == 1,
              metadata.device == sample.root.device else { throw Failure.unsafeObservation }
        guard source.count <= M3RetentionPayloadInspection.maximumBytes,
              Int64(source.count) == metadata.size,
              entry.digest == M3HistoryFiles.digest(source) else { throw Failure.sourceMismatch }
        guard entry.payload == .supportedHistoryAndRuntime else { throw Failure.unsupportedPayload }
        return try decodeCurrent(source)
    }

    private struct Header: Decodable { let schemaVersion: Int }

    private static func decodeCurrent(_ bytes: Data) throws -> SessionSnapshot {
        do {
            // Inspect original tokens before reading the header: duplicate or
            // unknown keys must not disappear through ordinary Codable decoding.
            guard try M3RetentionPayloadInspection.inspect(bytes, role: .legacySession,
                    date: nil) == .supportedHistoryAndRuntime else { throw Failure.unsupportedPayload }
            guard try JSONDecoder().decode(Header.self, from: bytes).schemaVersion == 6 else {
                throw Failure.unsupportedOriginalSchema
            }
            return try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
        } catch let error as Failure { throw error }
        catch { throw Failure.unsupportedPayload }
    }

    private static func verifyContent(original: SessionSnapshot, source: Data,
                                      candidate: Data, cutoff: Date) throws -> Evidence {
        let result = try decodeCurrent(candidate)
        let before = original.state, after = result.state

        // Independent allowed-difference check: retain exactly the original
        // whole records in order. A fixed point alone would accept over-deletion.
        guard after.completedIntents == before.completedIntents.filter({ $0.endedAt > cutoff }),
              after.completedRoutineOccurrences == before.completedRoutineOccurrences.filter({ $0.endedAt > cutoff }),
              after.completedScheduleOccurrences == before.completedScheduleOccurrences.filter({ $0.endedAt > cutoff })
        else { throw Failure.candidateMismatch }

        // Derive each original segment's end by walking its Workday backwards,
        // independently of the selector's forward search. The real decoder has
        // already checked Workday IDs and strictly ordered transition times.
        var nextByWorkday = Dictionary(uniqueKeysWithValues: before.workdayInstances.map { ($0.id, $0.endAt) })
        var retainedPresence: [PresenceTransition] = []
        for item in before.presenceTransitions.reversed() {
            if nextByWorkday[item.workdayInstanceID].map({ $0 > cutoff }) ?? true {
                retainedPresence.append(item)
            }
            nextByWorkday[item.workdayInstanceID] = item.at
        }
        guard after.presenceTransitions == Array(retainedPresence.reversed()) else {
            throw Failure.candidateMismatch
        }

        // Restore only the four permitted arrays, then compare the entire
        // snapshot. This also covers future typed fields by default and catches
        // preserved-date precision loss across the codec bridge.
        var restored = after
        restored.completedIntents = before.completedIntents
        restored.completedRoutineOccurrences = before.completedRoutineOccurrences
        restored.completedScheduleOccurrences = before.completedScheduleOccurrences
        restored.presenceTransitions = before.presenceTransitions
        let restoredSnapshot = SessionSnapshot(state: restored,
            lastDurableObservation: result.lastDurableObservation,
            greatestTrustedWallTime: result.greatestTrustedWallTime,
            processLifecycle: result.processLifecycle, timeZoneIdentifier: result.timeZoneIdentifier)
        guard restoredSnapshot == original else { throw Failure.candidateMismatch }

        let retained = Counts(intents: after.completedIntents.count,
            routines: after.completedRoutineOccurrences.count,
            schedules: after.completedScheduleOccurrences.count, presence: after.presenceTransitions.count)
        let removed = Counts(intents: before.completedIntents.count - retained.intents,
            routines: before.completedRoutineOccurrences.count - retained.routines,
            schedules: before.completedScheduleOccurrences.count - retained.schedules,
            presence: before.presenceTransitions.count - retained.presence)
        return Evidence(sourceDigest: M3HistoryFiles.digest(source), resultDigest: M3HistoryFiles.digest(candidate),
            removed: removed, retained: retained)
    }
}
