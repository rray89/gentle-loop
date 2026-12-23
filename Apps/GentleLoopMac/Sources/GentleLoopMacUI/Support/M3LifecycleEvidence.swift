import Foundation
import GentleLoopCore

// Value-only evidence and decoding. None of these types admits an executor
// or writes a marker/checkpoint; synthetic journal validation stays Debug-only.

/// The durable marker is deliberately small. It says whether this synthetic
/// process last started or left with supported clean evidence; it never names
/// a guessed crash cause.
struct A17LifecycleMarker: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum State: String, Codable, Equatable, Sendable {
        case running
        case cleanExit
        case logout
        case knownShutdown
    }

    let version: Int
    let sessionID: UUID
    let state: State
    let changedAt: Date

    init(
        version: Int = Self.currentVersion,
        sessionID: UUID,
        state: State,
        changedAt: Date
    ) {
        self.version = version
        self.sessionID = sessionID
        self.state = state
        self.changedAt = changedAt
    }
}

/// A checkpoint is useful only when it binds a finite instant to a coherent
/// open Actual identity. Workday identifiers point to the immutable snapshots
/// captured by the synthetic scenario, not to current editable rules.
struct A17LastValidCheckpoint: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let id: UUID
    let sessionID: UUID
    let storeRevision: Int
    let at: Date
    let openExecutionID: UUID?
    let openKind: M3ActualKind?
    let workdaySnapshotIDs: [UUID]
    let historicalDays: [A17HistoricalDaySnapshot]

    init(
        version: Int = Self.currentVersion,
        id: UUID,
        sessionID: UUID,
        storeRevision: Int = 0,
        at: Date,
        openExecutionID: UUID?,
        openKind: M3ActualKind?,
        historicalDays: [A17HistoricalDaySnapshot]
    ) {
        self.version = version
        self.id = id
        self.sessionID = sessionID
        self.storeRevision = storeRevision
        self.at = at
        self.openExecutionID = openExecutionID
        self.openKind = openKind
        self.historicalDays = historicalDays
        workdaySnapshotIDs = historicalDays.map(\.id)
    }

    func isUsable() -> Bool {
        version == Self.currentVersion
            && storeRevision >= 0
            && at.timeIntervalSinceReferenceDate.isFinite
            && ((openExecutionID == nil) == (openKind == nil))
            && Set(workdaySnapshotIDs).count == workdaySnapshotIDs.count
            && workdaySnapshotIDs == historicalDays.map(\.id)
            && A17RecoveryPlanner.areUsableHistoricalDays(historicalDays)
    }
}

enum A17EvidenceClass: Codable, Equatable, Sendable {
    case unavailable
    case unknown
}

enum A17EvidenceReason: Codable, Equatable, Sendable {
    case cleanExit
    case logout
    case knownShutdown
    case processReopenedWithoutCleanMarker
    case missingMarker
    case malformedMarker
    case incoherentMarker
    case missingCheckpoint
    case invalidCheckpoint
    case checkpointAfterNow
    case checkpointNotBeforeNow
    case checkpointDoesNotBoundCleanBoundary
    case invalidCleanBoundary
    case invalidCurrentTime
}

struct A17BoundedGap: Codable, Equatable, Sendable {
    let classification: A17EvidenceClass
    let startAt: Date
    let endAt: Date
}

struct A17EvidenceAssessment: Codable, Equatable, Sendable {
    let classification: A17EvidenceClass
    let reason: A17EvidenceReason
    let boundedGap: A17BoundedGap?
    /// The caller can carry these exact bytes into its next atomic scenario
    /// write. Classification itself never repairs or rewrites evidence.
    let markerBytesToPreserve: Data?
}

enum A17LifecycleEvidenceClassifier {
    static func classify(
        markerBytes: Data?,
        checkpoint: A17LastValidCheckpoint?,
        now: Date
    ) -> A17EvidenceAssessment {
        guard now.timeIntervalSinceReferenceDate.isFinite else {
            return unavailable(.invalidCurrentTime, preserving: markerBytes)
        }

        let marker: A17LifecycleMarker?
        if let markerBytes {
            marker = try? JSONDecoder().decode(A17LifecycleMarker.self, from: markerBytes)
            guard marker?.version == A17LifecycleMarker.currentVersion,
                  marker?.changedAt.timeIntervalSinceReferenceDate.isFinite == true else {
                return unprovedGap(
                    reason: .malformedMarker,
                    checkpoint: checkpoint,
                    now: now,
                    preserving: markerBytes
                )
            }
        } else {
            marker = nil
        }

        guard let marker else {
            return unprovedGap(
                reason: .missingMarker,
                checkpoint: checkpoint,
                now: now,
                preserving: markerBytes
            )
        }

        switch marker.state {
        case .running:
            return unprovedGap(
                reason: .processReopenedWithoutCleanMarker,
                checkpoint: checkpoint,
                now: now,
                preserving: markerBytes
            )
        case .cleanExit, .logout, .knownShutdown:
            guard let checkpoint else {
                return unavailable(reason(for: marker.state), preserving: markerBytes)
            }
            guard checkpoint.isUsable() else {
                return unavailable(.invalidCheckpoint, preserving: markerBytes)
            }
            guard marker.sessionID == checkpoint.sessionID else {
                return unprovedGap(
                    reason: .incoherentMarker,
                    checkpoint: checkpoint,
                    now: now,
                    preserving: markerBytes
                )
            }
            guard checkpoint.at <= marker.changedAt, marker.changedAt < now else {
                return unavailable(
                    checkpoint.at > now
                        ? .checkpointAfterNow
                        : .checkpointDoesNotBoundCleanBoundary,
                    preserving: markerBytes
                )
            }
            return A17EvidenceAssessment(
                classification: .unavailable,
                reason: reason(for: marker.state),
                boundedGap: A17BoundedGap(
                    classification: .unavailable,
                    startAt: marker.changedAt,
                    endAt: now
                ),
                markerBytesToPreserve: markerBytes
            )
        }
    }

    private static func unprovedGap(
        reason: A17EvidenceReason,
        checkpoint: A17LastValidCheckpoint?,
        now: Date,
        preserving markerBytes: Data?
    ) -> A17EvidenceAssessment {
        guard let checkpoint, checkpoint.isUsable(), checkpoint.at < now else {
            let failure: A17EvidenceReason
            if checkpoint == nil {
                failure = .missingCheckpoint
            } else if checkpoint?.isUsable() == false {
                failure = .invalidCheckpoint
            } else if checkpoint?.at == now {
                failure = .checkpointNotBeforeNow
            } else {
                failure = .checkpointAfterNow
            }
            return unavailable(failure, preserving: markerBytes)
        }
        return A17EvidenceAssessment(
            classification: .unknown,
            reason: reason,
            boundedGap: A17BoundedGap(
                classification: .unknown,
                startAt: checkpoint.at,
                endAt: now
            ),
            markerBytesToPreserve: markerBytes
        )
    }

    private static func unavailable(
        _ reason: A17EvidenceReason,
        preserving markerBytes: Data?
    ) -> A17EvidenceAssessment {
        A17EvidenceAssessment(
            classification: .unavailable,
            reason: reason,
            boundedGap: nil,
            markerBytesToPreserve: markerBytes
        )
    }

    private static func reason(for state: A17LifecycleMarker.State) -> A17EvidenceReason {
        switch state {
        case .running: .processReopenedWithoutCleanMarker
        case .cleanExit: .cleanExit
        case .logout: .logout
        case .knownShutdown: .knownShutdown
        }
    }
}

struct A17HistoricalDaySnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let workday: M3WorkdaySnapshot
    let plannedOccurrences: [M3PlannedOccurrence]

    init(
        id: UUID,
        workday: M3WorkdaySnapshot,
        plannedOccurrences: [M3PlannedOccurrence] = []
    ) {
        self.id = id
        self.workday = workday
        self.plannedOccurrences = plannedOccurrences
    }
}

/// The adapter derives this selection from the configuration and plan that
/// are current at relaunch. Historical snapshots are used only to bound the
/// interruption interval.
struct A17CurrentScheduleSelection: Codable, Equatable, Sendable {
    let workday: M3WorkdaySnapshot
    let plannedOccurrences: [M3PlannedOccurrence]
}

struct A17GapSegment: Codable, Equatable, Sendable {
    let classification: A17EvidenceClass
    let startAt: Date
    let endAt: Date
    let workday: M3WorkdaySnapshot
}

enum A17CurrentTarget: Codable, Equatable, Sendable {
    case focus(occurrenceID: UUID, workday: M3WorkdaySnapshot)
    case rest(occurrenceID: UUID, workday: M3WorkdaySnapshot)
    case idle(workday: M3WorkdaySnapshot)
    case none(A17NoTargetReason)
}

enum A17NoTargetReason: Codable, Equatable, Sendable {
    case outsideWorkday
    case knownAway
    case noUsableCheckpoint
}

struct A17RecoveryPlan: Codable, Equatable, Sendable {
    let gapSegments: [A17GapSegment]
    let currentTarget: A17CurrentTarget
    let preservesMarkerBytes: Data?
}

/// Versioned outer record keeps the marker's original bytes opaque. A malformed
/// inner marker is valid evidence to preserve and classify; the envelope and
/// checkpoint remain strictly validated.
struct A17LifecycleMarkerEnvelope: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let storeRevision: Int
    let markerBytes: Data?

    init(version: Int = Self.currentVersion, storeRevision: Int, markerBytes: Data?) {
        self.version = version
        self.storeRevision = storeRevision
        self.markerBytes = markerBytes
    }
}

enum A17LifecycleEventKind {
    #if DEBUG
    static let labOrigin = "a17.lifecycle.lab-origin.v1"
    #endif
    static let marker = "a17.lifecycle.marker.v1"
    static let checkpoint = "a17.lifecycle.checkpoint.v1"
}

enum A17LifecycleJournal {
    private static let decoder = JSONDecoder()

    static func latestMarker(
        in events: [M3ActionEvent]
    ) throws -> (event: M3ActionEvent, envelope: A17LifecycleMarkerEnvelope)? {
        let record = try markerRecords(in: events).max {
            if $0.envelope.storeRevision != $1.envelope.storeRevision {
                return $0.envelope.storeRevision < $1.envelope.storeRevision
            }
            return $0.event.eventID.uuidString < $1.event.eventID.uuidString
        }
        return record.map { (event: $0.event, envelope: $0.envelope) }
    }

    static func latestMarkerBytes(in events: [M3ActionEvent]) throws -> Data? {
        try latestMarker(in: events)?.envelope.markerBytes
    }

    static func latestCheckpoint(
        in events: [M3ActionEvent]
    ) throws -> (event: M3ActionEvent, checkpoint: A17LastValidCheckpoint)? {
        let record = try checkpointRecords(in: events).max {
            if $0.checkpoint.storeRevision != $1.checkpoint.storeRevision {
                return $0.checkpoint.storeRevision < $1.checkpoint.storeRevision
            }
            return $0.event.eventID.uuidString < $1.event.eventID.uuidString
        }
        return record.map { (event: $0.event, checkpoint: $0.checkpoint) }
    }

    #if DEBUG
    static func validate(events: [M3ActionEvent], runtimeRevision: Int?) throws {
        let a17Events = events.filter { $0.kind.hasPrefix("a17.lifecycle.") }
        guard a17Events.isEmpty || runtimeRevision != nil else {
            throw M3DataRepositoryError.invalidRuntimeLink
        }
        for event in a17Events {
            switch event.kind {
            case A17LifecycleEventKind.labOrigin:
                guard event.occurredAt.timeIntervalSinceReferenceDate.isFinite,
                      event.idempotencyKey == event.eventID,
                      let payload = event.payload,
                      let origin = try? decoder.decode(A17LifecycleLabOrigin.self, from: payload),
                      origin.version == A17LifecycleLabOrigin.currentVersion,
                      origin.originID == event.eventID else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            case A17LifecycleEventKind.marker:
                guard event.occurredAt.timeIntervalSinceReferenceDate.isFinite,
                      event.idempotencyKey == event.eventID,
                      event.payload != nil else {
                    throw M3DataRepositoryError.invalidActionEvent
                }
            case A17LifecycleEventKind.checkpoint:
                guard event.occurredAt.timeIntervalSinceReferenceDate.isFinite,
                      event.idempotencyKey == event.eventID,
                      let payload = event.payload,
                      let checkpoint = try? decoder.decode(A17LastValidCheckpoint.self, from: payload),
                      checkpoint.isUsable(),
                      checkpoint.id == event.eventID,
                      checkpoint.storeRevision >= 0,
                      checkpoint.at == event.occurredAt else {
                    throw A17LifecycleRecoveryStoreError.invalidCheckpoint
                }
            default:
                throw M3DataRepositoryError.invalidActionEvent
            }
        }

        if !a17Events.isEmpty {
            let origins = a17Events.filter { $0.kind == A17LifecycleEventKind.labOrigin }
            guard origins.count == 1 else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }

        let markers = try markerRecords(in: a17Events)
        guard Set(markers.map { $0.envelope.storeRevision }).count == markers.count else {
            throw M3DataRepositoryError.invalidActionEvent
        }
        let checkpoints = try checkpointRecords(in: a17Events)
        guard Set(checkpoints.map { $0.checkpoint.storeRevision }).count == checkpoints.count else {
            throw A17LifecycleRecoveryStoreError.invalidCheckpoint
        }

        let revisions = markers.map { $0.envelope.storeRevision }
            + checkpoints.map { $0.checkpoint.storeRevision }
        guard revisions.allSatisfy({ $0 <= (runtimeRevision ?? -1) }) else {
            throw M3DataRepositoryError.staleRuntimeRevision
        }
        let markersByRevision = Dictionary(uniqueKeysWithValues: markers.map {
            ($0.envelope.storeRevision, $0)
        })
        let checkpointsByRevision = Dictionary(uniqueKeysWithValues: checkpoints.map {
            ($0.checkpoint.storeRevision, $0)
        })
        for revision in Set(revisions) {
            if let marker = markersByRevision[revision],
               let checkpoint = checkpointsByRevision[revision] {
                guard marker.event.occurredAt == checkpoint.checkpoint.at else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
            }
        }

        if let marker = try latestMarker(in: a17Events),
           let checkpoint = try latestCheckpoint(in: a17Events),
           marker.envelope.storeRevision == checkpoint.checkpoint.storeRevision,
           let bytes = marker.envelope.markerBytes,
           let decoded = try? decoder.decode(A17LifecycleMarker.self, from: bytes),
           decoded.version == A17LifecycleMarker.currentVersion,
           decoded.changedAt.timeIntervalSinceReferenceDate.isFinite {
            guard decoded.sessionID == checkpoint.checkpoint.sessionID else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
    }

    #endif

    private struct MarkerRecord {
        let event: M3ActionEvent
        let envelope: A17LifecycleMarkerEnvelope
    }

    private struct CheckpointRecord {
        let event: M3ActionEvent
        let checkpoint: A17LastValidCheckpoint
    }

    private static func markerRecords(in events: [M3ActionEvent]) throws -> [MarkerRecord] {
        try events.filter { $0.kind == A17LifecycleEventKind.marker }.map { event in
            guard let payload = event.payload,
                  let envelope = try? decoder.decode(A17LifecycleMarkerEnvelope.self, from: payload),
                  envelope.version == A17LifecycleMarkerEnvelope.currentVersion,
                  envelope.storeRevision >= 0 else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            return MarkerRecord(event: event, envelope: envelope)
        }
    }

    private static func checkpointRecords(in events: [M3ActionEvent]) throws -> [CheckpointRecord] {
        try events.filter { $0.kind == A17LifecycleEventKind.checkpoint }.map { event in
            guard let payload = event.payload,
                  let checkpoint = try? decoder.decode(A17LastValidCheckpoint.self, from: payload),
                  checkpoint.isUsable(),
                  checkpoint.id == event.eventID,
                  checkpoint.at == event.occurredAt else {
                throw A17LifecycleRecoveryStoreError.invalidCheckpoint
            }
            return CheckpointRecord(event: event, checkpoint: checkpoint)
        }
    }
}

enum A17RecoveryPlanningError: Error, Equatable {
    case invalidGap
    case unusableTemporalEvidence
    case invalidHistoricalWorkday
    case overlappingHistoricalWorkdays
    case invalidHistoricalOccurrence
    case overlappingHistoricalOccurrences
    case invalidAwayInterval
}

/// Deterministic value-only planning. The Core Data adapter consumes this plan
/// inside the same transaction that writes its intervals and receipt.
enum A17RecoveryPlanner {
    static func areUsableHistoricalDays(_ days: [A17HistoricalDaySnapshot]) -> Bool {
        (try? validate(historicalDays: days)) != nil
    }

    static func makePlan(
        assessment: A17EvidenceAssessment,
        checkpoint: A17LastValidCheckpoint?,
        now: Date,
        currentSchedule: A17CurrentScheduleSelection?,
        lifecycleIntervals: [M3LifecycleInterval]
    ) throws -> A17RecoveryPlan {
        let historicalDays = checkpoint?.historicalDays ?? []
        let validatedDays = try validate(historicalDays: historicalDays)
        let validatedCurrentSchedule = try currentSchedule.map(validate(currentSchedule:))
        let awayRanges = try knownAwayRanges(in: lifecycleIntervals, through: now)
        let segments: [A17GapSegment]
        if let gap = assessment.boundedGap {
            guard gap.startAt < gap.endAt,
                  gap.endAt == now,
                  gap.classification == assessment.classification,
                  let checkpoint,
                  checkpoint.isUsable(),
                  supportsBoundedGap(assessment, gap: gap, checkpoint: checkpoint) else {
                throw A17RecoveryPlanningError.invalidGap
            }
            segments = subtractAway(
                awayRanges,
                from: gap,
                in: validatedDays
            )
        } else {
            // With a valid checkpoint, a nil gap means the classifier could
            // not establish a usable temporal boundary (future/equal
            // checkpoint or clean evidence that does not bound it). Do not
            // turn that failure into a fresh current-time execution.
            guard checkpoint?.isUsable() != true else {
                throw A17RecoveryPlanningError.unusableTemporalEvidence
            }
            segments = []
        }

        let target: A17CurrentTarget
        if let checkpoint, !checkpoint.isUsable() {
            target = .none(.noUsableCheckpoint)
        } else if awayRanges.contains(where: {
            $0.startAt <= now && ($0.isOpen || now < $0.endAt)
        }) {
            target = .none(.knownAway)
        } else {
            target = try currentTarget(at: now, in: validatedCurrentSchedule)
        }
        return A17RecoveryPlan(
            gapSegments: segments,
            currentTarget: target,
            preservesMarkerBytes: assessment.markerBytesToPreserve
        )
    }

    private static func supportsBoundedGap(
        _ assessment: A17EvidenceAssessment,
        gap: A17BoundedGap,
        checkpoint: A17LastValidCheckpoint
    ) -> Bool {
        switch (assessment.classification, assessment.reason) {
        case (.unknown, .processReopenedWithoutCleanMarker),
             (.unknown, .missingMarker),
             (.unknown, .malformedMarker):
            return gap.startAt == checkpoint.at
        case (.unavailable, .cleanExit),
             (.unavailable, .logout),
             (.unavailable, .knownShutdown):
            return checkpoint.at <= gap.startAt
        default:
            return false
        }
    }

    private struct Range: Equatable {
        let startAt: Date
        let endAt: Date
        let isOpen: Bool
    }

    private static func validate(
        historicalDays: [A17HistoricalDaySnapshot]
    ) throws -> [A17HistoricalDaySnapshot] {
        let sorted = historicalDays.sorted { $0.workday.startsAt < $1.workday.startsAt }
        guard Set(sorted.map(\.id)).count == sorted.count else {
            throw A17RecoveryPlanningError.invalidHistoricalWorkday
        }
        for day in sorted {
            let workday = day.workday
            guard workday.startsAt.timeIntervalSinceReferenceDate.isFinite,
                  workday.endsAt.timeIntervalSinceReferenceDate.isFinite,
                  workday.startsAt < workday.endsAt,
                  workday.ruleRevision >= 0,
                  !workday.localDayKey.isEmpty,
                  !workday.timeZoneIdentifier.isEmpty else {
               throw A17RecoveryPlanningError.invalidHistoricalWorkday
            }
            let occurrences = day.plannedOccurrences.sorted { $0.startsAt < $1.startsAt }
            guard occurrences.allSatisfy({ occurrence in
                occurrence.dateKey == workday.localDayKey
                    && occurrence.planRevision >= 0
                    && occurrence.startsAt.timeIntervalSinceReferenceDate.isFinite
                    && occurrence.endsAt.timeIntervalSinceReferenceDate.isFinite
                    && workday.startsAt <= occurrence.startsAt
                    && occurrence.startsAt < occurrence.endsAt
                    && occurrence.endsAt <= workday.endsAt
                    && occurrence.anchorTimeZoneIdentifier == workday.timeZoneIdentifier
            }) else {
                throw A17RecoveryPlanningError.invalidHistoricalOccurrence
            }
            for pair in zip(occurrences, occurrences.dropFirst()) where pair.0.endsAt > pair.1.startsAt {
                throw A17RecoveryPlanningError.overlappingHistoricalOccurrences
            }
        }
        for pair in zip(sorted, sorted.dropFirst()) where pair.0.workday.endsAt > pair.1.workday.startsAt {
            throw A17RecoveryPlanningError.overlappingHistoricalWorkdays
        }
        return sorted
    }

    private static func validate(
        currentSchedule: A17CurrentScheduleSelection
    ) throws -> A17CurrentScheduleSelection {
        let workday = currentSchedule.workday
        guard workday.startsAt.timeIntervalSinceReferenceDate.isFinite,
              workday.endsAt.timeIntervalSinceReferenceDate.isFinite,
              workday.startsAt < workday.endsAt,
              workday.ruleRevision >= 0,
              !workday.localDayKey.isEmpty,
              !workday.timeZoneIdentifier.isEmpty else {
            throw A17RecoveryPlanningError.invalidHistoricalWorkday
        }
        for occurrence in currentSchedule.plannedOccurrences {
            guard occurrence.dateKey == workday.localDayKey,
                  occurrence.startsAt.timeIntervalSinceReferenceDate.isFinite,
                  occurrence.endsAt.timeIntervalSinceReferenceDate.isFinite,
                  workday.startsAt <= occurrence.startsAt,
                  occurrence.startsAt < occurrence.endsAt,
                  occurrence.endsAt <= workday.endsAt else {
                throw A17RecoveryPlanningError.invalidHistoricalOccurrence
            }
        }
        let occurrences = currentSchedule.plannedOccurrences.sorted { $0.startsAt < $1.startsAt }
        for pair in zip(occurrences, occurrences.dropFirst()) where pair.0.endsAt > pair.1.startsAt {
            throw A17RecoveryPlanningError.overlappingHistoricalOccurrences
        }
        return currentSchedule
    }

    private static func knownAwayRanges(
        in intervals: [M3LifecycleInterval],
        through now: Date
    ) throws -> [Range] {
        try intervals.filter { $0.kind == .away }.map { interval in
            let end = interval.endedAt ?? now
            guard interval.startedAt.timeIntervalSinceReferenceDate.isFinite,
                  end.timeIntervalSinceReferenceDate.isFinite,
                  interval.startedAt <= end else {
                throw A17RecoveryPlanningError.invalidAwayInterval
            }
            return Range(
                startAt: interval.startedAt,
                endAt: end,
                isOpen: interval.endedAt == nil
            )
        }.sorted { $0.startAt < $1.startAt }
    }

    private static func subtractAway(
        _ awayRanges: [Range],
        from gap: A17BoundedGap,
        in days: [A17HistoricalDaySnapshot]
    ) -> [A17GapSegment] {
        var result: [A17GapSegment] = []
        for day in days {
            let windowStart = max(gap.startAt, day.workday.startsAt)
            let windowEnd = min(gap.endAt, day.workday.endsAt)
            guard windowStart < windowEnd else { continue }
            var cursor = windowStart
            for away in awayRanges where away.startAt < windowEnd && cursor < away.endAt {
                let awayStart = max(windowStart, away.startAt)
                let awayEnd = min(windowEnd, away.endAt)
                if cursor < awayStart {
                    result.append(A17GapSegment(
                        classification: gap.classification,
                        startAt: cursor,
                        endAt: awayStart,
                        workday: day.workday
                    ))
                }
                cursor = max(cursor, awayEnd)
                if cursor >= windowEnd { break }
            }
            if cursor < windowEnd {
                result.append(A17GapSegment(
                    classification: gap.classification,
                    startAt: cursor,
                    endAt: windowEnd,
                    workday: day.workday
                ))
            }
        }
        return result
    }

    private static func currentTarget(
        at now: Date,
        in currentSchedule: A17CurrentScheduleSelection?
    ) throws -> A17CurrentTarget {
        guard let currentSchedule,
              currentSchedule.workday.startsAt <= now,
              now < currentSchedule.workday.endsAt else {
            return .none(.outsideWorkday)
        }
        let matchingOccurrences = currentSchedule.plannedOccurrences.filter {
            $0.startsAt <= now && now < $0.endsAt
        }
        guard matchingOccurrences.count <= 1 else {
            throw A17RecoveryPlanningError.overlappingHistoricalOccurrences
        }
        guard let occurrence = matchingOccurrences.first else {
            return .idle(workday: currentSchedule.workday)
        }
        return switch occurrence.kind {
        case .focus: .focus(occurrenceID: occurrence.occurrenceID, workday: currentSchedule.workday)
        case .rest: .rest(occurrenceID: occurrence.occurrenceID, workday: currentSchedule.workday)
        }
    }
}

enum A17LifecycleRecoveryStoreError: Error, Equatable {
    #if DEBUG
    case staleCheckpoint
    #endif
    case invalidCheckpoint
    #if DEBUG
    case missingCheckpoint
    case markerChanged
    case pendingStatePresent
    case recoveryBlocked
    #endif
}
