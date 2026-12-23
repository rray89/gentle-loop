import Foundation

public enum HistoryRetentionPolicy:
    String,
    Codable,
    CaseIterable,
    Equatable,
    Hashable,
    Sendable
{
    case thirtyDays
    case ninetyDays
    case oneYear
    case forever

    fileprivate var retainedDayCount: Int? {
        switch self {
        case .thirtyDays:
            30
        case .ninetyDays:
            90
        case .oneYear:
            365
        case .forever:
            nil
        }
    }
}

public enum HistoryRetentionPruner {
    public static func prune(
        _ state: inout SessionState,
        policy: HistoryRetentionPolicy,
        through date: Date
    ) {
        state.historyRetentionPolicy = policy
        guard
            date.timeIntervalSinceReferenceDate.isFinite,
            policy.retainedDayCount != nil
        else {
            return
        }

        let protectedWorkdayIDs = Set(
            [
                state.currentWorkdayInstanceID,
                state.activeIntent?.workdayInstanceID,
                state.pendingRoutineRest?.workdayInstanceID,
                state.activeRoutineRest?.workdayInstanceID,
            ].compactMap { $0 }
        )
        let expiredWorkdayIDs = Set(
            state.workdayInstances.compactMap { instance in
                isExpired(
                    instance.endAt,
                    through: date,
                    policy: policy,
                    timeZoneIdentifier:
                        instance.timeZoneIdentifier
                )
                    && !protectedWorkdayIDs.contains(instance.id)
                    ? instance.id
                    : nil
            }
        )

        state.completedIntents.removeAll { completed in
            if let workdayID = completed.intent.workdayInstanceID {
                return expiredWorkdayIDs.contains(workdayID)
            }
            return isExpired(
                completed.endedAt,
                through: date,
                policy: policy,
                timeZoneIdentifier: nil
            )
        }
        state.completedRoutineOccurrences.removeAll {
            expiredWorkdayIDs.contains($0.occurrence.workdayInstanceID)
        }
        state.completedScheduleOccurrences.removeAll {
            isExpired(
                $0.occurrence.scheduledStartAt,
                through: date,
                policy: policy,
                timeZoneIdentifier:
                    $0.occurrence.timeZoneIdentifier
            )
        }
        state.presenceTransitions.removeAll {
            expiredWorkdayIDs.contains($0.workdayInstanceID)
        }
        state.workdayInstances.removeAll {
            expiredWorkdayIDs.contains($0.id)
        }

        if
            let logicalID = state.routineLogicalWorkdayID,
            !state.workdayInstances.contains(where: {
                $0.logicalWorkdayID == logicalID
            }),
            state.pendingRoutineRest == nil,
            state.activeRoutineRest == nil
        {
            state.routineLogicalWorkdayID = nil
            state.routineCompletedFocusCount = 0
            state.routineCadenceSequence = 0
        }
    }

    /// Uses the same local-calendar cutoff as `prune`, allowing typed
    /// persistence adapters to apply retention to records not projected into
    /// the compatibility session document.
    public static func isExpired(
        _ itemDate: Date,
        through date: Date,
        policy: HistoryRetentionPolicy,
        timeZoneIdentifier: String?
    ) -> Bool {
        guard let days = policy.retainedDayCount else {
            return false
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZoneIdentifier.flatMap(
            TimeZone.init(identifier:)
        ) ?? TimeZone(secondsFromGMT: 0)!
        let today = calendar.startOfDay(for: date)
        guard
            let cutoff = calendar.date(
                byAdding: .day,
                value: -days,
                to: today
            )
        else {
            return false
        }
        return itemDate < cutoff
    }
}

public enum ObservationPresence: Equatable, Sendable {
    case active
    case away
    case unknown
}

public struct HistoryDeletionContext: Equatable, Sendable {
    public let currentWorkWindow: WorkWindowMatch?
    public let newWorkdayInstanceID: UUID
    public let newLogicalWorkdayID: UUID

    public init(
        currentWorkWindow: WorkWindowMatch?,
        newWorkdayInstanceID: UUID,
        newLogicalWorkdayID: UUID
    ) {
        self.currentWorkWindow = currentWorkWindow
        self.newWorkdayInstanceID = newWorkdayInstanceID
        self.newLogicalWorkdayID = newLogicalWorkdayID
    }
}

public enum PresenceBucket:
    String,
    Codable,
    CaseIterable,
    Equatable,
    Hashable,
    Sendable
{
    case activeUse
    case breakScreenVisible
    case away
    case unknown
}

public struct PresenceTransition:
    Codable,
    Equatable,
    Identifiable,
    Sendable
{
    public let id: UUID
    public let workdayInstanceID: UUID
    public let at: Date
    public let bucket: PresenceBucket

    public init(
        id: UUID,
        workdayInstanceID: UUID,
        at: Date,
        bucket: PresenceBucket
    ) {
        self.id = id
        self.workdayInstanceID = workdayInstanceID
        self.at = at
        self.bucket = bucket
    }
}

public enum PresenceHistoryRecordingError: Error, Equatable, Sendable {
    case missingWorkdayInstance
    case outsideWorkdayInstance
    case transitionPredatesHistory
    case invalidBackfillRange
}

public enum PresenceHistoryRecorder {
    public static func record(
        _ bucket: PresenceBucket,
        for workdayInstanceID: UUID,
        at date: Date,
        id: UUID,
        in state: inout SessionState
    ) throws {
        guard
            date.timeIntervalSinceReferenceDate.isFinite,
            let workday = state.workdayInstances.first(
                where: { $0.id == workdayInstanceID }
            )
        else {
            throw PresenceHistoryRecordingError.missingWorkdayInstance
        }
        guard date >= workday.startAt, date <= workday.endAt else {
            throw PresenceHistoryRecordingError.outsideWorkdayInstance
        }

        let latestIndex = state.presenceTransitions.lastIndex {
            $0.workdayInstanceID == workdayInstanceID
        }
        if let latestIndex {
            let latest = state.presenceTransitions[latestIndex]
            guard date >= latest.at else {
                throw PresenceHistoryRecordingError
                    .transitionPredatesHistory
            }
            if date == latest.at {
                state.presenceTransitions[latestIndex] = PresenceTransition(
                    id: id,
                    workdayInstanceID: workdayInstanceID,
                    at: date,
                    bucket: bucket
                )
                if
                    let previousIndex = state.presenceTransitions[..<latestIndex]
                        .lastIndex(where: {
                            $0.workdayInstanceID == workdayInstanceID
                        }),
                    state.presenceTransitions[previousIndex].bucket
                        == bucket
                {
                    state.presenceTransitions.remove(at: latestIndex)
                }
                return
            }
            guard latest.bucket != bucket else {
                return
            }
        }

        state.presenceTransitions.append(PresenceTransition(
            id: id,
            workdayInstanceID: workdayInstanceID,
            at: date,
            bucket: bucket
        ))
    }

    /// Rewrites a bounded provisional run when a later observation supplies
    /// an earlier boundary, such as the last input time at the idle threshold.
    /// Transitions after the observation remain untouched.
    public static func backfill(
        _ bucket: PresenceBucket,
        for workdayInstanceID: UUID,
        from startDate: Date,
        through observationDate: Date,
        id: UUID,
        in state: inout SessionState
    ) throws {
        guard
            startDate.timeIntervalSinceReferenceDate.isFinite,
            observationDate.timeIntervalSinceReferenceDate.isFinite,
            startDate <= observationDate
        else {
            throw PresenceHistoryRecordingError.invalidBackfillRange
        }
        guard
            let workday = state.workdayInstances.first(
                where: { $0.id == workdayInstanceID }
            )
        else {
            throw PresenceHistoryRecordingError.missingWorkdayInstance
        }
        guard
            startDate >= workday.startAt,
            observationDate <= workday.endAt
        else {
            throw PresenceHistoryRecordingError.outsideWorkdayInstance
        }

        var rewritten = state.presenceTransitions
            .filter { $0.workdayInstanceID == workdayInstanceID }
            .filter {
                !($0.at >= startDate && $0.at <= observationDate)
            }
        rewritten.append(PresenceTransition(
            id: id,
            workdayInstanceID: workdayInstanceID,
            at: startDate,
            bucket: bucket
        ))
        rewritten.sort {
            if $0.at == $1.at {
                return $0.id.uuidString < $1.id.uuidString
            }
            return $0.at < $1.at
        }

        var canonical: [PresenceTransition] = []
        for transition in rewritten {
            if let last = canonical.last, last.at == transition.at {
                canonical[canonical.count - 1] = transition
            } else if canonical.last?.bucket != transition.bucket {
                canonical.append(transition)
            }
        }
        state.presenceTransitions.removeAll {
            $0.workdayInstanceID == workdayInstanceID
        }
        state.presenceTransitions.append(contentsOf: canonical)
    }
}

public struct HistoryBaseSegment:
    Equatable,
    Identifiable,
    Sendable
{
    public let id: String
    public let bucket: PresenceBucket
    public let startAt: Date
    public let endAt: Date

    public var duration: TimeInterval {
        endAt.timeIntervalSince(startAt)
    }

    public init(
        id: String,
        bucket: PresenceBucket,
        startAt: Date,
        endAt: Date
    ) {
        self.id = id
        self.bucket = bucket
        self.startAt = startAt
        self.endAt = endAt
    }
}

public struct IntentOverlaySummary: Equatable, Sendable {
    public let plannedFocusActiveDuration: TimeInterval
    public let plannedFocusAwayDuration: TimeInterval
    public let plannedRestPresentedDuration: TimeInterval
    public let plannedRestActiveWithoutPresentationDuration: TimeInterval
    public let plannedRestAwayOverlapDuration: TimeInterval

    public init(
        plannedFocusActiveDuration: TimeInterval,
        plannedFocusAwayDuration: TimeInterval,
        plannedRestPresentedDuration: TimeInterval,
        plannedRestActiveWithoutPresentationDuration: TimeInterval,
        plannedRestAwayOverlapDuration: TimeInterval
    ) {
        self.plannedFocusActiveDuration = plannedFocusActiveDuration
        self.plannedFocusAwayDuration = plannedFocusAwayDuration
        self.plannedRestPresentedDuration = plannedRestPresentedDuration
        self.plannedRestActiveWithoutPresentationDuration =
            plannedRestActiveWithoutPresentationDuration
        self.plannedRestAwayOverlapDuration =
            plannedRestAwayOverlapDuration
    }
}

public struct RestOutcomeSummary: Equatable, Sendable {
    public let totalOccurrenceCount: Int
    public let completedCount: Int
    public let snoozedCount: Int
    public let skippedCount: Int
    public let extendedCount: Int
    public let awayElapsedCount: Int

    public init(
        totalOccurrenceCount: Int,
        completedCount: Int,
        snoozedCount: Int,
        skippedCount: Int,
        extendedCount: Int,
        awayElapsedCount: Int
    ) {
        self.totalOccurrenceCount = totalOccurrenceCount
        self.completedCount = completedCount
        self.snoozedCount = snoozedCount
        self.skippedCount = skippedCount
        self.extendedCount = extendedCount
        self.awayElapsedCount = awayElapsedCount
    }
}

public struct WorkdayInsight:
    Equatable,
    Identifiable,
    Sendable
{
    public var id: UUID {
        workdayInstance.id
    }

    public let workdayInstance: WorkdayInstance
    public let observationBoundary: Date
    public let baseSegments: [HistoryBaseSegment]
    public let overlays: IntentOverlaySummary
    public let restOutcomes: RestOutcomeSummary
    public let longestActiveUseDuration: TimeInterval
    public let completedFocusIntervalDurations: [TimeInterval]
    public let medianFocusIntervalDuration: TimeInterval?

    public var localDayKey: String {
        workdayInstance.localDayKey
    }

    public var trackedDuration: TimeInterval {
        max(
            0,
            observationBoundary.timeIntervalSince(
                workdayInstance.startAt
            )
        )
    }

    public var activeUseDuration: TimeInterval {
        duration(for: .activeUse)
    }

    public var breakScreenVisibleDuration: TimeInterval {
        duration(for: .breakScreenVisible)
    }

    public var awayDuration: TimeInterval {
        duration(for: .away)
    }

    public var unknownDuration: TimeInterval {
        duration(for: .unknown)
    }

    public var partitionDifference: TimeInterval {
        trackedDuration
            - activeUseDuration
            - breakScreenVisibleDuration
            - awayDuration
            - unknownDuration
    }

    public func roundedDurationSeconds(
        for bucket: PresenceBucket
    ) -> Int {
        roundedBaseSeconds[bucket, default: 0]
    }

    public init(
        workdayInstance: WorkdayInstance,
        observationBoundary: Date,
        baseSegments: [HistoryBaseSegment],
        overlays: IntentOverlaySummary,
        restOutcomes: RestOutcomeSummary,
        longestActiveUseDuration: TimeInterval,
        completedFocusIntervalDurations: [TimeInterval]
    ) {
        self.workdayInstance = workdayInstance
        self.observationBoundary = observationBoundary
        self.baseSegments = baseSegments
        self.overlays = overlays
        self.restOutcomes = restOutcomes
        self.longestActiveUseDuration = longestActiveUseDuration
        self.completedFocusIntervalDurations =
            completedFocusIntervalDurations
        medianFocusIntervalDuration = Self.median(
            completedFocusIntervalDurations.sorted()
        )
    }

    private func duration(for bucket: PresenceBucket) -> TimeInterval {
        baseSegments
            .filter { $0.bucket == bucket }
            .reduce(0) { $0 + $1.duration }
    }

    private var roundedBaseSeconds: [PresenceBucket: Int] {
        let values = PresenceBucket.allCases.map { bucket in
            (
                bucket: bucket,
                duration: max(0, duration(for: bucket))
            )
        }
        var result = Dictionary(
            uniqueKeysWithValues: values.map {
                ($0.bucket, Int($0.duration.rounded(.down)))
            }
        )
        let target = Int(max(0, trackedDuration).rounded())
        let allocated = result.values.reduce(0, +)
        let remaining = max(0, target - allocated)
        let ranked = values.enumerated()
            .filter { $0.element.duration > 0 }
            .sorted { lhs, rhs in
                let lhsFraction =
                    lhs.element.duration
                        - lhs.element.duration.rounded(.down)
                let rhsFraction =
                    rhs.element.duration
                        - rhs.element.duration.rounded(.down)
                if lhsFraction == rhsFraction {
                    return lhs.offset < rhs.offset
                }
                return lhsFraction > rhsFraction
            }
        for item in ranked.prefix(remaining) {
            result[item.element.bucket, default: 0] += 1
        }
        return result
    }

    private static func median(
        _ sortedValues: [TimeInterval]
    ) -> TimeInterval? {
        guard !sortedValues.isEmpty else {
            return nil
        }
        let middle = sortedValues.count / 2
        if sortedValues.count.isMultiple(of: 2) {
            return (sortedValues[middle - 1] + sortedValues[middle]) / 2
        }
        return sortedValues[middle]
    }
}

public enum HistoryAggregator {
    public static func summarize(
        _ state: SessionState,
        through observationBoundary: Date
    ) -> [WorkdayInsight] {
        state.workdayInstances
            .filter { $0.startAt < observationBoundary }
            .sorted {
                ($0.startAt, $0.lineageSegment, $0.id.uuidString)
                    < ($1.startAt, $1.lineageSegment, $1.id.uuidString)
            }
            .compactMap { instance in
                summarize(
                    instance,
                    state: state,
                    through: observationBoundary
                )
            }
    }

    private static func summarize(
        _ instance: WorkdayInstance,
        state: SessionState,
        through observationBoundary: Date
    ) -> WorkdayInsight? {
        let boundary = min(instance.endAt, observationBoundary)
        guard boundary > instance.startAt else {
            return nil
        }
        let segments = baseSegments(
            for: instance,
            transitions: state.presenceTransitions,
            through: boundary
        )
        let intents = intentIntervals(
            in: state,
            instance: instance,
            through: boundary
        )
        let overlays = overlaySummary(
            intents: intents,
            baseSegments: segments
        )
        let focusDurations = intents
            .filter { $0.intent.kind == .focus && $0.isCompleted }
            .map { $0.endAt.timeIntervalSince($0.startAt) }
            .filter { $0 > 0 }
            .sorted()
        return WorkdayInsight(
            workdayInstance: instance,
            observationBoundary: boundary,
            baseSegments: segments,
            overlays: overlays,
            restOutcomes: restOutcomeSummary(
                state: state,
                instance: instance,
                through: boundary,
                observationBoundary: observationBoundary
            ),
            longestActiveUseDuration: segments
                .filter { $0.bucket == .activeUse }
                .map(\.duration)
                .max() ?? 0,
            completedFocusIntervalDurations: focusDurations
        )
    }

    private static func baseSegments(
        for instance: WorkdayInstance,
        transitions: [PresenceTransition],
        through boundary: Date
    ) -> [HistoryBaseSegment] {
        let relevant = transitions
            .filter {
                $0.workdayInstanceID == instance.id
                    && $0.at >= instance.startAt
                    && $0.at <= boundary
            }
            .enumerated()
            .sorted {
                if $0.element.at == $1.element.at {
                    return $0.offset < $1.offset
                }
                return $0.element.at < $1.element.at
            }
            .map(\.element)

        var result: [HistoryBaseSegment] = []
        var currentStart = instance.startAt
        var currentBucket = PresenceBucket.unknown
        for transition in relevant {
            if transition.at > currentStart {
                appendSegment(
                    bucket: currentBucket,
                    startAt: currentStart,
                    endAt: transition.at,
                    workdayID: instance.id,
                    to: &result
                )
            }
            currentStart = transition.at
            currentBucket = transition.bucket
        }
        appendSegment(
            bucket: currentBucket,
            startAt: currentStart,
            endAt: boundary,
            workdayID: instance.id,
            to: &result
        )
        return result
    }

    private static func appendSegment(
        bucket: PresenceBucket,
        startAt: Date,
        endAt: Date,
        workdayID: UUID,
        to result: inout [HistoryBaseSegment]
    ) {
        guard startAt < endAt else {
            return
        }
        if
            let last = result.last,
            last.bucket == bucket,
            last.endAt == startAt
        {
            result.removeLast()
            result.append(HistoryBaseSegment(
                id: last.id,
                bucket: bucket,
                startAt: last.startAt,
                endAt: endAt
            ))
            return
        }
        result.append(HistoryBaseSegment(
            id: "\(workdayID.uuidString.lowercased())-\(result.count)",
            bucket: bucket,
            startAt: startAt,
            endAt: endAt
        ))
    }

    private struct IntentInterval {
        let intent: Intent
        let startAt: Date
        let endAt: Date
        let isCompleted: Bool
    }

    private static func intentIntervals(
        in state: SessionState,
        instance: WorkdayInstance,
        through boundary: Date
    ) -> [IntentInterval] {
        var intervals = state.completedIntents.compactMap { completed in
            intentInterval(
                completed.intent,
                endedAt: completed.endedAt,
                isCompleted: true,
                instance: instance,
                boundary: boundary
            )
        }
        if let active = state.activeIntent,
           let interval = intentInterval(
               active,
               endedAt: boundary,
               isCompleted: false,
               instance: instance,
               boundary: boundary
           )
        {
            intervals.append(interval)
        }
        return intervals
    }

    private static func intentInterval(
        _ intent: Intent,
        endedAt: Date,
        isCompleted: Bool,
        instance: WorkdayInstance,
        boundary: Date
    ) -> IntentInterval? {
        guard
            intent.workdayInstanceID == nil
                || intent.workdayInstanceID == instance.id
        else {
            return nil
        }
        let start = max(intent.startedAt, instance.startAt)
        let end = min(endedAt, boundary, instance.endAt)
        guard start < end else {
            return nil
        }
        return IntentInterval(
            intent: intent,
            startAt: start,
            endAt: end,
            isCompleted: isCompleted
        )
    }

    private static func overlaySummary(
        intents: [IntentInterval],
        baseSegments: [HistoryBaseSegment]
    ) -> IntentOverlaySummary {
        var focusActive: TimeInterval = 0
        var focusAway: TimeInterval = 0
        var restPresented: TimeInterval = 0
        var restActive: TimeInterval = 0
        var restAway: TimeInterval = 0

        for intent in intents {
            for segment in baseSegments {
                let overlap = overlapDuration(
                    startA: intent.startAt,
                    endA: intent.endAt,
                    startB: segment.startAt,
                    endB: segment.endAt
                )
                guard overlap > 0 else {
                    continue
                }
                switch (intent.intent.kind, segment.bucket) {
                case (.focus, .activeUse):
                    focusActive += overlap
                case (.focus, .away):
                    focusAway += overlap
                case (.timedRest, .breakScreenVisible):
                    restPresented += overlap
                case (.timedRest, .activeUse):
                    restActive += overlap
                case (.timedRest, .away):
                    restAway += overlap
                case
                    (.focus, .breakScreenVisible),
                    (.focus, .unknown),
                    (.timedRest, .unknown):
                    break
                }
            }
        }
        return IntentOverlaySummary(
            plannedFocusActiveDuration: focusActive,
            plannedFocusAwayDuration: focusAway,
            plannedRestPresentedDuration: restPresented,
            plannedRestActiveWithoutPresentationDuration: restActive,
            plannedRestAwayOverlapDuration: restAway
        )
    }

    private struct RestOutcome {
        let reason: TerminalReason
        let wasSnoozed: Bool
        let wasExtended: Bool
    }

    private static func restOutcomeSummary(
        state: SessionState,
        instance: WorkdayInstance,
        through boundary: Date,
        observationBoundary: Date
    ) -> RestOutcomeSummary {
        var outcomes: [RestOutcome] = state.completedIntents.compactMap {
            completed in
            guard
                completed.intent.kind == .timedRest,
                completed.intent.source == .manual,
                completed.intent.startedAt >= instance.startAt,
                completed.intent.startedAt < boundary,
                completed.endedAt <= observationBoundary,
                completed.intent.workdayInstanceID == nil
                    || completed.intent.workdayInstanceID == instance.id
            else {
                return nil
            }
            return RestOutcome(
                reason: completed.reason,
                wasSnoozed: false,
                wasExtended:
                    completed.intent.totalExtendedDuration > 0
            )
        }
        outcomes.append(contentsOf:
            state.completedRoutineOccurrences.compactMap { completed in
                guard
                    completed.occurrence.workdayInstanceID == instance.id,
                    completed.occurrence.scheduledStartAt
                        >= instance.startAt,
                    completed.occurrence.scheduledStartAt < boundary,
                    completed.endedAt <= observationBoundary
                else {
                    return nil
                }
                return RestOutcome(
                    reason: completed.reason,
                    wasSnoozed:
                        completed.occurrence.totalSnoozedDuration > 0,
                    wasExtended:
                        completed.occurrence.totalExtendedDuration > 0
                )
            }
        )
        outcomes.append(contentsOf:
            state.completedScheduleOccurrences.compactMap { completed in
                let occurrence = completed.occurrence
                guard
                    occurrence.kind == .rest,
                    occurrence.scheduledStartAt >= instance.startAt,
                    occurrence.scheduledStartAt < boundary,
                    completed.endedAt <= observationBoundary
                else {
                    return nil
                }
                return RestOutcome(
                    reason: completed.reason,
                    wasSnoozed:
                        occurrence.totalSnoozedDuration > 0,
                    wasExtended: state.completedIntents.contains {
                        $0.intent.scheduleOccurrenceID == occurrence.id
                            && $0.intent.totalExtendedDuration > 0
                    }
                )
            }
        )

        return RestOutcomeSummary(
            totalOccurrenceCount: outcomes.count,
            completedCount: outcomes.count {
                $0.reason == .completed
            },
            snoozedCount: outcomes.count(\.wasSnoozed),
            skippedCount: outcomes.count {
                $0.reason == .skipped
            },
            extendedCount: outcomes.count(\.wasExtended),
            awayElapsedCount: outcomes.count {
                $0.reason == .elapsedWhileAway
            }
        )
    }

    private static func overlapDuration(
        startA: Date,
        endA: Date,
        startB: Date,
        endB: Date
    ) -> TimeInterval {
        max(0, min(endA, endB).timeIntervalSince(max(startA, startB)))
    }

}

public enum HistoryCSVExporter {
    public static func render(_ insights: [WorkdayInsight]) -> String {
        let header = [
            "local_date",
            "time_zone",
            "work_window_start",
            "work_window_end",
            "tracked_seconds",
            "active_use_seconds",
            "break_screen_visible_seconds",
            "away_seconds",
            "unknown_seconds",
            "planned_focus_active_seconds",
            "planned_focus_away_seconds",
            "planned_rest_presented_seconds",
            "planned_rest_active_without_presentation_seconds",
            "planned_rest_away_overlap_seconds",
            "breaks_total",
            "breaks_completed",
            "breaks_snoozed",
            "breaks_skipped",
            "breaks_extended",
            "longest_active_seconds",
            "median_focus_seconds",
        ]
        var rows = [header.joined(separator: ",")]
        rows.append(contentsOf: insights.map { insight in
            let instance = insight.workdayInstance
            return [
                escape(insight.localDayKey),
                escape(instance.timeZoneIdentifier),
                escape(timestamp(instance.startAt)),
                escape(timestamp(instance.endAt)),
                seconds(insight.trackedDuration),
                String(insight.roundedDurationSeconds(for: .activeUse)),
                String(insight.roundedDurationSeconds(
                    for: .breakScreenVisible
                )),
                String(insight.roundedDurationSeconds(for: .away)),
                String(insight.roundedDurationSeconds(for: .unknown)),
                seconds(
                    insight.overlays.plannedFocusActiveDuration
                ),
                seconds(
                    insight.overlays.plannedFocusAwayDuration
                ),
                seconds(
                    insight.overlays.plannedRestPresentedDuration
                ),
                seconds(
                    insight.overlays
                        .plannedRestActiveWithoutPresentationDuration
                ),
                seconds(
                    insight.overlays.plannedRestAwayOverlapDuration
                ),
                String(insight.restOutcomes.totalOccurrenceCount),
                String(insight.restOutcomes.completedCount),
                String(insight.restOutcomes.snoozedCount),
                String(insight.restOutcomes.skippedCount),
                String(insight.restOutcomes.extendedCount),
                seconds(insight.longestActiveUseDuration),
                insight.medianFocusIntervalDuration.map(seconds) ?? "",
            ].joined(separator: ",")
        })
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    private static func seconds(_ duration: TimeInterval) -> String {
        String(Int(duration.rounded()))
    }

    private static func timestamp(_ date: Date) -> String {
        date.formatted(timestampStyle)
    }

    private static let timestampStyle = Date.ISO8601FormatStyle()

    private static func escape(_ value: String) -> String {
        guard
            value.contains(",")
                || value.contains("\"")
                || value.contains("\r")
                || value.contains("\n")
        else {
            return value
        }
        let escaped = value.replacingOccurrences(
            of: "\"",
            with: "\"\""
        )
        return "\"" + escaped + "\""
    }
}

private extension Collection {
    func count(
        where predicate: (Element) throws -> Bool
    ) rethrows -> Int {
        try reduce(into: 0) { result, element in
            if try predicate(element) {
                result += 1
            }
        }
    }

    func count(_ keyPath: KeyPath<Element, Bool>) -> Int {
        count { $0[keyPath: keyPath] }
    }
}
