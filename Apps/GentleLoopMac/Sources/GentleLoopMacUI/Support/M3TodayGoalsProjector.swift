import Foundation

/// Pure accounting over native records. Lifecycle journals and decision events
/// explain Actual; they never add a second duration. Date subtraction supports
/// reliable recorded instants/DST, not B06's unimplemented clock-jump evidence.
enum M3TodayGoalsProjector {
    static func project(
        snapshot: M3DataSnapshot, day: M3TodayTimelineDay, observedAt now: Date
    ) throws -> M3TodayGoalsProjection {
        guard finite(now) else { throw M3TodayGoalsError.invalidSnapshot }
        let plans = try validatePlans(snapshot.plannedOccurrences, day: day)
        let actuals = try validateActual(snapshot.actualIntervals, day: day, now: now)
        if let runtime = snapshot.runtime {
            guard runtime.sessionRevision >= 0,
                  runtime.activeExecutionID == snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.executionID else {
                throw M3TodayGoalsError.invalidSnapshot
            }
        }
        try validateCoverage(actuals, day: day, now: now)
        var reasons = try decisionReasons(snapshot: snapshot, day: day, now: now)
        var focus: TimeInterval = 0, rest: TimeInterval = 0, away: TimeInterval = 0
        var excluded: [UUID] = []
        for value in actuals where value.end > value.start {
            let actual = value.source
            let seconds = value.end.timeIntervalSince(value.start)
            let lifecycleIDs = try validateLifecycle(actual, snapshot: snapshot, now: now)
            if [.focus, .rest].contains(actual.kind),
               value.sourceEnd.timeIntervalSince(actual.startedAt) < 5 {
                excluded.append(actual.executionID)
                reasons.append(reason(.excludedShortExecution, actual: actual,
                    text: "A recorded \(actual.kind.rawValue.capitalized) execution shorter than 5 seconds is excluded from goals; its audit is retained."))
                continue
            }
            switch actual.kind {
            case .focus: focus += seconds
            case .rest: rest += seconds
            case .away:
                away += seconds
                reasons.append(reason(.awayCredit, actual: actual, evidenceIDs: lifecycleIDs,
                    text: "Recorded Away time contributes to the Rest goal and is shown separately from Guided Rest."))
            case .unavailable:
                reasons.append(reason(.unavailable, actual: actual, evidenceIDs: lifecycleIDs,
                    text: "Recorded Unavailable time contributes to neither goal; the planned durations remain unchanged."))
            case .unknown:
                reasons.append(reason(.unknown, actual: actual, evidenceIDs: lifecycleIDs,
                    text: "Recorded Unknown time contributes to neither goal. Its cause is not established; the planned durations remain unchanged."))
            case .idle: break
            }
            if actual.plannedOccurrenceID == nil, [.focus, .rest].contains(actual.kind) {
                reasons.append(reason(actual.kind == .focus ? .temporaryFocus : .temporaryRest,
                    actual: actual, text: "Unbound \(actual.kind == .focus ? "Focus" : "Guided Rest") contributes to the actual total without adding planned time."))
            }
        }
        return .init(day: day, observedAt: now,
            plannedFocusSeconds: plans.filter { $0.kind == .focus }.reduce(0) { $0 + $1.endsAt.timeIntervalSince($1.startsAt) },
            plannedRestSeconds: plans.filter { $0.kind == .rest }.reduce(0) { $0 + $1.endsAt.timeIntervalSince($1.startsAt) },
            actualFocusSeconds: focus, guidedRestSeconds: rest, awaySeconds: away,
            excludedExecutionIDs: excluded.sorted { $0.uuidString < $1.uuidString },
            summaryReasons: reasons.sorted { $0.id < $1.id })
    }

    private struct Actual {
        let source: M3ActualInterval
        let sourceEnd: Date
        let start: Date
        let end: Date
    }

    private static func finite(_ date: Date) -> Bool { date.timeIntervalSinceReferenceDate.isFinite }

    private static func validatePlans(_ plans: [M3PlannedOccurrence], day: M3TodayTimelineDay) throws -> [M3PlannedOccurrence] {
        guard Set(plans.map(\.occurrenceID)).count == plans.count else { throw M3TodayGoalsError.invalidSnapshot }
        for plan in plans {
            guard finite(plan.startsAt), finite(plan.endsAt), plan.planRevision >= 0,
                  let owner = try? M3TodayTimelineDay(dateKey: plan.dateKey,
                    timeZoneIdentifier: plan.anchorTimeZoneIdentifier, workday: nil),
                  plan.startsAt < plan.endsAt, plan.startsAt >= owner.start, plan.endsAt <= owner.end else {
                throw M3TodayGoalsError.inconsistentWorkday
            }
        }
        let selected = plans.filter { $0.dateKey == day.dateKey }.sorted { $0.startsAt < $1.startsAt }
        for plan in selected {
            guard let workday = day.workday, plan.anchorTimeZoneIdentifier == day.timeZoneIdentifier,
                  plan.startsAt >= workday.startsAt, plan.endsAt <= workday.endsAt else {
                throw M3TodayGoalsError.inconsistentWorkday
            }
        }
        for pair in zip(selected, selected.dropFirst()) where pair.0.endsAt > pair.1.startsAt {
            throw M3TodayGoalsError.invalidSnapshot
        }
        return selected
    }

    private static func validateActual(_ records: [M3ActualInterval], day: M3TodayTimelineDay, now: Date) throws -> [Actual] {
        guard Set(records.map(\.executionID)).count == records.count,
              records.filter({ $0.endedAt == nil }).count <= 1 else { throw M3TodayGoalsError.invalidSnapshot }
        var all: [Actual] = []
        var workdays: [String: M3WorkdaySnapshot] = [:]
        for value in records {
            guard finite(value.startedAt), !value.reasonCode.isEmpty,
                  value.endedAt.map({ finite($0) && $0 > value.startedAt }) ?? true else {
                throw M3TodayGoalsError.invalidSnapshot
            }
            let end = value.endedAt ?? now
            guard value.startedAt <= now, end <= now else { throw M3TodayGoalsError.futureActual }
            guard let workday = value.workdaySnapshot else { throw M3TodayGoalsError.missingWorkday }
            guard finite(workday.startsAt), finite(workday.endsAt),
                  let owner = try? M3TodayTimelineDay(dateKey: workday.localDayKey,
                    timeZoneIdentifier: workday.timeZoneIdentifier, workday: workday) else {
                throw M3TodayGoalsError.inconsistentWorkday
            }
            let key = workday.localDayKey
            guard workdays[key].map({ $0 == workday }) ?? true else { throw M3TodayGoalsError.inconsistentWorkday }
            workdays[key] = workday
            if key == day.dateKey, workday != day.workday { throw M3TodayGoalsError.inconsistentWorkday }
            if [.focus, .rest, .idle].contains(value.kind) {
                guard value.startedAt >= owner.start,
                      value.endedAt == nil || end <= owner.end else { throw M3TodayGoalsError.inconsistentWorkday }
                if value.endedAt == nil, now > min(workday.endsAt, owner.end) {
                    throw M3TodayGoalsError.unresolvedBoundary
                }
            }
            // Daily lifecycle rows may retain overlapping raw overnight bounds.
            // Their immutable Workday intersections must still be disjoint.
            let start = max(value.startedAt, workday.startsAt, owner.start)
            let clippedEnd = min(end, workday.endsAt, owner.end)
            all.append(.init(source: value, sourceEnd: end, start: start, end: clippedEnd))
        }
        let positive = all.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        for pair in zip(positive, positive.dropFirst()) where pair.0.end > pair.1.start {
            throw M3TodayGoalsError.invalidSnapshot
        }
        return all.filter { $0.source.workdaySnapshot?.localDayKey == day.dateKey }
    }

    private static func validateCoverage(_ values: [Actual], day: M3TodayTimelineDay, now: Date) throws {
        guard let workday = day.workday else { return }
        let end = min(now, workday.endsAt)
        var cursor = workday.startsAt
        for value in values.filter({ $0.end > $0.start }).sorted(by: { $0.start < $1.start }) {
            guard value.start <= cursor else { throw M3TodayGoalsError.incompleteCoverage }
            cursor = value.end
        }
        guard cursor >= end else { throw M3TodayGoalsError.incompleteCoverage }
    }

    private static func validateLifecycle(_ actual: M3ActualInterval, snapshot: M3DataSnapshot, now: Date) throws -> [UUID] {
        if actual.reasonCode.hasPrefix("away.") {
            guard actual.kind == .away, let data = actual.evidencePayload,
                  let value = try? JSONDecoder().decode(M3AwayActualEvidence.self, from: data),
                  finite(value.signalAt), !value.activeReasons.isEmpty,
                  Set(value.activeReasons).count == value.activeReasons.count else { throw M3TodayGoalsError.invalidEvidence }
            let linked = snapshot.lifecycleIntervals.filter { $0.intervalID == value.lifecycleIntervalID }
            guard linked.count == 1, let life = linked.first, life.kind == .away,
                  finite(life.startedAt), life.startedAt <= actual.startedAt,
                  value.signalAt >= life.startedAt, value.signalAt <= (actual.endedAt ?? now),
                  life.endedAt.map({ lifeEnd in finite(lifeEnd) && lifeEnd > life.startedAt && lifeEnd <= now
                    && actual.endedAt.map { $0 <= lifeEnd } == true }) ?? true else {
                throw M3TodayGoalsError.invalidEvidence
            }
            return [life.intervalID]
        }
        if actual.reasonCode.hasPrefix("a17.lifecycle.") {
            // Persisted evidence stays readable in every build configuration;
            // the private DTOs below do not expose A17 producers or Lab hooks.
            guard let data = actual.evidencePayload,
                  let value = try? JSONDecoder().decode(RecoverySegmentEvidence.self, from: data),
                  value.version == 1, value.reason.classification == value.classification,
                  actual.kind == (value.classification == .unknown ? .unknown : .unavailable),
                  actual.reasonCode == (value.classification == .unknown ? "a17.lifecycle.unknown" : "a17.lifecycle.unavailable") else {
                throw M3TodayGoalsError.invalidEvidence
            }
            let linked = snapshot.lifecycleIntervals.filter {
                $0.evidencePayload == data && $0.startedAt == actual.startedAt && $0.endedAt == actual.endedAt
                    && $0.kind == (value.classification == .unknown ? .unknown : .unavailable)
                    && $0.reasonCode == actual.reasonCode
            }
            guard linked.count == 1,
                  snapshot.actionEvents.contains(where: { event in
                    guard event.eventID == value.checkpointID, event.kind == "a17.lifecycle.checkpoint.v1",
                          let payload = event.payload,
                          let checkpoint = try? JSONDecoder().decode(RecoveryCheckpoint.self, from: payload) else { return false }
                    return checkpoint.id == value.checkpointID && checkpoint.isUsable()
                        && checkpoint.at <= actual.startedAt && event.occurredAt == checkpoint.at
                        && event.idempotencyKey == event.eventID
                        && checkpoint.historicalDays.contains { historical in
                            historical.workday == actual.workdaySnapshot
                                && actual.startedAt >= historical.workday.startsAt
                                && actual.endedAt.map { $0 <= historical.workday.endsAt } == true
                        }
                  }) else { throw M3TodayGoalsError.invalidEvidence }
            return [value.checkpointID, linked[0].intervalID]
        }
        return []
    }

    /// Read-only mirrors of the persisted A17 v1 wire shapes. Keep checkpoint
    /// validity aligned with A17LastValidCheckpoint.isUsable and the native
    /// historical-day validator without depending on their Debug-only producer.
    private struct RecoverySegmentEvidence: Decodable {
        let version: Int
        let checkpointID: UUID
        let classification: RecoveryClassification
        let reason: RecoveryReason
    }

    // Native non-raw enums encode as objects such as {"unknown": {}}.
    private enum RecoveryClassification: Decodable, Equatable {
        case unavailable, unknown
    }

    /// Only these six assessments can pass A17 supportsBoundedGap. Unsupported
    /// causes (including incoherentMarker) fail decoding instead of proving a gap.
    private enum RecoveryReason: Decodable {
        case cleanExit, logout, knownShutdown
        case processReopenedWithoutCleanMarker, missingMarker, malformedMarker

        var classification: RecoveryClassification {
            switch self {
            case .cleanExit, .logout, .knownShutdown: .unavailable
            case .processReopenedWithoutCleanMarker, .missingMarker, .malformedMarker: .unknown
            }
        }
    }

    private struct RecoveryHistoricalDay: Decodable {
        let id: UUID
        let workday: M3WorkdaySnapshot
        let plannedOccurrences: [M3PlannedOccurrence]
    }

    private struct RecoveryCheckpoint: Decodable {
        let version: Int
        let id: UUID
        let sessionID: UUID
        let storeRevision: Int
        let at: Date
        let openExecutionID: UUID?
        let openKind: M3ActualKind?
        let workdaySnapshotIDs: [UUID]
        let historicalDays: [RecoveryHistoricalDay]

        func isUsable() -> Bool {
            guard version == 1, storeRevision >= 0, finite(at),
                  (openExecutionID == nil) == (openKind == nil),
                  Set(workdaySnapshotIDs).count == workdaySnapshotIDs.count,
                  workdaySnapshotIDs == historicalDays.map(\.id) else { return false }
            let days = historicalDays.sorted { $0.workday.startsAt < $1.workday.startsAt }
            for day in days {
                let workday = day.workday
                guard finite(workday.startsAt), finite(workday.endsAt),
                      workday.startsAt < workday.endsAt, workday.ruleRevision >= 0,
                      !workday.localDayKey.isEmpty, !workday.timeZoneIdentifier.isEmpty else { return false }
                let occurrences = day.plannedOccurrences.sorted { $0.startsAt < $1.startsAt }
                guard occurrences.allSatisfy({ occurrence in
                    occurrence.dateKey == workday.localDayKey && occurrence.planRevision >= 0
                        && finite(occurrence.startsAt) && finite(occurrence.endsAt)
                        && workday.startsAt <= occurrence.startsAt && occurrence.startsAt < occurrence.endsAt
                        && occurrence.endsAt <= workday.endsAt
                        && occurrence.anchorTimeZoneIdentifier == workday.timeZoneIdentifier
                }) else { return false }
                for pair in zip(occurrences, occurrences.dropFirst()) where pair.0.endsAt > pair.1.startsAt {
                    return false
                }
            }
            for pair in zip(days, days.dropFirst()) where pair.0.workday.endsAt > pair.1.workday.startsAt {
                return false
            }
            return true
        }
    }

    private static func reason(_ kind: M3TodayGoalsSummaryReason.Kind, actual: M3ActualInterval,
                               evidenceIDs: [UUID] = [], text: String) -> M3TodayGoalsSummaryReason {
        .init(id: "\(kind.rawValue)-\(actual.executionID)", kind: kind, explanation: text,
              occurrenceID: actual.plannedOccurrenceID, executionID: actual.executionID,
              evidenceIDs: evidenceIDs)
    }

    private static func decisionReasons(snapshot: M3DataSnapshot, day: M3TodayTimelineDay, now: Date) throws -> [M3TodayGoalsSummaryReason] {
        let events = snapshot.actionEvents
        guard Set(events.map(\.eventID)).count == events.count,
              events.allSatisfy({ finite($0.occurredAt) && $0.occurredAt <= now }) else {
            throw M3TodayGoalsError.invalidEvidence
        }
        let pending: [(M3ActionEvent, M3PendingPayload)]
        let outcomes: [(M3ActionEvent, M3AskFirstOutcomeEvent)]
        let protected: [(M3ActionEvent, M3ProtectedRestState)]
        let protectedOutcomes: [(M3ActionEvent, M3ProtectedRestOutcomeEvent)]
        let winners: [UUID: M3ScheduledRestResolution.Winner]
        do {
            pending = try M3PendingPayload.all(in: events)
            outcomes = try M3AskFirstOutcomeEvent.all(in: events)
            protected = try M3ProtectedRestState.all(in: events)
            protectedOutcomes = try M3ProtectedRestOutcomeEvent.all(in: events)
            winners = try M3ScheduledRestResolution.winners(in: events)
        } catch { throw M3TodayGoalsError.invalidEvidence }
        guard Set(pending.map { $0.1.revision }).count == pending.count,
              Set(protected.map { $0.1.revision }).count == protected.count else {
            throw M3TodayGoalsError.invalidEvidence
        }
        let plans = Dictionary(uniqueKeysWithValues: snapshot.plannedOccurrences.map { ($0.occurrenceID, $0) })
        let actuals = Dictionary(uniqueKeysWithValues: snapshot.actualIntervals.map { ($0.executionID, $0) })
        var result: [M3TodayGoalsSummaryReason] = []

        // Select the newest revision per generation, preserving earlier offers
        // and their outcomes. Revisions are not independent causal events.
        let generations = Dictionary(grouping: pending, by: { $0.1.generationID })
        for (_, records) in generations {
            let ordered = records.sorted { $0.1.revision < $1.1.revision }
            guard let first = ordered.first?.1, let latest = ordered.last?.1 else { continue }
            for (event, value) in ordered {
                guard event.idempotencyKey == event.eventID, event.occurredAt == value.updatedAt,
                      value.updatedAt <= now, value.createdAt == first.createdAt,
                      value.occurrenceID == first.occurrenceID else { throw M3TodayGoalsError.invalidEvidence }
                if let details = value.askFirst {
                    guard details.initialBoundary <= now, value.createdAt == details.initialBoundary,
                          details.finalRetryAt.map({ $0 <= value.updatedAt }) ?? true,
                          let workday = try pendingWorkday(value, plans: plans, actuals: actuals, day: day),
                          details.occurrenceStartsAt >= workday.startsAt,
                          details.occurrenceEndsAt <= workday.endsAt else { throw M3TodayGoalsError.invalidEvidence }
                    if let original = first.askFirst {
                        guard details.targetKind == original.targetKind,
                              details.planRevision == original.planRevision,
                              details.occurrenceStartsAt == original.occurrenceStartsAt,
                              details.occurrenceEndsAt == original.occurrenceEndsAt,
                              details.initialBoundary == original.initialBoundary,
                              details.continuingFocusExecutionID == original.continuingFocusExecutionID else {
                            throw M3TodayGoalsError.invalidEvidence
                        }
                    }
                    if let plan = plans[value.occurrenceID] {
                        guard plan.kind == details.targetKind, plan.planRevision == details.planRevision,
                              plan.startsAt == details.occurrenceStartsAt, plan.endsAt == details.occurrenceEndsAt,
                              plan.dateKey == workday.localDayKey,
                              plan.anchorTimeZoneIdentifier == workday.timeZoneIdentifier else { throw M3TodayGoalsError.invalidEvidence }
                    }
                }
            }
            for pair in zip(ordered, ordered.dropFirst()) {
                guard pair.0.1.updatedAt <= pair.1.1.updatedAt,
                      pair.0.1.status == .awaitingDecision || pair.0.1.status == pair.1.1.status else {
                    throw M3TodayGoalsError.invalidEvidence
                }
            }
            let workday = try pendingWorkday(latest, plans: plans, actuals: actuals, day: day)
            guard workday?.localDayKey == day.dateKey else { continue }
            guard workday == day.workday else { throw M3TodayGoalsError.invalidEvidence }
            let focusID = latest.askFirst?.continuingFocusExecutionID
            let ids = ordered.map { $0.0.eventID }
            if let focusID {
                let end = actuals[focusID]?.endedAt ?? now
                if end > (latest.askFirst?.initialBoundary ?? latest.createdAt) {
                    result.append(.init(id: "pending-\(latest.generationID)", kind: .pendingFocus,
                        explanation: "The recorded state remained Focus while this planned Rest awaited a response; the 5-second execution threshold still applies.",
                        occurrenceID: latest.occurrenceID, executionID: focusID, evidenceIDs: ids))
                }
            }
            if latest.status == .interruptedByAway {
                guard let away = snapshot.actualIntervals.first(where: {
                    $0.kind == .away && $0.workdaySnapshot == workday && $0.startedAt == latest.updatedAt
                }), !outcomes.contains(where: { $0.1.generationID == latest.generationID }) else {
                    throw M3TodayGoalsError.invalidEvidence
                }
                _ = try validateLifecycle(away, snapshot: snapshot, now: now)
                result.append(.init(id: "interrupted-\(latest.generationID)", kind: .awayInterruption,
                    explanation: "Away interrupted this pending Rest. No missed response is inferred; Away supplies its own Rest credit.",
                    occurrenceID: latest.occurrenceID, executionID: focusID ?? away.executionID, evidenceIDs: ids))
            }
        }

        for (event, value) in outcomes {
            guard event.idempotencyKey == event.eventID, event.occurredAt >= value.resolvedAt,
                  value.resolvedAt <= now else { throw M3TodayGoalsError.invalidEvidence }
            let records = generations[value.generationID] ?? []
            let pendingValue = records.max(by: { $0.1.revision < $1.1.revision })?.1
            if let pendingValue {
                guard pendingValue.occurrenceID == value.occurrenceID,
                      pendingValue.status != .interruptedByAway,
                      pendingValue.askFirst?.initialBoundary == value.initialBoundary,
                      pendingValue.askFirst?.continuingFocusExecutionID == value.continuingFocusExecutionID else {
                    throw M3TodayGoalsError.invalidEvidence
                }
            }
            if value.kind != .missedNoResponse {
                guard let pendingValue, pendingValue.status == .closed,
                      let details = pendingValue.askFirst else { throw M3TodayGoalsError.invalidEvidence }
                switch value.kind {
                case .started, .skipped:
                    guard value.resolvedAt < details.occurrenceEndsAt else { throw M3TodayGoalsError.invalidEvidence }
                case .expiredNoResponse:
                    guard value.resolvedAt == details.occurrenceEndsAt else { throw M3TodayGoalsError.invalidEvidence }
                case .missedNoResponse: break
                }
            }
            let linkedFocus = value.continuingFocusExecutionID.flatMap { actuals[$0] }
            if let focusID = value.continuingFocusExecutionID {
                guard let linkedFocus, linkedFocus.executionID == focusID, linkedFocus.kind == .focus,
                      linkedFocus.startedAt <= value.initialBoundary,
                      (linkedFocus.endedAt ?? now) >= value.resolvedAt else { throw M3TodayGoalsError.invalidEvidence }
            }
            let plan = plans[value.occurrenceID]
            let pendingOwner = try pendingValue.flatMap { try pendingWorkday($0, plans: plans, actuals: actuals, day: day) }
            let workday = linkedFocus?.workdaySnapshot ?? pendingOwner
                ?? (plan?.dateKey == day.dateKey ? day.workday : nil)
            guard plan != nil || pendingValue != nil else { throw M3TodayGoalsError.invalidEvidence }
            if value.kind == .started {
                let target = pendingValue?.askFirst?.targetKind
                guard snapshot.actualIntervals.contains(where: {
                    $0.plannedOccurrenceID == value.occurrenceID && $0.startedAt == value.resolvedAt
                        && $0.workdaySnapshot == workday
                        && $0.kind == (target == .focus ? .focus : .rest)
                }), linkedFocus.map({ $0.endedAt == value.resolvedAt }) ?? true else {
                    throw M3TodayGoalsError.invalidEvidence
                }
            }
            if let plan {
                guard plan.startsAt <= value.initialBoundary, value.initialBoundary < plan.endsAt,
                      workday.map({ $0.localDayKey == plan.dateKey && $0.timeZoneIdentifier == plan.anchorTimeZoneIdentifier }) ?? true else {
                    throw M3TodayGoalsError.invalidEvidence
                }
                if value.kind == .missedNoResponse {
                    guard plan.kind == .rest, linkedFocus != nil, value.resolvedAt >= plan.endsAt else {
                        throw M3TodayGoalsError.invalidEvidence
                    }
                }
            }
            guard workday?.localDayKey == day.dateKey else { continue }
            guard workday == day.workday else { throw M3TodayGoalsError.invalidEvidence }
            let kind: M3TodayGoalsSummaryReason.Kind
            let text: String
            switch value.kind {
            case .started: continue
            case .skipped:
                kind = .skipped
                text = "This planned occurrence was explicitly skipped. Its planned duration remains in the goal."
            case .missedNoResponse:
                kind = .missedNoResponse
                text = "This planned Rest was recorded as missed with no response. The Rest plan remains unchanged; continued Focus remains subject to the 5-second execution threshold."
            case .expiredNoResponse:
                kind = .expiredNoResponse
                text = "This planned offer expired with no response. The planned duration remains unchanged; no execution is inferred."
            }
            result.append(.init(id: "outcome-\(value.generationID)", kind: kind, explanation: text,
                occurrenceID: value.occurrenceID, executionID: value.continuingFocusExecutionID,
                evidenceIDs: [event.eventID]))
        }

        let protectedGroups = Dictionary(grouping: protected, by: { $0.1.generationID })
        for (_, records) in protectedGroups {
            let ordered = records.sorted { $0.1.revision < $1.1.revision }
            guard let first = ordered.first?.1, let latest = ordered.last?.1 else { continue }
            switch latest.phase {
            case .delayed, .suppressionLocked, .interruptedByAway:
                guard winners[latest.generationID] == nil else { throw M3TodayGoalsError.invalidEvidence }
            case .releasedToAsk:
                if case .protected? = winners[latest.generationID] { throw M3TodayGoalsError.invalidEvidence }
            case .resolved:
                guard case .protected? = winners[latest.generationID] else { throw M3TodayGoalsError.invalidEvidence }
            }
            for (_, value) in ordered {
                try validateProtectedOrigin(occurrenceID: value.occurrenceID, planRevision: value.planRevision,
                    start: value.occurrenceStartsAt, end: value.occurrenceEndsAt, workday: value.workday,
                    originID: value.originExecutionID, originKind: value.originKind, at: value.firstDelayedAt,
                    plans: plans, actuals: actuals, now: now)
                guard value.updatedAt <= now,
                      (actuals[value.originExecutionID]?.endedAt ?? now) >= value.updatedAt,
                      value.firstDelayedAt >= value.occurrenceStartsAt,
                      value.firstDelayedAt < value.occurrenceEndsAt,
                      value.occurrenceID == first.occurrenceID, value.workday == first.workday,
                      value.originExecutionID == first.originExecutionID, value.originKind == first.originKind,
                      value.firstDelayedAt == first.firstDelayedAt,
                      value.occurrenceStartsAt == first.occurrenceStartsAt, value.occurrenceEndsAt == first.occurrenceEndsAt,
                      value.planRevision == first.planRevision else { throw M3TodayGoalsError.invalidEvidence }
            }
            for pair in zip(ordered, ordered.dropFirst()) where pair.0.1.updatedAt > pair.1.1.updatedAt {
                throw M3TodayGoalsError.invalidEvidence
            }
            guard latest.workday.localDayKey == day.dateKey else { continue }
            guard latest.workday == day.workday else { throw M3TodayGoalsError.invalidEvidence }
            result.append(.init(id: "protected-\(latest.generationID)",
                kind: latest.originKind == .focus ? .protectedFocus : .protectedIdle,
                explanation: latest.originKind == .focus
                    ? "A configured Protected App delayed Rest while recorded Focus continued. Only the recorded Focus contributes to the Focus total."
                    : "A configured Protected App delayed Rest from Idle. That Idle time contributes to neither goal.",
                occurrenceID: latest.occurrenceID, executionID: latest.originExecutionID,
                evidenceIDs: ordered.map { $0.0.eventID }))
        }
        for (event, value) in protectedOutcomes {
            guard value.resolvedAt <= now,
                  let records = protectedGroups[value.generationID],
                  let state = records.max(by: { $0.1.revision < $1.1.revision })?.1,
                  state.phase == .resolved, state.updatedAt == value.resolvedAt,
                  state.occurrenceID == value.occurrenceID,
                  state.workday == value.workday, state.originExecutionID == value.originExecutionID,
                  state.originKind == value.originKind, state.planRevision == value.planRevision,
                  state.occurrenceStartsAt == value.occurrenceStartsAt,
                  state.occurrenceEndsAt == value.occurrenceEndsAt else { throw M3TodayGoalsError.invalidEvidence }
            if value.kind == .started {
                guard let id = value.startedExecutionID, let rest = actuals[id], rest.kind == .rest,
                      rest.plannedOccurrenceID == value.occurrenceID, rest.workdaySnapshot == value.workday,
                      rest.startedAt == value.resolvedAt else { throw M3TodayGoalsError.invalidEvidence }
            }
            guard value.workday.localDayKey == day.dateKey, value.kind == .suppressedByProtectedApp else { continue }
            result.append(.init(id: "suppressed-\(value.generationID)", kind: .protectedSuppression,
                explanation: "This Rest was suppressed by a configured Protected App. Its planned duration remains in the Rest goal.",
                occurrenceID: value.occurrenceID, executionID: value.originExecutionID, evidenceIDs: [event.eventID]))
        }
        return result
    }

    private static func pendingWorkday(_ value: M3PendingPayload, plans: [UUID: M3PlannedOccurrence],
        actuals: [UUID: M3ActualInterval], day: M3TodayTimelineDay) throws -> M3WorkdaySnapshot? {
        if let id = value.askFirst?.continuingFocusExecutionID {
            guard let focus = actuals[id], focus.kind == .focus,
                  let boundary = value.askFirst?.initialBoundary,
                  focus.startedAt <= boundary, (focus.endedAt ?? .distantFuture) >= boundary else {
                throw M3TodayGoalsError.invalidEvidence
            }
            return focus.workdaySnapshot
        }
        if let plan = plans[value.occurrenceID] {
            if plan.dateKey == day.dateKey { return day.workday }
            return actuals.values.first { $0.workdaySnapshot?.localDayKey == plan.dateKey }?.workdaySnapshot
        }
        return nil
    }

    private static func validateProtectedOrigin(occurrenceID: UUID, planRevision: Int,
        start: Date, end: Date, workday: M3WorkdaySnapshot, originID: UUID, originKind: M3ActualKind,
        at: Date, plans: [UUID: M3PlannedOccurrence], actuals: [UUID: M3ActualInterval], now: Date) throws {
        guard let origin = actuals[originID], origin.kind == originKind, origin.workdaySnapshot == workday,
              origin.startedAt <= at, (origin.endedAt ?? now) >= at,
              (try? M3TodayTimelineDay(dateKey: workday.localDayKey,
                timeZoneIdentifier: workday.timeZoneIdentifier, workday: workday)) != nil else {
            throw M3TodayGoalsError.invalidEvidence
        }
        if let plan = plans[occurrenceID] {
            guard plan.kind == .rest, plan.planRevision == planRevision,
                  plan.startsAt == start, plan.endsAt == end,
                  plan.dateKey == workday.localDayKey, plan.anchorTimeZoneIdentifier == workday.timeZoneIdentifier else {
                throw M3TodayGoalsError.invalidEvidence
            }
        }
    }
}
