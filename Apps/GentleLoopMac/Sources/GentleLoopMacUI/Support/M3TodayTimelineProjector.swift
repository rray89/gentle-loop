import Foundation

/// Reads native facts only. Raw lifecycle evidence explains the already
/// materialized daily Actual intervals; it is never rendered a second time.
enum M3TodayTimelineProjector {
    static func project(
        snapshot: M3DataSnapshot, day: M3TodayTimelineDay, observedAt now: Date
    ) throws -> M3TodayTimelineProjection {
        guard now.timeIntervalSinceReferenceDate.isFinite else {
            throw M3TodayTimelineError.invalidSnapshot
        }
        try validateActual(snapshot.actualIntervals, now: now)
        let pending: [M3PendingPayload]
        let outcomes: [M3AskFirstOutcomeEvent]
        do {
            let pendingEvents = try M3PendingPayload.all(in: snapshot.actionEvents)
            let outcomeEvents = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
            guard pendingEvents.allSatisfy({ event, value in
                event.occurredAt.timeIntervalSinceReferenceDate.isFinite && event.occurredAt <= now
                    && value.updatedAt <= now
                    && (value.askFirst.map { $0.initialBoundary <= now } ?? true)
            }), outcomeEvents.allSatisfy({ event, value in
                event.occurredAt.timeIntervalSinceReferenceDate.isFinite && event.occurredAt <= now
                    && value.resolvedAt <= now
            }) else { throw M3TodayTimelineError.invalidEvidence }
            pending = pendingEvents.map(\.1)
            outcomes = outcomeEvents.map(\.1)
        } catch { throw M3TodayTimelineError.invalidEvidence }
        let planned = try projectPlans(snapshot.plannedOccurrences, day: day, outcomes: outcomes)
        var completed: [M3TodayTimelineSegment] = []
        var open: M3TodayTimelineOpenInterval?
        var coverage: [(Date, Date)] = []
        var hidden = 0
        for actual in snapshot.actualIntervals {
            let sourceEnd = actual.endedAt ?? now
            guard actual.startedAt < day.end, sourceEnd > day.start
                    || (sourceEnd == day.start && actual.endedAt == nil) else { continue }
            guard let workday = actual.workdaySnapshot else { throw M3TodayTimelineError.missingWorkday }
            // A lifecycle Actual may retain source timestamps outside tracking,
            // but its reporting ownership is the immutable Workday snapshot.
            guard workday.localDayKey == day.dateKey else {
                if [.focus, .rest].contains(actual.kind), sourceEnd > day.start,
                   actual.startedAt < day.end { throw M3TodayTimelineError.inconsistentWorkday }
                continue
            }
            guard workday == day.workday else { throw M3TodayTimelineError.inconsistentWorkday }
            if [.focus, .rest].contains(actual.kind) {
                guard actual.startedAt >= day.start,
                      actual.endedAt == nil || sourceEnd <= day.end else {
                    throw M3TodayTimelineError.inconsistentWorkday
                }
            }
            let start = max(actual.startedAt, workday.startsAt, day.start)
            let limit = min(workday.endsAt, day.end)
            let end = min(sourceEnd, limit)
            let explanation = try explanation(for: actual, snapshot: snapshot, pending: pending, outcomes: outcomes, observedAt: now)
            if end > start { coverage.append((start, end)) }
            if actual.endedAt == nil {
                guard start <= limit else { throw M3TodayTimelineError.invalidSnapshot }
                open = .init(interval: actual, lowerBound: start, upperBound: limit, explanation: explanation)
            } else if end > start {
                if [.focus, .rest].contains(actual.kind), sourceEnd.timeIntervalSince(actual.startedAt) < 5 {
                    hidden += 1
                    continue
                }
                completed.append(.init(
                    id: "actual-\(actual.executionID)", lane: .actual, kind: actual.kind,
                    start: start, end: end, source: .actual(actual), explanation: explanation
                ))
            }
        }
        if let workday = day.workday {
            let elapsedEnd = min(now, workday.endsAt)
            var cursor = workday.startsAt
            for range in coverage.sorted(by: { $0.0 < $1.0 }) {
                guard range.0 <= cursor else { throw M3TodayTimelineError.incompleteCoverage }
                cursor = max(cursor, range.1)
            }
            guard cursor >= elapsedEnd else { throw M3TodayTimelineError.incompleteCoverage }
        }
        return .init(day: day, observedAt: now, planned: planned,
                     completedActual: completed.sorted { $0.start < $1.start },
                     openActual: open, hiddenExecutionCount: hidden)
    }

    private static func validateActual(_ actuals: [M3ActualInterval], now: Date) throws {
        guard Set(actuals.map(\.executionID)).count == actuals.count,
              actuals.filter({ $0.endedAt == nil }).count <= 1 else {
            throw M3TodayTimelineError.invalidSnapshot
        }
        let ordered = actuals.sorted { $0.startedAt < $1.startedAt }
        for value in ordered {
            guard value.startedAt.timeIntervalSinceReferenceDate.isFinite,
                  !value.reasonCode.isEmpty else { throw M3TodayTimelineError.invalidSnapshot }
            if let end = value.endedAt {
                guard end.timeIntervalSinceReferenceDate.isFinite, end > value.startedAt else {
                    throw M3TodayTimelineError.invalidSnapshot
                }
                guard end <= now else { throw M3TodayTimelineError.futureActual }
            }
            guard value.startedAt <= now else { throw M3TodayTimelineError.futureActual }
        }
        for pair in zip(ordered, ordered.dropFirst()) {
            guard let end = pair.0.endedAt, end <= pair.1.startedAt else {
                throw M3TodayTimelineError.invalidSnapshot
            }
        }
    }

    private static func projectPlans(
        _ plans: [M3PlannedOccurrence], day: M3TodayTimelineDay, outcomes: [M3AskFirstOutcomeEvent]
    ) throws -> [M3TodayTimelineSegment] {
        guard Set(plans.map(\.occurrenceID)).count == plans.count else {
            throw M3TodayTimelineError.invalidSnapshot
        }
        // Validate the source's own civil-date ownership before selecting a day;
        // an incorrectly tagged occurrence must not silently disappear.
        for plan in plans {
            guard let sourceDay = try? M3TodayTimelineDay(dateKey: plan.dateKey,
                timeZoneIdentifier: plan.anchorTimeZoneIdentifier, workday: nil),
                  plan.startsAt.timeIntervalSinceReferenceDate.isFinite,
                  plan.endsAt.timeIntervalSinceReferenceDate.isFinite,
                  plan.planRevision >= 0, plan.startsAt < plan.endsAt,
                  plan.startsAt >= sourceDay.start, plan.endsAt <= sourceDay.end else {
                throw M3TodayTimelineError.inconsistentWorkday
            }
        }
        let today = plans.filter { $0.dateKey == day.dateKey }.sorted { $0.startsAt < $1.startsAt }
        for plan in today {
            guard let workday = day.workday,
                  plan.anchorTimeZoneIdentifier == day.timeZoneIdentifier,
                  plan.planRevision >= 0, plan.startsAt >= workday.startsAt,
                  plan.endsAt <= workday.endsAt, plan.startsAt < plan.endsAt else {
                throw M3TodayTimelineError.inconsistentWorkday
            }
        }
        for pair in zip(today, today.dropFirst()) where pair.0.endsAt > pair.1.startsAt {
            throw M3TodayTimelineError.invalidSnapshot
        }
        return today.map { plan in
            let missed = outcomes.contains { $0.occurrenceID == plan.occurrenceID && $0.kind == .missedNoResponse }
            return .init(id: "planned-\(plan.occurrenceID)", lane: .planned,
                         kind: plan.kind == .focus ? .focus : .rest,
                         start: plan.startsAt, end: plan.endsAt, source: .planned(plan),
                         explanation: missed ? "Planned Rest. Missed — no response. The authored schedule is unchanged."
                            : "Authored \(plan.kind.rawValue.capitalized) occurrence. The schedule is unchanged by execution.")
        }
    }

    private static func explanation(
        for actual: M3ActualInterval, snapshot: M3DataSnapshot,
        pending: [M3PendingPayload], outcomes: [M3AskFirstOutcomeEvent], observedAt now: Date
    ) throws -> String {
        let recoveryText = try recoveryExplanation(for: actual)
        var text: String
        switch actual.kind {
        case .focus: text = "Recorded Focus execution."
        case .rest: text = "Recorded Rest execution, including On-screen or Off-screen Rest."
        case .idle: text = "Tracked time with no Focus or Rest execution."
        case .away: text = "Away from the active macOS session."
        case .unavailable:
            text = recoveryText ?? "Recorded as Unavailable. No supported recovery cause is available."
        case .unknown:
            text = recoveryText
                ?? "What happened during this interval could not be established. No supported recovery cause is available."
        }
        if actual.kind == .away, actual.reasonCode.hasPrefix("away.") {
            let linked = snapshot.lifecycleIntervals
            guard let data = actual.evidencePayload,
                  let evidence = try? JSONDecoder().decode(M3AwayActualEvidence.self, from: data),
                  evidence.signalAt.timeIntervalSinceReferenceDate.isFinite,
                  !evidence.activeReasons.isEmpty,
                  Set(evidence.activeReasons).count == evidence.activeReasons.count,
                  let lifecycle = linked.first(where: { $0.intervalID == evidence.lifecycleIntervalID }),
                  linked.filter({ $0.intervalID == evidence.lifecycleIntervalID }).count == 1,
                  lifecycle.kind == .away,
                  lifecycle.startedAt.timeIntervalSinceReferenceDate.isFinite,
                  lifecycle.startedAt <= actual.startedAt,
                  evidence.signalAt >= lifecycle.startedAt,
                  evidence.signalAt <= (actual.endedAt ?? now),
                  lifecycle.endedAt.map({ end in
                      end.timeIntervalSinceReferenceDate.isFinite && end > lifecycle.startedAt
                          && end <= now && actual.endedAt.map { end >= $0 } == true
                  }) ?? true else {
                throw M3TodayTimelineError.invalidEvidence
            }
            let reasons = evidence.activeReasons.map { reason in
                switch reason {
                case .locked: "screen locked"
                case .machineSleeping: "Mac asleep"
                case .displaySleeping: "display asleep"
                case .switchedAwayFromThisSession: "user session inactive"
                }
            }.sorted()
            text += " Recorded signal: \(reasons.joined(separator: ", "))."
        }
        let related = pending.filter { $0.askFirst?.continuingFocusExecutionID == actual.executionID }
        if !related.isEmpty {
            text += " Focus continued while a planned Rest awaited a response."
            if related.contains(where: { $0.status == .interruptedByAway }) {
                text += " The pending Rest was interrupted by Away; no missed response is inferred."
            }
        }
        if outcomes.contains(where: { $0.continuingFocusExecutionID == actual.executionID && $0.kind == .missedNoResponse }) {
            text += " A planned Rest was recorded as Missed — no response."
        }
        return text
    }

    private static func recoveryExplanation(for actual: M3ActualInterval) throws -> String? {
        let expectedKind: M3ActualKind
        switch actual.reasonCode {
        case "a17.lifecycle.unavailable": expectedKind = .unavailable
        case "a17.lifecycle.unknown": expectedKind = .unknown
        default: return nil
        }
        guard actual.kind == expectedKind, actual.endedAt != nil, let bytes = actual.evidencePayload,
              let evidence = try? JSONDecoder().decode(RecoverySegmentEvidence.self, from: bytes),
              evidence.version == 1,
              evidence.classification.actualKind == expectedKind,
              evidence.reason.classification == evidence.classification else {
            throw M3TodayTimelineError.invalidEvidence
        }
        return evidence.reason.explanation
    }

    /// Read-only mirror of the persisted A17RecoverySegmentEvidence v1 wire
    /// shape. The native producer is Debug-only; this reader also builds in
    /// Release and neither imports nor recreates recovery execution behavior.
    private struct RecoverySegmentEvidence: Decodable {
        let version: Int
        let checkpointID: UUID
        let classification: RecoveryClassification
        let reason: RecoveryReason
    }

    // These intentionally use synthesized enum Codable object shapes, matching
    // the native wire contract rather than introducing raw-string enum values.
    private enum RecoveryClassification: Decodable, Equatable {
        case unavailable
        case unknown

        var actualKind: M3ActualKind {
            switch self {
            case .unavailable: .unavailable
            case .unknown: .unknown
            }
        }
    }

    /// Only these native assessments can produce bounded recovery segments.
    /// The native planner rejects incoherent markers and checkpoint/time
    /// failures, so they cannot prove a materialized recovery segment.
    private enum RecoveryReason: Decodable {
        case cleanExit
        case logout
        case knownShutdown
        case processReopenedWithoutCleanMarker
        case missingMarker
        case malformedMarker

        var classification: RecoveryClassification {
            switch self {
            case .cleanExit, .logout, .knownShutdown: .unavailable
            case .processReopenedWithoutCleanMarker, .missingMarker, .malformedMarker: .unknown
            }
        }

        var explanation: String {
            switch self {
            case .cleanExit:
                "The executor was unavailable after a recorded clean app exit."
            case .logout:
                "The executor was unavailable after a recorded logout."
            case .knownShutdown:
                "The executor was unavailable after a recorded system shutdown."
            case .processReopenedWithoutCleanMarker:
                "The process reopened without a clean exit marker. What happened during this interval could not be established."
            case .missingMarker:
                "The lifecycle marker was missing. What happened during this interval could not be established."
            case .malformedMarker:
                "The lifecycle marker could not be read. What happened during this interval could not be established."
            }
        }
    }
}
