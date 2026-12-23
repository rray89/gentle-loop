#if DEBUG
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("M3-A17 lifecycle evidence planning")
struct A17LifecycleRecoveryTests {
    @Test("clean exit, logout and known shutdown classify as Unavailable")
    func supportedCleanEvidenceIsUnavailable() throws {
        let now = instant(11)
        let checkpoint = checkpoint(at: instant(8))

        for (state, expectedReason) in [
            (A17LifecycleMarker.State.cleanExit, A17EvidenceReason.cleanExit),
            (.logout, .logout),
            (.knownShutdown, .knownShutdown),
        ] {
            let marker = try markerBytes(state: state, at: instant(9))
            let assessment = A17LifecycleEvidenceClassifier.classify(
                markerBytes: marker,
                checkpoint: checkpoint,
                now: now
            )

            #expect(assessment.classification == .unavailable)
            #expect(assessment.reason == expectedReason)
            #expect(assessment.boundedGap == A17BoundedGap(
                classification: .unavailable,
                startAt: instant(9),
                endAt: now
            ))
            #expect(assessment.markerBytesToPreserve == marker)
        }
    }

    @Test("a clean marker from a different checkpoint session is unproved Unknown")
    func mismatchedMarkerSessionDoesNotClaimCleanExit() throws {
        let now = instant(11)
        let checkpoint = checkpoint(
            at: instant(8),
            historicalDays: [],
            sessionID: id(102)
        )
        let marker = try markerBytes(
            state: .cleanExit,
            at: instant(9),
            sessionID: id(103)
        )

        let assessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: marker,
            checkpoint: checkpoint,
            now: now
        )

        #expect(assessment.classification == .unknown)
        #expect(assessment.reason == .incoherentMarker)
        #expect(assessment.boundedGap == A17BoundedGap(
            classification: .unknown,
            startAt: instant(8),
            endAt: now
        ))
        #expect(assessment.markerBytesToPreserve == marker)
    }

    @Test("running marker on reopen classifies only the checkpoint-bounded gap as Unknown")
    func runningMarkerUsesCheckpointBoundary() throws {
        let marker = try markerBytes(state: .running, at: instant(8.5))
        let assessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: marker,
            checkpoint: checkpoint(at: instant(8)),
            now: instant(11)
        )

        #expect(assessment.classification == .unknown)
        #expect(assessment.reason == .processReopenedWithoutCleanMarker)
        #expect(assessment.boundedGap == A17BoundedGap(
            classification: .unknown,
            startAt: instant(8),
            endAt: instant(11)
        ))
        #expect(assessment.markerBytesToPreserve == marker)
    }

    @Test("missing and malformed evidence preserve bytes and use Unknown only with a usable checkpoint")
    func missingAndMalformedEvidenceStayBounded() throws {
        let malformed = Data([0x7b, 0x00, 0x7d])
        let usable = checkpoint(at: instant(8))

        for bytes in [Data?](arrayLiteral: nil, malformed) {
            let assessment = A17LifecycleEvidenceClassifier.classify(
                markerBytes: bytes,
                checkpoint: usable,
                now: instant(11)
            )
            #expect(assessment.classification == .unknown)
            #expect(assessment.boundedGap?.startAt == instant(8))
            #expect(assessment.boundedGap?.endAt == instant(11))
            #expect(assessment.markerBytesToPreserve == bytes)
        }
        let malformedAssessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: malformed,
            checkpoint: usable,
            now: instant(11)
        )
        #expect(malformedAssessment.reason == .malformedMarker)
        #expect(malformedAssessment.markerBytesToPreserve == malformed)
    }

    @Test("missing or unusable checkpoint never invents an interruption duration")
    func unboundedEvidenceHasNoInterval() throws {
        let malformed = Data([0x01, 0x02, 0x03])
        let firstDay = historicalDay(id: 94, start: 8, end: 12, occurrences: [])
        let secondDay = historicalDay(id: 95, start: 11, end: 15, occurrences: [])
        let missingCheckpoint = A17LifecycleEvidenceClassifier.classify(
            markerBytes: malformed,
            checkpoint: nil,
            now: instant(11)
        )
        let unusableCheckpoint = A17LifecycleEvidenceClassifier.classify(
            markerBytes: nil,
            checkpoint: checkpoint(at: instant(12)),
            now: instant(11)
        )
        let invalidCheckpoint = A17LifecycleEvidenceClassifier.classify(
            markerBytes: malformed,
            checkpoint: checkpoint(
                at: instant(8),
                historicalDays: [firstDay.historical, secondDay.historical]
            ),
            now: instant(11)
        )

        #expect(missingCheckpoint.classification == .unavailable)
        #expect(missingCheckpoint.reason == .missingCheckpoint)
        #expect(missingCheckpoint.boundedGap == nil)
        #expect(missingCheckpoint.markerBytesToPreserve == malformed)
        #expect(unusableCheckpoint.classification == .unavailable)
        #expect(unusableCheckpoint.boundedGap == nil)
        #expect(invalidCheckpoint.classification == .unavailable)
        #expect(invalidCheckpoint.reason == .invalidCheckpoint)
        #expect(invalidCheckpoint.boundedGap == nil)
    }

    @Test("missing checkpoint omits historical duration but still syncs at relaunch time")
    func missingCheckpointStillSelectsCurrentTarget() throws {
        let day = historicalDay(
            id: 98,
            start: 8,
            end: 18,
            occurrences: [(.focus, 9, 10, 99)]
        )
        let now = instant(9.5)
        let assessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: nil,
            checkpoint: nil,
            now: now
        )

        let plan = try A17RecoveryPlanner.makePlan(
            assessment: assessment,
            checkpoint: nil,
            now: now,
            currentSchedule: day.current,
            lifecycleIntervals: []
        )

        #expect(assessment.reason == .missingCheckpoint)
        #expect(assessment.boundedGap == nil)
        #expect(plan.gapSegments.isEmpty)
        #expect(plan.currentTarget == .focus(
            occurrenceID: id(99),
            workday: day.workday
        ))
    }

    @Test("clean marker without a checkpoint remains Unavailable without a made-up range")
    func cleanMarkerWithoutCheckpointHasNoRange() throws {
        let marker = try markerBytes(state: .cleanExit, at: instant(9))
        let assessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: marker,
            checkpoint: nil,
            now: instant(11)
        )

        #expect(assessment.classification == .unavailable)
        #expect(assessment.reason == .cleanExit)
        #expect(assessment.boundedGap == nil)
        #expect(assessment.markerBytesToPreserve == marker)
    }

    @Test("non-finite relaunch time fails closed without a range")
    func nonFiniteRelaunchTimeHasNoRange() {
        let assessment = A17LifecycleEvidenceClassifier.classify(
            markerBytes: nil,
            checkpoint: checkpoint(at: instant(8)),
            now: Date(timeIntervalSinceReferenceDate: .infinity)
        )

        #expect(assessment.classification == .unavailable)
        #expect(assessment.reason == .invalidCurrentTime)
        #expect(assessment.boundedGap == nil)
    }

    @Test("unusable temporal boundaries cannot select a current tracked target")
    func unusableBoundarySuppressesCurrentTarget() throws {
        let now = instant(12)
        let day = historicalDay(
            id: 96,
            start: 8,
            end: 18,
            occurrences: [(.focus, 11, 13, 97)]
        )
        let futureCheckpoint = checkpoint(at: instant(13), historicalDays: [day.historical])
        let equalCheckpoint = checkpoint(at: now, historicalDays: [day.historical])
        let cleanMarker = try markerBytes(state: .cleanExit, at: instant(7))
        let cleanCheckpoint = checkpoint(at: instant(8), historicalDays: [day.historical])
        let assessments = [
            A17LifecycleEvidenceClassifier.classify(
                markerBytes: nil,
                checkpoint: futureCheckpoint,
                now: now
            ),
            A17LifecycleEvidenceClassifier.classify(
                markerBytes: nil,
                checkpoint: equalCheckpoint,
                now: now
            ),
            A17LifecycleEvidenceClassifier.classify(
                markerBytes: cleanMarker,
                checkpoint: cleanCheckpoint,
                now: now
            ),
        ]

        #expect(assessments.map(\.reason) == [
            .checkpointAfterNow,
            .checkpointNotBeforeNow,
            .checkpointDoesNotBoundCleanBoundary,
        ])
        #expect(assessments[0].classification == .unavailable)
        #expect(assessments[0].markerBytesToPreserve == nil)
        #expect(assessments[2].classification == .unavailable)
        #expect(assessments[2].markerBytesToPreserve == cleanMarker)

        for (assessment, priorCheckpoint) in zip(
            assessments,
            [futureCheckpoint, equalCheckpoint, cleanCheckpoint]
        ) {
            #expect(throws: A17RecoveryPlanningError.unusableTemporalEvidence) {
                try A17RecoveryPlanner.makePlan(
                    assessment: assessment,
                    checkpoint: priorCheckpoint,
                    now: now,
                    currentSchedule: day.current,
                    lifecycleIntervals: []
                )
            }
        }
    }

    @Test("unknown gap uses historical Workdays and subtracts Away without crossing their edges")
    func historicalWorkdayAndAwayIntersection() throws {
        let first = historicalDay(
            id: 10,
            start: 8,
            end: 12,
            occurrences: []
        )
        let second = historicalDay(
            id: 20,
            start: 13,
            end: 18,
            occurrences: [(.rest, 14.5, 16, 21)]
        )
        let away = M3LifecycleInterval(
            intervalID: id(30),
            kind: .away,
            startedAt: instant(11),
            endedAt: instant(14),
            reasonCode: "away.lock"
        )
        let assessment = boundedAssessment(
            classification: .unknown,
            start: instant(10),
            end: instant(15)
        )
        let plan = try A17RecoveryPlanner.makePlan(
            assessment: assessment,
            checkpoint: checkpoint(at: instant(10), historicalDays: [second.historical, first.historical]),
            now: instant(15),
            currentSchedule: currentSchedule(second),
            lifecycleIntervals: [away]
        )

        #expect(plan.gapSegments == [
            A17GapSegment(
                classification: .unknown,
                startAt: instant(10),
                endAt: instant(11),
                workday: first.workday
            ),
            A17GapSegment(
                classification: .unknown,
                startAt: instant(14),
                endAt: instant(15),
                workday: second.workday
            ),
        ])
        #expect(plan.currentTarget == .rest(
            occurrenceID: id(21),
            workday: second.workday
        ))
    }

    @Test("Away touching gap edges is excluded and an open Away at now suppresses recovery target")
    func adjacentAwayAndCurrentAway() throws {
        let day = historicalDay(
            id: 40,
            start: 8,
            end: 12,
            occurrences: [(.focus, 8, 12, 41)]
        )
        let away = M3LifecycleInterval(
            intervalID: id(42),
            kind: .away,
            startedAt: instant(10),
            endedAt: nil,
            reasonCode: "away.sleep"
        )
        let assessment = boundedAssessment(
            classification: .unknown,
            start: instant(8),
            end: instant(10)
        )
        let plan = try A17RecoveryPlanner.makePlan(
            assessment: assessment,
            checkpoint: checkpoint(at: instant(8), historicalDays: [day.historical]),
            now: instant(10),
            currentSchedule: currentSchedule(day),
            lifecycleIntervals: [away]
        )

        #expect(plan.gapSegments == [A17GapSegment(
            classification: .unknown,
            startAt: instant(8),
            endAt: instant(10),
            workday: day.workday
        )])
        #expect(plan.currentTarget == .none(.knownAway))
    }

    @Test("current Focus, Rest, Idle and outside-Workday none use the saved schedule")
    func currentTimeTargetSelection() throws {
        let day = historicalDay(
            id: 50,
            start: 8,
            end: 18,
            occurrences: [
                (.focus, 9, 10, 51),
                (.rest, 10, 11, 52),
            ]
        )
        let checkpoint = checkpoint(at: instant(8))

        let focus = try recoveryPlan(day: day, checkpoint: checkpoint, now: instant(9.5))
        let rest = try recoveryPlan(day: day, checkpoint: checkpoint, now: instant(10.5))
        let idle = try recoveryPlan(day: day, checkpoint: checkpoint, now: instant(12))
        let outside = try recoveryPlan(day: day, checkpoint: checkpoint, now: instant(18))

        #expect(focus.currentTarget == .focus(occurrenceID: id(51), workday: day.workday))
        #expect(rest.currentTarget == .rest(occurrenceID: id(52), workday: day.workday))
        #expect(idle.currentTarget == .idle(workday: day.workday))
        #expect(outside.currentTarget == .none(.outsideWorkday))
        #expect(outside.gapSegments == [A17GapSegment(
            classification: .unknown,
            startAt: instant(8),
            endAt: instant(18),
            workday: day.workday
        )])
    }

    @Test("current target uses relaunch-time configuration while gap keeps its historical Workday")
    func currentTargetUsesCurrentSchedule() throws {
        let historical = historicalDay(id: 70, start: 8, end: 18, occurrences: [])
        let current = historicalDay(
            id: 71,
            start: 9,
            end: 17,
            occurrences: [(.focus, 11, 13, 72)]
        )
        let now = instant(12)
        let plan = try A17RecoveryPlanner.makePlan(
            assessment: boundedAssessment(
                classification: .unknown,
                start: instant(8),
                end: now
            ),
            checkpoint: checkpoint(at: instant(8), historicalDays: [historical.historical]),
            now: now,
            currentSchedule: current.current,
            lifecycleIntervals: []
        )

        #expect(plan.currentTarget == .focus(
            occurrenceID: id(72),
            workday: current.workday
        ))
        #expect(plan.gapSegments == [A17GapSegment(
            classification: .unknown,
            startAt: instant(8),
            endAt: instant(12),
            workday: historical.workday
        )])
    }

    @Test("overlapping historical Workdays are rejected instead of double-counted")
    func overlappingHistoricalWindowsFailClosed() throws {
        let first = historicalDay(id: 60, start: 8, end: 12, occurrences: [])
        let second = historicalDay(id: 61, start: 11, end: 15, occurrences: [])
        let assessment = boundedAssessment(
            classification: .unknown,
            start: instant(9),
            end: instant(13)
        )

        #expect(throws: A17RecoveryPlanningError.overlappingHistoricalWorkdays) {
            try A17RecoveryPlanner.makePlan(
                assessment: assessment,
                checkpoint: checkpoint(at: instant(9), historicalDays: [first.historical, second.historical]),
                now: instant(13),
                currentSchedule: nil,
                lifecycleIntervals: []
            )
        }
    }

    @Test("atomic recovery command round-trips exact marker bytes and observed state")
    func atomicCommandPreservesEvidenceBytes() throws {
        let malformedMarker = Data([0x7b, 0x00, 0xff, 0x7d])
        let command = A17LifecycleRecoveryCommand(
            operationID: id(80),
            expectedRevision: 4,
            expectedDeviceID: id(81),
            expectedConfiguration: Data([0x7b, 0x7d]),
            expectedOpenExecutionID: id(82),
            expectedOpenKind: .focus,
            expectedCheckpointID: id(83),
            expectedMarkerBytes: malformedMarker,
            recoverySessionID: id(84),
            recoveryMarkerEventID: id(85),
            recoveryCheckpointID: id(86),
            now: instant(12)
        )

        let encoded = try command.receiptRequestData()
        let decoded = try JSONDecoder().decode(A17LifecycleRecoveryCommand.self, from: encoded)

        #expect(decoded == command)
        #expect(decoded.expectedMarkerBytes == malformedMarker)
        #expect(decoded.now == instant(12))
    }

    @Test("atomic recovery command rejects invalid revision and incoherent predecessor")
    func atomicCommandRejectsInvalidContext() throws {
        let invalidRevision = A17LifecycleRecoveryCommand(
            operationID: id(90),
            expectedRevision: -1,
            expectedDeviceID: id(91),
            expectedConfiguration: Data([0x7b, 0x7d]),
            expectedOpenExecutionID: nil,
            expectedOpenKind: nil,
            expectedCheckpointID: nil,
            expectedMarkerBytes: nil,
            recoverySessionID: id(94),
            recoveryMarkerEventID: id(95),
            recoveryCheckpointID: id(96),
            now: instant(12)
        )
        let invalidPredecessor = A17LifecycleRecoveryCommand(
            operationID: id(92),
            expectedRevision: 0,
            expectedDeviceID: id(91),
            expectedConfiguration: Data([0x7b, 0x7d]),
            expectedOpenExecutionID: id(93),
            expectedOpenKind: nil,
            expectedCheckpointID: nil,
            expectedMarkerBytes: nil,
            recoverySessionID: id(97),
            recoveryMarkerEventID: id(98),
            recoveryCheckpointID: id(99),
            now: instant(12)
        )

        #expect(throws: A17LifecycleRecoveryCommandError.invalidShape) {
            try invalidRevision.validateShape()
        }
        #expect(throws: A17LifecycleRecoveryCommandError.invalidShape) {
            try invalidPredecessor.validateShape()
        }
    }
}

private func markerBytes(
    state: A17LifecycleMarker.State,
    at date: Date,
    sessionID: UUID = id(4)
) throws -> Data {
    try JSONEncoder().encode(A17LifecycleMarker(
        sessionID: sessionID,
        state: state,
        changedAt: date
    ))
}

private func checkpoint(at date: Date) -> A17LastValidCheckpoint {
    checkpoint(at: date, historicalDays: [])
}

private func checkpoint(
    at date: Date,
    historicalDays: [A17HistoricalDaySnapshot],
    sessionID: UUID = id(4)
) -> A17LastValidCheckpoint {
    A17LastValidCheckpoint(
        id: id(2),
        sessionID: sessionID,
        at: date,
        openExecutionID: id(3),
        openKind: .focus,
        historicalDays: historicalDays
    )
}

private func boundedAssessment(
    classification: A17EvidenceClass,
    start: Date,
    end: Date
) -> A17EvidenceAssessment {
    A17EvidenceAssessment(
        classification: classification,
        reason: classification == .unknown
            ? .processReopenedWithoutCleanMarker
            : .cleanExit,
        boundedGap: A17BoundedGap(
            classification: classification,
            startAt: start,
            endAt: end
        ),
        markerBytesToPreserve: nil
    )
}

private func recoveryPlan(
    day: DayFixture,
    checkpoint priorCheckpoint: A17LastValidCheckpoint,
    now: Date
) throws -> A17RecoveryPlan {
    try A17RecoveryPlanner.makePlan(
        assessment: boundedAssessment(
            classification: .unknown,
            start: priorCheckpoint.at,
            end: now
        ),
        checkpoint: checkpoint(at: priorCheckpoint.at, historicalDays: [day.historical]),
        now: now,
        currentSchedule: currentSchedule(day),
        lifecycleIntervals: []
    )
}

private func currentSchedule(
    _ day: DayFixture
) -> A17CurrentScheduleSelection {
    day.current
}

private struct DayFixture {
    let historical: A17HistoricalDaySnapshot
    let current: A17CurrentScheduleSelection

    var workday: M3WorkdaySnapshot { historical.workday }
}

private func historicalDay(
    id value: Int,
    start: TimeInterval,
    end: TimeInterval,
    occurrences: [(M3PlanKind, TimeInterval, TimeInterval, Int)]
) -> DayFixture {
    let workday = M3WorkdaySnapshot(
        ruleID: id(value),
        ruleRevision: 1,
        localDayKey: "2026-09-22-\(value)",
        startsAt: instant(start),
        endsAt: instant(end),
        timeZoneIdentifier: "UTC"
    )
    let planned = occurrences.map { kind, begins, finishes, occurrenceNumber in
        M3PlannedOccurrence(
            occurrenceID: id(occurrenceNumber),
            dateKey: workday.localDayKey,
            planRevision: 1,
            kind: kind,
            startsAt: instant(begins),
            endsAt: instant(finishes),
            anchorTimeZoneIdentifier: "UTC"
        )
    }
    return DayFixture(
        historical: A17HistoricalDaySnapshot(id: id(value), workday: workday),
        current: A17CurrentScheduleSelection(
            workday: workday,
            plannedOccurrences: planned
        )
    )
}

private func instant(_ hours: TimeInterval) -> Date {
    Date(timeIntervalSince1970: hours * 3_600)
}

private func id(_ value: Int) -> UUID {
    let suffix = String(format: "%012d", value)
    return UUID(uuidString: "00000000-0000-0000-0000-\(suffix)")!
}
#endif
