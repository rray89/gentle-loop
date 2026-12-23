import Foundation
import Testing

@testable import GentleLoopCore

@Suite("History insights")
struct HistoryInsightsTests {
    @Test("Base buckets exactly partition the tracked workday")
    func baseBucketsPartitionTrackedDuration() throws {
        let fixture = Fixture()
        let state = fixture.state(
            transitions: [
                fixture.transition(at: 9 * 60, bucket: .activeUse),
                fixture.transition(at: 10 * 60, bucket: .breakScreenVisible),
                fixture.transition(at: 10 * 60 + 15, bucket: .activeUse),
                fixture.transition(at: 11 * 60, bucket: .away),
                fixture.transition(at: 11 * 60 + 30, bucket: .unknown),
                fixture.transition(at: 12 * 60, bucket: .activeUse),
            ],
            completedIntents: [
                fixture.completedIntent(
                    kind: .focus,
                    source: .manual,
                    startMinute: 9 * 60,
                    endMinute: 10 * 60
                ),
                fixture.completedIntent(
                    kind: .timedRest,
                    source: .manual,
                    startMinute: 10 * 60,
                    endMinute: 10 * 60 + 30
                ),
            ]
        )

        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: fixture.date(minute: 13 * 60)
            ).first
        )

        #expect(insight.trackedDuration == 4 * 60 * 60)
        #expect(insight.activeUseDuration == 2 * 60 * 60 + 45 * 60)
        #expect(insight.breakScreenVisibleDuration == 15 * 60)
        #expect(insight.awayDuration == 30 * 60)
        #expect(insight.unknownDuration == 30 * 60)
        #expect(insight.partitionDifference == 0)
        #expect(insight.longestActiveUseDuration == 60 * 60)

        #expect(insight.overlays.plannedFocusActiveDuration == 60 * 60)
        #expect(insight.overlays.plannedFocusAwayDuration == 0)
        #expect(insight.overlays.plannedRestPresentedDuration == 15 * 60)
        #expect(
            insight.overlays.plannedRestActiveWithoutPresentationDuration
                == 15 * 60
        )
        #expect(insight.overlays.plannedRestAwayOverlapDuration == 0)
    }

    @Test("Unobserved gaps remain Unknown and transitions are clipped")
    func gapsRemainUnknown() throws {
        let fixture = Fixture()
        let state = fixture.state(transitions: [
            fixture.transition(at: 8 * 60, bucket: .activeUse),
            fixture.transition(at: 9 * 60 + 30, bucket: .activeUse),
            fixture.transition(at: 10 * 60, bucket: .away),
            fixture.transition(at: 18 * 60, bucket: .activeUse),
        ])

        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: fixture.date(minute: 11 * 60)
            ).first
        )

        #expect(insight.unknownDuration == 30 * 60)
        #expect(insight.activeUseDuration == 30 * 60)
        #expect(insight.awayDuration == 60 * 60)
        #expect(insight.partitionDifference == 0)
        #expect(
            insight.baseSegments.map(\.bucket)
                == [.unknown, .activeUse, .away]
        )
    }

    @Test("Rounded base buckets still exactly partition tracked seconds")
    func roundedBucketsPreservePartition() throws {
        let fixture = Fixture()
        let state = fixture.state(transitions: [
            PresenceTransition(
                id: UUID(),
                workdayInstanceID: fixture.instance.id,
                at: fixture.instance.startAt,
                bucket: .activeUse
            ),
            PresenceTransition(
                id: UUID(),
                workdayInstanceID: fixture.instance.id,
                at: fixture.instance.startAt.addingTimeInterval(0.49),
                bucket: .breakScreenVisible
            ),
            PresenceTransition(
                id: UUID(),
                workdayInstanceID: fixture.instance.id,
                at: fixture.instance.startAt.addingTimeInterval(0.98),
                bucket: .away
            ),
            PresenceTransition(
                id: UUID(),
                workdayInstanceID: fixture.instance.id,
                at: fixture.instance.startAt.addingTimeInterval(1.47),
                bucket: .unknown
            ),
        ])
        let boundary = fixture.instance.startAt.addingTimeInterval(1.96)
        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: boundary
            ).first
        )
        let roundedTotal = PresenceBucket.allCases.reduce(0) {
            $0 + insight.roundedDurationSeconds(for: $1)
        }

        #expect(roundedTotal == Int(insight.trackedDuration.rounded()))
        #expect(roundedTotal == 2)
    }

    @Test("Rest outcome counts avoid duplicate intent and occurrence rows")
    func restOutcomeCountsAvoidDuplicates() throws {
        let fixture = Fixture()
        let routine = fixture.routineOccurrence(
            id: UUID(),
            startMinute: 10 * 60,
            snoozed: 5 * 60,
            extended: 5 * 60
        )
        let schedule = fixture.scheduleOccurrence(
            ruleID: UUID(),
            startMinute: 12 * 60,
            kind: .rest
        )
        let routineIntent = fixture.completedIntent(
            kind: .timedRest,
            source: .routine,
            startMinute: 10 * 60,
            endMinute: 10 * 60 + 15,
            routineOccurrenceID: routine.id,
            totalExtendedDuration: 5 * 60
        )
        let manual = fixture.completedIntent(
            kind: .timedRest,
            source: .manual,
            startMinute: 11 * 60,
            endMinute: 11 * 60 + 10,
            totalExtendedDuration: 1 * 60
        )
        var state = fixture.state(
            transitions: [
                fixture.transition(at: 9 * 60, bucket: .activeUse),
            ],
            completedIntents: [routineIntent, manual]
        )
        state.completedRoutineOccurrences = [
            CompletedRoutineOccurrence(
                occurrence: routine,
                endedAt: fixture.date(minute: 10 * 60 + 15),
                reason: .completed
            ),
        ]
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: schedule.recordingSnooze(5 * 60),
                endedAt: fixture.date(minute: 12 * 60),
                reason: .skipped
            ),
        ]
        state.lastScheduleEvaluationAt = fixture.date(minute: 12 * 60)

        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: fixture.instance.endAt
            ).first
        )

        #expect(insight.restOutcomes.completedCount == 2)
        #expect(insight.restOutcomes.skippedCount == 1)
        #expect(insight.restOutcomes.snoozedCount == 2)
        #expect(insight.restOutcomes.extendedCount == 2)
        #expect(insight.restOutcomes.totalOccurrenceCount == 3)
    }

    @Test("Overnight insights retain the work-window starting date")
    func overnightBelongsToStartingDate() throws {
        let fixture = Fixture(
            localDayKey: "2026-07-28",
            startMinute: 22 * 60,
            endMinute: 30 * 60
        )
        let state = fixture.state(transitions: [
            fixture.transition(at: 22 * 60, bucket: .activeUse),
        ])

        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: fixture.instance.endAt
            ).first
        )

        #expect(insight.localDayKey == "2026-07-28")
        #expect(insight.trackedDuration == 8 * 60 * 60)
    }

    @Test("CSV is stable, local-history only, and RFC 4180 escaped")
    func csvIsStableAndPrivacySafe() throws {
        let fixture = Fixture(localDayKey: "2026-07-28, overnight")
        let state = fixture.state(transitions: [
            fixture.transition(at: 9 * 60, bucket: .activeUse),
            fixture.transition(at: 10 * 60, bucket: .away),
        ])
        let insights = HistoryAggregator.summarize(
            state,
            through: fixture.date(minute: 11 * 60)
        )

        let csv = HistoryCSVExporter.render(insights)
        let lines = csv.split(
            separator: "\r\n",
            omittingEmptySubsequences: true
        )

        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix("local_date,time_zone,"))
        #expect(lines[1].contains("\"2026-07-28, overnight\""))
        #expect(lines[1].contains(",3600,0,3600,0,"))
        #expect(!csv.localizedCaseInsensitiveContains("weather"))
        #expect(!csv.localizedCaseInsensitiveContains("location"))
        #expect(!csv.localizedCaseInsensitiveContains("ambient"))
        #expect(csv.hasSuffix("\r\n"))
    }

    @Test("Recording replaces a same-instant boundary and ignores repeats")
    func transitionRecorderCanonicalizesBoundaries() throws {
        let fixture = Fixture()
        var state = fixture.state()

        try PresenceHistoryRecorder.record(
            .away,
            for: fixture.instance.id,
            at: fixture.date(minute: 10 * 60),
            id: UUID(),
            in: &state
        )
        try PresenceHistoryRecorder.record(
            .activeUse,
            for: fixture.instance.id,
            at: fixture.date(minute: 10 * 60),
            id: UUID(),
            in: &state
        )
        try PresenceHistoryRecorder.record(
            .activeUse,
            for: fixture.instance.id,
            at: fixture.date(minute: 10 * 60 + 5),
            id: UUID(),
            in: &state
        )

        #expect(state.presenceTransitions.count == 1)
        #expect(state.presenceTransitions[0].bucket == .activeUse)
        #expect(state.presenceTransitions[0].at == fixture.date(
            minute: 10 * 60
        ))
    }

    @Test("Idle backfill rewrites provisional presentation time as Away")
    func idleBackfillReclassifiesProvisionalPresentation() throws {
        let fixture = Fixture()
        var state = fixture.state(
            transitions: [
                fixture.transition(at: 9 * 60, bucket: .activeUse),
                fixture.transition(
                    at: 10 * 60 + 2,
                    bucket: .breakScreenVisible
                ),
            ],
            completedIntents: [
                fixture.completedIntent(
                    kind: .timedRest,
                    source: .manual,
                    startMinute: 10 * 60 + 2,
                    endMinute: 10 * 60 + 10
                ),
            ]
        )

        try PresenceHistoryRecorder.backfill(
            .away,
            for: fixture.instance.id,
            from: fixture.date(minute: 10 * 60),
            through: fixture.date(minute: 10 * 60 + 5),
            id: UUID(),
            in: &state
        )

        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: fixture.date(minute: 10 * 60 + 10)
            ).first
        )
        #expect(
            state.presenceTransitions.map(\.bucket)
                == [.activeUse, .away]
        )
        #expect(insight.activeUseDuration == 60 * 60)
        #expect(insight.breakScreenVisibleDuration == 0)
        #expect(insight.awayDuration == 10 * 60)
        #expect(
            insight.overlays.plannedRestAwayOverlapDuration
                == 8 * 60
        )
        #expect(
            insight.overlays.plannedRestPresentedDuration == 0
        )
    }

    @Test("A scheduled rest crossing work-window end has one outcome")
    func scheduledRestCrossingWorkdayEndKeepsOutcome() throws {
        let fixture = Fixture()
        let occurrence = fixture.scheduleOccurrence(
            ruleID: UUID(),
            startMinute: 16 * 60 + 55,
            kind: .rest
        )
        var state = fixture.state(transitions: [
            fixture.transition(at: 9 * 60, bucket: .activeUse),
        ])
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: occurrence,
                endedAt: fixture.date(minute: 17 * 60 + 5),
                reason: .completed
            ),
        ]
        state.lastScheduleEvaluationAt = fixture.date(
            minute: 17 * 60 + 5
        )

        let insight = try #require(
            HistoryAggregator.summarize(
                state,
                through: fixture.date(minute: 17 * 60 + 10)
            ).first
        )

        #expect(insight.restOutcomes.totalOccurrenceCount == 1)
        #expect(insight.restOutcomes.completedCount == 1)
    }
}

private struct Fixture {
    let scopeID = UUID()
    let ruleID = UUID()
    let workdayID = UUID()
    let logicalWorkdayID = UUID()
    let referenceMidnight: Date
    let instance: WorkdayInstance

    init(
        localDayKey: String = "2026-07-29",
        startMinute: Int = 9 * 60,
        endMinute: Int = 17 * 60
    ) {
        referenceMidnight = Date(timeIntervalSince1970: 1_753_776_000)
        let start = Self.date(
            referenceMidnight: referenceMidnight,
            minute: startMinute
        )
        var end = Self.date(
            referenceMidnight: referenceMidnight,
            minute: endMinute % (24 * 60)
        )
        if endMinute >= 24 * 60 || end <= start {
            end = end.addingTimeInterval(24 * 60 * 60)
        }
        instance = WorkdayInstance(
            id: workdayID,
            logicalWorkdayID: logicalWorkdayID,
            ruleID: ruleID,
            ruleRevision: 2,
            lineageSegment: 0,
            localDayKey: localDayKey,
            startAt: start,
            endAt: end,
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
    }

    func date(minute: Int) -> Date {
        Self.date(
            referenceMidnight: referenceMidnight,
            minute: minute
        )
    }

    func transition(
        at minute: Int,
        bucket: PresenceBucket
    ) -> PresenceTransition {
        PresenceTransition(
            id: UUID(),
            workdayInstanceID: workdayID,
            at: date(minute: minute),
            bucket: bucket
        )
    }

    func state(
        transitions: [PresenceTransition] = [],
        completedIntents: [CompletedIntent] = []
    ) -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: completedIntents,
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: logicalWorkdayID,
            workdayInstances: [instance],
            currentWorkdayInstanceID: workdayID,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            completedScheduleOccurrences: [],
            lastScheduleEvaluationAt: nil,
            presenceTransitions: transitions,
            commandResultsByID: [:]
        )
    }

    func completedIntent(
        kind: IntentKind,
        source: IntentSource,
        startMinute: Int,
        endMinute: Int,
        routineOccurrenceID: UUID? = nil,
        totalExtendedDuration: TimeInterval = 0
    ) -> CompletedIntent {
        let start = date(minute: startMinute)
        let end = date(minute: endMinute)
        let intent = Intent(
            id: UUID(),
            kind: kind,
            source: source,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: start,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: start.timeIntervalSince(referenceMidnight)
                ),
                plannedDuration: end.timeIntervalSince(start)
            ),
            workdayInstanceID: workdayID,
            routineOccurrenceID: routineOccurrenceID,
            totalExtendedDuration: totalExtendedDuration
        )
        return CompletedIntent(
            intent: intent,
            endedAt: end,
            reason: .completed
        )
    }

    func routineOccurrence(
        id: UUID,
        startMinute: Int,
        snoozed: TimeInterval,
        extended: TimeInterval
    ) -> RoutineRestOccurrence {
        let start = date(minute: startMinute)
        return RoutineRestOccurrence(
            id: id,
            revision: 1,
            workdayInstanceID: workdayID,
            logicalWorkdayID: logicalWorkdayID,
            cadenceSequence: 1,
            kind: .short,
            plannedDuration: 10 * 60,
            scheduledStartAt: start,
            latestStartAt: start.addingTimeInterval(30 * 60),
            totalSnoozedDuration: snoozed,
            totalExtendedDuration: extended
        )
    }

    func scheduleOccurrence(
        ruleID: UUID,
        startMinute: Int,
        kind: ScheduleKind
    ) -> ScheduleOccurrence {
        let start = date(minute: startMinute)
        return ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: ruleID,
                ruleRevision: 1,
                logicalLocalDate: instance.localDayKey
            ),
            kind: kind,
            startPolicy: .notify,
            scheduledStartAt: start,
            scheduledEndAt: start.addingTimeInterval(10 * 60),
            graceEndsAt: start.addingTimeInterval(5 * 60),
            timeZoneIdentifier: instance.timeZoneIdentifier,
            utcOffsetAtStart: instance.utcOffsetAtStart
        )
    }

    private static func date(
        referenceMidnight: Date,
        minute: Int
    ) -> Date {
        referenceMidnight.addingTimeInterval(
            TimeInterval(minute * 60)
        )
    }
}
