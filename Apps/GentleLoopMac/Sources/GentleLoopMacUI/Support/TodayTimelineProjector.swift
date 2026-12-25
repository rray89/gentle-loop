import Foundation

import GentleLoopCore

enum TodayTimelineProjector {
    static func project(
        seed: TodayTimeline,
        sessionState: SessionState,
        at reading: ClockReading,
        scheduleRules: [ScheduleRule] = [],
        timeZone: TimeZone = .current,
        scheduledDay: M3ScheduledHistoryDay? = nil,
        plan: PanelPlanOutlook? = nil
    ) throws -> TodayTimeline {
        // Today was run by scheduled breaks: its runs' records are preferred
        // over the planner's own, and its axis is their recorded workday.
        let scheduled = scheduledDay.flatMap { $0.hasRecords ? $0 : nil }
        let seed = scheduled.flatMap { day -> TodayTimeline? in
            guard let start = day.workdayStart, let end = day.workdayEnd else { return nil }
            return try? TodayTimelineSeedFactory.empty(
                axisStart: start, axisEnd: end, at: reading.wallTime
            )
        } ?? seed
        let boundary = min(
            max(reading.wallTime, seed.axisStart),
            seed.axisEnd
        )
        // The time scheduled breaks recorded, whatever it recorded there.
        let covered = scheduled.map {
            scheduledCoverage($0, axisStart: seed.axisStart, through: boundary)
        } ?? []
        var segments = removing(covered, from: observedSegments(
            from: seed,
            sessionState: sessionState,
            through: boundary
        )) + covered
        var plannedSegments = scheduledSegments(
            from: seed,
            after: boundary
        )
        if
            let pending = sessionState.pendingRoutineRest,
            let segment = pendingRoutineRestSegment(
                pending,
                boundary: boundary,
                axisEnd: seed.axisEnd
            )
        {
            plannedSegments.append(segment)
        }
        plannedSegments.append(contentsOf: scheduleSegments(
            in: sessionState,
            rules: scheduleRules,
            timeZone: timeZone,
            boundary: boundary,
            axisEnd: seed.axisEnd
        ))
        // Last, so the day's saved plan is what shows where they overlap.
        plannedSegments.append(contentsOf: planSegments(
            plan,
            after: boundary,
            axisEnd: seed.axisEnd
        ))
        segments.append(
            contentsOf:
                overlayingLaterClockEraIntervals(plannedSegments)
        )
        segments.append(contentsOf: removing(covered, from: elapsedIntentSegments(
            in: sessionState,
            axisStart: seed.axisStart,
            boundary: boundary,
            reading: reading
        )))
        if let scheduled {
            segments.append(contentsOf: scheduledIntentSegments(
                scheduled, axisStart: seed.axisStart, through: boundary
            ))
        }

        return try TodayTimeline(
            axisStart: seed.axisStart,
            axisEnd: seed.axisEnd,
            observationBoundary: boundary,
            observedCoverage: .complete,
            segments: segments.sorted(by: segmentOrder)
        )
    }

    private static func observedSegments(
        from seed: TodayTimeline,
        sessionState: SessionState,
        through boundary: Date
    ) -> [TimelineSegment] {
        let overlappingInsights = HistoryAggregator.summarize(
            sessionState,
            through: boundary
        ).filter {
                $0.workdayInstance.startAt < seed.axisEnd
                    && $0.workdayInstance.endAt > seed.axisStart
        }
        let overlappingIDs = Set(
            overlappingInsights.map(\.workdayInstance.id)
        )
        if sessionState.presenceTransitions.contains(where: {
            overlappingIDs.contains($0.workdayInstanceID)
        })
        {
            let recordedSegments = overlappingInsights
                .flatMap(\.baseSegments)
                .compactMap { segment -> TimelineSegment? in
                let start = max(segment.startAt, seed.axisStart)
                let end = min(segment.endAt, boundary)
                guard start < end else {
                    return nil
                }
                return TimelineSegment(
                    id: "presence-\(segment.id)",
                    lane: .observed,
                    category: timelineCategory(segment.bucket),
                    start: start,
                    end: end,
                    disposition: .elapsed
                )
            }
            .sorted(by: segmentOrder)

            var historySegments: [TimelineSegment] = []
            var coveredUntil = seed.axisStart
            var gapIndex = 0
            for segment in recordedSegments {
                if segment.start > coveredUntil {
                    historySegments.append(TimelineSegment(
                        id: "presence-unknown-gap-\(gapIndex)",
                        lane: .observed,
                        category: .unknown,
                        start: coveredUntil,
                        end: segment.start,
                        disposition: .elapsed
                    ))
                    gapIndex += 1
                }
                let clippedStart = max(segment.start, coveredUntil)
                if clippedStart < segment.end {
                    historySegments.append(TimelineSegment(
                        id: segment.id,
                        lane: segment.lane,
                        category: segment.category,
                        start: clippedStart,
                        end: segment.end,
                        disposition: segment.disposition
                    ))
                    coveredUntil = segment.end
                }
            }
            if coveredUntil < boundary {
                historySegments.append(TimelineSegment(
                    id: "presence-unknown-gap-\(gapIndex)",
                    lane: .observed,
                    category: .unknown,
                    start: coveredUntil,
                    end: boundary,
                    disposition: .elapsed
                ))
            }
            return historySegments
        }

        var result = seed.segments(in: .observed).compactMap { segment in
            clippedSegment(
                segment,
                lowerBound: seed.axisStart,
                upperBound: boundary
            )
        }
        .sorted(by: segmentOrder)

        let coveredUntil = result.last?.end ?? seed.axisStart
        if coveredUntil < boundary {
            if
                let last = result.last,
                last.category == .unknown,
                last.disposition == .elapsed
            {
                result.removeLast()
                result.append(TimelineSegment(
                    id: last.id,
                    lane: .observed,
                    category: .unknown,
                    start: last.start,
                    end: boundary,
                    disposition: .elapsed
                ))
            } else {
                result.append(TimelineSegment(
                    id: "observed-unknown-\(coveredUntil.timeIntervalSince1970)",
                    lane: .observed,
                    category: .unknown,
                    start: coveredUntil,
                    end: boundary,
                    disposition: .elapsed
                ))
            }
        }
        return result
    }

    private static func timelineCategory(
        _ bucket: PresenceBucket
    ) -> TimelineCategory {
        switch bucket {
        case .activeUse:
            .activeUse
        case .breakScreenVisible:
            .breakScreenVisible
        case .away:
            .away
        case .unknown:
            .unknown
        }
    }

    private static func scheduledSegments(
        from seed: TodayTimeline,
        after boundary: Date
    ) -> [TimelineSegment] {
        seed.segments(in: .planned).compactMap { segment in
            guard segment.disposition == .scheduled else {
                return nil
            }
            return clippedSegment(
                segment,
                lowerBound: boundary,
                upperBound: seed.axisEnd
            )
        }
    }

    /// The saved plan's blocks from the boundary on, the rest of the block
    /// in progress included. Elapsed time shows what ran, not the plan.
    private static func planSegments(
        _ plan: PanelPlanOutlook?,
        after boundary: Date,
        axisEnd: Date
    ) -> [TimelineSegment] {
        guard let plan else { return [] }
        var blocks = plan.upcoming
        if case let .inBlock(current) = plan.moment {
            blocks.insert(current, at: 0)
        }
        return blocks.enumerated().compactMap { index, block in
            let start = max(block.startsAt, boundary)
            let end = min(block.endsAt, axisEnd)
            guard start < end else { return nil }
            return TimelineSegment(
                id: "plan-\(index)-\(Int(block.startsAt.timeIntervalSince1970))",
                lane: .planned,
                category: block.kind == .focus ? .plannedFocus : .plannedRest,
                start: start,
                end: end,
                disposition: .scheduled
            )
        }
    }

    /// The elapsed time scheduled breaks recorded, as Observed time. Its
    /// records say whether the Mac was Away, not whether it was in active
    /// use or showed the break screen, so the rest of that time is Unknown.
    private static func scheduledCoverage(
        _ day: M3ScheduledHistoryDay,
        axisStart: Date,
        through boundary: Date
    ) -> [TimelineSegment] {
        day.intervals.enumerated().compactMap { index, interval in
            let start = max(interval.start, axisStart)
            let end = min(interval.end, boundary)
            guard start < end else { return nil }
            return TimelineSegment(
                id: "scheduled-observed-\(interval.executionID.uuidString.lowercased())-\(index)",
                lane: .observed, category: interval.kind == .away ? .away : .unknown,
                start: start, end: end, disposition: .elapsed
            )
        }
    }

    /// The Focus and Rest scheduled breaks ran, as elapsed intent.
    private static func scheduledIntentSegments(
        _ day: M3ScheduledHistoryDay,
        axisStart: Date,
        through boundary: Date
    ) -> [TimelineSegment] {
        day.intervals.enumerated().compactMap { index, interval in
            let category: TimelineCategory
            switch interval.kind {
            case .focus: category = .plannedFocus
            case .rest: category = .plannedRest
            case .idle, .away, .unavailable, .unknown: return nil
            }
            let start = max(interval.start, axisStart)
            let end = min(interval.end, boundary)
            guard start < end else { return nil }
            return TimelineSegment(
                id: "scheduled-\(interval.executionID.uuidString.lowercased())-\(index)",
                lane: .planned, category: category,
                start: start, end: end, disposition: .elapsed
            )
        }
    }

    /// The planner's own segments outside the time scheduled breaks
    /// recorded: where both recorded the same time, scheduled breaks' record
    /// is the one shown.
    private static func removing(
        _ covered: [TimelineSegment],
        from segments: [TimelineSegment]
    ) -> [TimelineSegment] {
        covered.reduce(segments) { remaining, cover in
            remaining.flatMap { subtract(cover, from: $0) }
        }
    }

    private static func elapsedIntentSegments(
        in state: SessionState,
        axisStart: Date,
        boundary: Date,
        reading: ClockReading
    ) -> [TimelineSegment] {
        var intervals = state.completedIntents.compactMap { completed in
            intentSegment(
                completed.intent,
                end: completed.endedAt,
                axisStart: axisStart,
                boundary: boundary
            )
        }
        if
            let activeIntent = state.activeIntent,
            let remaining = activeIntent.authoritativeRemainingDuration(
                at: reading
            ),
            activeIntent.startedAt < boundary
        {
            let elapsed = activeIntent.clockAnchor.plannedDuration
                - remaining
            let projectedEnd = activeIntent.startedAt.addingTimeInterval(
                elapsed
            )
            if let segment = intentSegment(
                activeIntent,
                end: min(projectedEnd, boundary),
                axisStart: axisStart,
                boundary: boundary
            ) {
                intervals.append(segment)
            }
        }
        return overlayingLaterClockEraIntervals(intervals)
    }

    /// Wall-clock rollback can make two monotonic clock eras occupy the same
    /// displayed wall interval. Preserve every unambiguous portion of earlier
    /// history while letting the later reducer-ordered interval own only the
    /// overlap, so the one-dimensional Planned lane remains valid.
    private static func overlayingLaterClockEraIntervals(
        _ chronologicalSegments: [TimelineSegment]
    ) -> [TimelineSegment] {
        var resolved: [TimelineSegment] = []
        for later in chronologicalSegments {
            resolved = resolved.flatMap { earlier in
                subtract(later, from: earlier)
            }
            resolved.append(later)
        }
        return resolved.sorted(by: segmentOrder)
    }

    private static func subtract(
        _ later: TimelineSegment,
        from earlier: TimelineSegment
    ) -> [TimelineSegment] {
        guard
            later.start < earlier.end,
            later.end > earlier.start
        else {
            return [earlier]
        }

        var fragments: [TimelineSegment] = []
        if earlier.start < later.start {
            fragments.append(TimelineSegment(
                id: "\(earlier.id)-before-\(later.id)",
                lane: earlier.lane,
                category: earlier.category,
                start: earlier.start,
                end: later.start,
                disposition: earlier.disposition
            ))
        }
        if earlier.end > later.end {
            fragments.append(TimelineSegment(
                id: "\(earlier.id)-after-\(later.id)",
                lane: earlier.lane,
                category: earlier.category,
                start: later.end,
                end: earlier.end,
                disposition: earlier.disposition
            ))
        }
        return fragments
    }

    private static func intentSegment(
        _ intent: Intent,
        end: Date,
        axisStart: Date,
        boundary: Date
    ) -> TimelineSegment? {
        let category: TimelineCategory
        switch intent.kind {
        case .focus:
            category = .plannedFocus
        case .timedRest:
            category = .plannedRest
        }
        let start = max(intent.startedAt, axisStart)
        let clippedEnd = min(end, boundary)
        guard start < clippedEnd else {
            return nil
        }
        return TimelineSegment(
            id: "intent-\(intent.id.uuidString.lowercased())",
            lane: .planned,
            category: category,
            start: start,
            end: clippedEnd,
            disposition: .elapsed
        )
    }

    private static func pendingRoutineRestSegment(
        _ occurrence: RoutineRestOccurrence,
        boundary: Date,
        axisEnd: Date
    ) -> TimelineSegment? {
        let start = max(occurrence.scheduledStartAt, boundary)
        let end = min(
            occurrence.scheduledStartAt.addingTimeInterval(
                occurrence.plannedDuration
            ),
            axisEnd
        )
        guard start < end else {
            return nil
        }
        return TimelineSegment(
            id: "routine-rest-\(occurrence.id.uuidString.lowercased())",
            lane: .planned,
            category: .plannedRest,
            start: start,
            end: end,
            disposition: .scheduled
        )
    }

    private static func scheduleSegments(
        in state: SessionState,
        rules: [ScheduleRule],
        timeZone: TimeZone,
        boundary: Date,
        axisEnd: Date
    ) -> [TimelineSegment] {
        var materializedSlots = Set(
            state.completedScheduleOccurrences.map {
                $0.occurrence.id.logicalSlot
            }
        )
        if let pending = state.pendingScheduleOccurrence?.occurrence {
            materializedSlots.insert(pending.id.logicalSlot)
        }
        if let active = state.activeScheduleOccurrence {
            materializedSlots.insert(active.id.logicalSlot)
        }
        var occurrencesByID = Dictionary(
            ScheduleRecurrenceResolver.upcomingOccurrences(
                after: boundary,
                through: axisEnd,
                rules: rules,
                timeZone: timeZone
            )
            .filter {
                !materializedSlots.contains($0.id.logicalSlot)
            }
            .map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        if
            let pending = state.pendingScheduleOccurrence?.occurrence,
            pending.scheduledEndAt > boundary,
            pending.scheduledStartAt < axisEnd
        {
            occurrencesByID[pending.id] = pending
        }
        if
            let active = state.activeScheduleOccurrence,
            active.scheduledEndAt > boundary,
            active.scheduledStartAt < axisEnd
        {
            occurrencesByID[active.id] = active
        }

        return occurrencesByID.values
            .sorted {
                if $0.scheduledStartAt != $1.scheduledStartAt {
                    return $0.scheduledStartAt < $1.scheduledStartAt
                }
                return scheduleSegmentID($0) < scheduleSegmentID($1)
            }
            .compactMap { occurrence in
                let start = max(
                    occurrence.scheduledStartAt,
                    boundary
                )
                let end = min(occurrence.scheduledEndAt, axisEnd)
                guard start < end else {
                    return nil
                }
                return TimelineSegment(
                    id: scheduleSegmentID(occurrence),
                    lane: .planned,
                    category: occurrence.kind == .focus
                        ? .plannedFocus
                        : .plannedRest,
                    start: start,
                    end: end,
                    disposition: .scheduled
                )
            }
    }

    private static func scheduleSegmentID(
        _ occurrence: ScheduleOccurrence
    ) -> String {
        let id = occurrence.id
        return [
            "schedule",
            id.ruleID.uuidString.lowercased(),
            String(id.ruleRevision),
            id.logicalLocalDate,
        ].joined(separator: "-")
    }

    private static func clippedSegment(
        _ segment: TimelineSegment,
        lowerBound: Date,
        upperBound: Date
    ) -> TimelineSegment? {
        let start = max(segment.start, lowerBound)
        let end = min(segment.end, upperBound)
        guard start < end else {
            return nil
        }
        return TimelineSegment(
            id: segment.id,
            lane: segment.lane,
            category: segment.category,
            start: start,
            end: end,
            disposition: segment.disposition
        )
    }

    private static func segmentOrder(
        _ lhs: TimelineSegment,
        _ rhs: TimelineSegment
    ) -> Bool {
        if lhs.start != rhs.start {
            return lhs.start < rhs.start
        }
        return lhs.id < rhs.id
    }
}
