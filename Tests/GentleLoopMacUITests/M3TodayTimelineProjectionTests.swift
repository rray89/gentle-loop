import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("M3-A21 read-only Today timeline projection")
struct M3TodayTimelineProjectionTests {
    @Test("All six Actual kinds retain their execution identities and source records")
    func allKindsRetainEvidence() throws {
        let fixture = try TimelineProjectionFixture()
        let kinds: [M3ActualKind] = [.focus, .rest, .idle, .away, .unavailable, .unknown]
        let records = kinds.enumerated().map { index, kind in
            fixture.actual(kind, from: Double(index * 10), to: Double((index + 1) * 10),
                           evidence: Data("evidence-\(kind.rawValue)".utf8))
        }
        let projection = try fixture.project(records, at: 60)

        #expect(projection.completedActual.map(\.kind) == kinds)
        #expect(projection.completedActual.map(\.recordID) == records.map(\.executionID))
        #expect(projection.completedActual.map(\.source) == records.map(M3TodayTimelineSource.actual))
        #expect(projection.completedActual.allSatisfy { $0.lane == .actual && !$0.explanation.isEmpty })
        #expect(projection.openActual == nil)
        #expect(projection.hiddenExecutionCount == 0)
    }

    @Test("Adjacent same-kind executions and later reentry stay separate")
    func sameKindBoundariesAndReentry() throws {
        let fixture = try TimelineProjectionFixture()
        let sharedOccurrence = UUID()
        let first = fixture.actual(.focus, from: 0, to: 10, occurrenceID: sharedOccurrence)
        let second = fixture.actual(.focus, from: 10, to: 20, occurrenceID: sharedOccurrence)
        let rest = fixture.actual(.rest, from: 20, to: 30)
        let reentry = fixture.actual(.focus, from: 30, to: 40, occurrenceID: sharedOccurrence)
        let projection = try fixture.project([first, second, rest, reentry], at: 40)

        #expect(projection.completedActual.count == 4)
        #expect(Set(projection.completedActual.map(\.id)).count == 4)
        #expect(projection.completedActual[0].end == projection.completedActual[1].start)
        #expect(projection.completedActual.filter { $0.kind == .focus }.map(\.recordID)
                == [first.executionID, second.executionID, reentry.executionID])
        #expect(projection.completedActual.filter { $0.kind == .focus }.map(\.occurrenceID)
                == [sharedOccurrence, sharedOccurrence, sharedOccurrence])
    }

    @Test("Only Focus and Rest below 5.000 seconds are hidden without losing coverage")
    func exactVisibilityThreshold() throws {
        let fixture = try TimelineProjectionFixture()
        let hiddenFocus = fixture.actual(.focus, from: 0, to: 4.999)
        let exactFocus = fixture.actual(.focus, from: 4.999, to: 9.999)
        let hiddenRest = fixture.actual(.rest, from: 9.999, to: 14.998)
        let exactRest = fixture.actual(.rest, from: 14.998, to: 19.998)
        let projection = try fixture.project([hiddenFocus, exactFocus, hiddenRest, exactRest], at: 19.998)

        #expect(projection.hiddenExecutionCount == 2)
        #expect(projection.completedActual.map(\.recordID) == [exactFocus.executionID, exactRest.executionID])
        #expect(projection.completedActual.map(\.source) == [.actual(exactFocus), .actual(exactRest)])
        #expect(projection.completedActual[0].start > fixture.workday.startsAt)
    }

    @Test("Sub-five-second Idle, Away, Unavailable and Unknown remain visible")
    func shortNonExecutionKindsRemain() throws {
        let fixture = try TimelineProjectionFixture()
        let kinds: [M3ActualKind] = [.idle, .away, .unavailable, .unknown]
        let records = kinds.enumerated().map { index, kind in
            fixture.actual(kind, from: Double(index), to: Double(index + 1))
        }
        let projection = try fixture.project(records, at: 4)

        #expect(projection.completedActual.map(\.kind) == kinds)
        #expect(projection.hiddenExecutionCount == 0)
    }

    @Test("Only a segment inside one second of the clock would show equal start and end times", arguments: [
        (10.2, 10.9, false), (10.9, 11.1, true), (10.0, 11.0, true), (10.0, 10.999, false),
    ])
    func segmentsWithinOneSecond(start: Double, end: Double, isListed: Bool) throws {
        let fixture = try TimelineProjectionFixture()
        let records = [fixture.actual(.idle, from: 0, to: start), fixture.actual(.unknown, from: start, to: end)]
        let unknown = try #require(try fixture.project(records, at: end).completedActual.last)
        #expect(unknown.kind == .unknown)
        #expect(unknown.spansDisplayedTime == isListed)
    }

    @Test("Visibility uses the source duration before clipping and preserves evidence")
    func sourceDurationPrecedesClipping() throws {
        let fixture = try TimelineProjectionFixture()
        let provenance = Data("stable-schedule-identity".utf8)
        let evidence = Data("retained-source-evidence".utf8)
        let occurrenceID = UUID()
        let actual = M3ActualInterval(
            executionID: UUID(), kind: .focus, startedAt: fixture.at(-4), endedAt: fixture.at(2),
            plannedOccurrenceID: occurrenceID, provenanceKind: .schedule,
            provenancePayload: provenance, reasonCode: "test.recorded", evidencePayload: evidence,
            workdaySnapshot: fixture.workday
        )
        let projection = try fixture.project([actual], at: 2)
        let segment = try #require(projection.completedActual.first)

        #expect(segment.start == fixture.workday.startsAt)
        #expect(segment.end.timeIntervalSince(segment.start) == 2)
        #expect(segment.sourceStart == fixture.at(-4))
        #expect(segment.sourceEnd == fixture.at(2))
        #expect(segment.source == .actual(actual))
        #expect(segment.occurrenceID == occurrenceID)
        #expect(projection.hiddenExecutionCount == 0)
    }

    @Test("Lifecycle facts intersect the immutable Workday without rendering raw evidence twice")
    func lifecycleIntersectionAndNoDuplicate() throws {
        let fixture = try TimelineProjectionFixture()
        let lifecycle = M3LifecycleInterval(
            intervalID: UUID(), kind: .away, startedAt: fixture.day.start.addingTimeInterval(-3600),
            endedAt: fixture.day.end.addingTimeInterval(3600), reasonCode: "away.locked"
        )
        let evidence = try JSONEncoder().encode(M3AwayActualEvidence(
            lifecycleIntervalID: lifecycle.intervalID, activeReasons: [.locked, .displaySleeping],
            signalAt: lifecycle.startedAt
        ))
        let actual = fixture.actual(.away, from: -3600, to: 9 * 3600,
                                    reason: "away.locked", evidence: evidence)
        let observedAt = try #require(lifecycle.endedAt)
        let projection = try fixture.project([actual],
            at: observedAt.timeIntervalSince(fixture.workday.startsAt), lifecycle: [lifecycle])
        let segment = try #require(projection.completedActual.first)

        #expect(projection.completedActual.count == 1)
        #expect(segment.start == fixture.workday.startsAt)
        #expect(segment.end == fixture.workday.endsAt)
        #expect(segment.source == .actual(actual))
        #expect(segment.explanation.contains("screen locked"))
        #expect(segment.explanation.contains("display asleep"))
        #expect(!projection.completedActual.contains { $0.recordID == lifecycle.intervalID })
    }

    @Test("One overnight Away lifecycle yields only its two recorded daily Workday slices")
    func overnightLifecycleUsesDailyActualRecords() throws {
        let firstCivil = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "America/Vancouver",
                                               workday: nil)
        let secondCivil = try M3TodayTimelineDay(dateKey: "2026-10-03", timeZoneIdentifier: "America/Vancouver",
                                                workday: nil)
        let ruleID = UUID()
        func workday(_ civil: M3TodayTimelineDay) -> M3WorkdaySnapshot {
            .init(ruleID: ruleID, ruleRevision: 8, localDayKey: civil.dateKey,
                  startsAt: civil.start.addingTimeInterval(9 * 3600),
                  endsAt: civil.start.addingTimeInterval(18 * 3600),
                  timeZoneIdentifier: civil.timeZoneIdentifier)
        }
        let firstWorkday = workday(firstCivil)
        let secondWorkday = workday(secondCivil)
        let firstDay = try M3TodayTimelineDay(dateKey: firstCivil.dateKey,
            timeZoneIdentifier: firstCivil.timeZoneIdentifier, workday: firstWorkday)
        let secondDay = try M3TodayTimelineDay(dateKey: secondCivil.dateKey,
            timeZoneIdentifier: secondCivil.timeZoneIdentifier, workday: secondWorkday)
        let awayStarted = firstCivil.start.addingTimeInterval(17.5 * 3600)
        let awayEnded = secondCivil.start.addingTimeInterval(9.5 * 3600)
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: awayStarted,
                                            endedAt: awayEnded, reasonCode: "away.locked")
        let evidence = try JSONEncoder().encode(M3AwayActualEvidence(
            lifecycleIntervalID: lifecycle.intervalID, activeReasons: [.locked], signalAt: awayStarted
        ))
        let idle = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: firstWorkday.startsAt,
            endedAt: awayStarted, plannedOccurrenceID: nil, reasonCode: "test.recorded", workdaySnapshot: firstWorkday)
        let firstAway = M3ActualInterval(executionID: UUID(), kind: .away, startedAt: awayStarted,
            endedAt: firstWorkday.endsAt, plannedOccurrenceID: nil, reasonCode: "away.locked",
            evidencePayload: evidence, workdaySnapshot: firstWorkday)
        let secondAway = M3ActualInterval(executionID: UUID(), kind: .away, startedAt: secondWorkday.startsAt,
            endedAt: awayEnded, plannedOccurrenceID: nil, reasonCode: "away.locked",
            evidencePayload: evidence, workdaySnapshot: secondWorkday)
        let snapshot = TimelineProjectionFixture.snapshot([idle, firstAway, secondAway], lifecycle: [lifecycle])
        let previous = try M3TodayTimelineProjector.project(snapshot: snapshot, day: firstDay, observedAt: awayEnded)
        let next = try M3TodayTimelineProjector.project(snapshot: snapshot, day: secondDay, observedAt: awayEnded)
        let previousAway = try #require(previous.completedActual.first { $0.kind == .away })
        let nextAway = try #require(next.completedActual.first { $0.kind == .away })

        #expect(previous.completedActual.map(\.recordID) == [idle.executionID, firstAway.executionID])
        #expect(next.completedActual.map(\.recordID) == [secondAway.executionID])
        #expect(previousAway.start == awayStarted)
        #expect(previousAway.end == firstWorkday.endsAt)
        #expect(nextAway.start == secondWorkday.startsAt)
        #expect(nextAway.end == awayEnded)
        #expect(previousAway.source == .actual(firstAway))
        #expect(nextAway.source == .actual(secondAway))
        #expect(previousAway.id != nextAway.id)
        #expect(previous.completedActual.allSatisfy { $0.start >= firstWorkday.startsAt && $0.end <= firstWorkday.endsAt })
        #expect(next.completedActual.allSatisfy { $0.start >= secondWorkday.startsAt && $0.end <= secondWorkday.endsAt })
        #expect(!(previous.completedActual + next.completedActual).contains { $0.recordID == lifecycle.intervalID })
        #expect(previous.openActual == nil && next.openActual == nil)
    }

    @Test("An explicitly nontracked day is empty without guessing a current Workday")
    func nontrackedDayIsEmpty() throws {
        let day = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "America/Vancouver",
                                        workday: nil)
        let raw = M3LifecycleInterval(intervalID: UUID(), kind: .unknown, startedAt: day.start,
                                      endedAt: day.end, reasonCode: "test.raw-lifecycle")
        let snapshot = TimelineProjectionFixture.snapshot([], lifecycle: [raw])
        let projection = try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: day.end)

        #expect(projection.planned.isEmpty)
        #expect(projection.completedActual.isEmpty)
        #expect(projection.openActual == nil)
        #expect(projection.axisStart == day.start)
        #expect(projection.axisEnd == day.end)
    }

    @Test("Named-zone calendar days include both 23-hour and 25-hour DST transitions")
    func daylightSavingDayLengths() throws {
        for (dateKey, hours) in [("2026-03-08", 23.0), ("2026-11-01", 25.0)] {
            let civilDay = try M3TodayTimelineDay(dateKey: dateKey, timeZoneIdentifier: "America/New_York",
                                                 workday: nil)
            let workday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 7, localDayKey: dateKey,
                                            startsAt: civilDay.start, endsAt: civilDay.end,
                                            timeZoneIdentifier: civilDay.timeZoneIdentifier)
            let day = try M3TodayTimelineDay(dateKey: dateKey, timeZoneIdentifier: civilDay.timeZoneIdentifier,
                                            workday: workday)
            let record = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: day.start,
                                          endedAt: day.end, plannedOccurrenceID: nil, reasonCode: "test.day",
                                          workdaySnapshot: workday)
            let projection = try M3TodayTimelineProjector.project(
                snapshot: TimelineProjectionFixture.snapshot([record]), day: day, observedAt: day.end
            )
            #expect(day.end.timeIntervalSince(day.start) == hours * 3600)
            #expect(projection.completedActual.count == 1)
            #expect(projection.completedActual.first?.end == day.end)
        }
    }

    @Test("Midnight belongs exclusively to the next day with separate execution identities")
    func midnightOwnership() throws {
        let firstCivil = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "America/Vancouver",
                                               workday: nil)
        let secondCivil = try M3TodayTimelineDay(dateKey: "2026-10-03", timeZoneIdentifier: "America/Vancouver",
                                                workday: nil)
        let firstWorkday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 3, localDayKey: firstCivil.dateKey,
            startsAt: firstCivil.end.addingTimeInterval(-60), endsAt: firstCivil.end,
            timeZoneIdentifier: firstCivil.timeZoneIdentifier)
        let secondWorkday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 4, localDayKey: secondCivil.dateKey,
            startsAt: secondCivil.start, endsAt: secondCivil.start.addingTimeInterval(60),
            timeZoneIdentifier: secondCivil.timeZoneIdentifier)
        let firstDay = try M3TodayTimelineDay(dateKey: firstCivil.dateKey,
            timeZoneIdentifier: firstCivil.timeZoneIdentifier, workday: firstWorkday)
        let secondDay = try M3TodayTimelineDay(dateKey: secondCivil.dateKey,
            timeZoneIdentifier: secondCivil.timeZoneIdentifier, workday: secondWorkday)
        let first = M3ActualInterval(executionID: UUID(), kind: .focus, startedAt: firstWorkday.startsAt,
            endedAt: firstWorkday.endsAt, plannedOccurrenceID: nil, reasonCode: "test.midnight",
            workdaySnapshot: firstWorkday)
        let second = M3ActualInterval(executionID: UUID(), kind: .focus, startedAt: secondWorkday.startsAt,
            endedAt: secondWorkday.endsAt, plannedOccurrenceID: nil, reasonCode: "test.midnight",
            workdaySnapshot: secondWorkday)
        let snapshot = TimelineProjectionFixture.snapshot([first, second])
        let previous = try M3TodayTimelineProjector.project(snapshot: snapshot, day: firstDay,
                                                           observedAt: secondWorkday.endsAt)
        let next = try M3TodayTimelineProjector.project(snapshot: snapshot, day: secondDay,
                                                       observedAt: secondWorkday.endsAt)

        #expect(firstDay.end == secondDay.start)
        #expect(previous.completedActual.map(\.recordID) == [first.executionID])
        #expect(next.completedActual.map(\.recordID) == [second.executionID])
        #expect(previous.completedActual.first?.end == next.completedActual.first?.start)
    }

    @Test("Reporting dates and Workday ownership must be explicit and valid")
    func invalidDayAndWorkday() throws {
        #expect(throws: M3TodayTimelineError.invalidDay) {
            try M3TodayTimelineDay(dateKey: "2026-13-40", timeZoneIdentifier: "America/Vancouver", workday: nil)
        }
        #expect(throws: M3TodayTimelineError.invalidDay) {
            try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "invalid/time-zone", workday: nil)
        }
        let fixture = try TimelineProjectionFixture()
        #expect(throws: M3TodayTimelineError.inconsistentWorkday) {
            try M3TodayTimelineDay(dateKey: "2026-10-03", timeZoneIdentifier: fixture.day.timeZoneIdentifier,
                                  workday: fixture.workday)
        }
        let impossible = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 1, localDayKey: fixture.day.dateKey,
            startsAt: fixture.day.start.addingTimeInterval(-1), endsAt: fixture.workday.endsAt,
            timeZoneIdentifier: fixture.day.timeZoneIdentifier)
        #expect(throws: M3TodayTimelineError.inconsistentWorkday) {
            try M3TodayTimelineDay(dateKey: fixture.day.dateKey, timeZoneIdentifier: fixture.day.timeZoneIdentifier,
                                  workday: impossible)
        }
    }

    @Test("Actual facts without a recorded Workday fail instead of using current settings")
    func missingAndRevisedWorkdayFail() throws {
        let fixture = try TimelineProjectionFixture()
        let missing = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: fixture.at(0),
                                      endedAt: fixture.at(10), plannedOccurrenceID: nil, reasonCode: "test.missing")
        #expect(throws: M3TodayTimelineError.missingWorkday) {
            try fixture.project([missing], at: 10)
        }
        let changed = M3WorkdaySnapshot(ruleID: fixture.workday.ruleID,
            ruleRevision: fixture.workday.ruleRevision + 1, localDayKey: fixture.workday.localDayKey,
            startsAt: fixture.workday.startsAt, endsAt: fixture.workday.endsAt,
            timeZoneIdentifier: fixture.workday.timeZoneIdentifier)
        let stale = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: fixture.at(0),
            endedAt: fixture.at(10), plannedOccurrenceID: nil, reasonCode: "test.revision", workdaySnapshot: changed)
        #expect(throws: M3TodayTimelineError.inconsistentWorkday) {
            try fixture.project([stale], at: 10)
        }
    }

    @Test("Future Actual is rejected while authored future Planned remains intact")
    func futureFactsAndAuthoredPlan() throws {
        let fixture = try TimelineProjectionFixture()
        let planned = fixture.plan(.rest, from: 60, to: 120)
        let open = fixture.actual(.focus, from: 0, to: nil)
        let projection = try fixture.project([open], at: 10, plans: [planned])
        #expect(projection.planned.map(\.source) == [.planned(planned)])
        #expect(projection.planned.first?.start == fixture.at(60))
        #expect(projection.presentation(at: fixture.at(10)).openSegment?.end == fixture.at(10))
        for record in [fixture.actual(.rest, from: 11, to: nil), fixture.actual(.focus, from: 0, to: 11)] {
            #expect(throws: M3TodayTimelineError.futureActual) {
                try fixture.project([record], at: 10)
            }
        }
    }

    @Test("Overlaps, duplicate execution IDs and multiple open intervals cannot be projected")
    func conflictingFactsFail() throws {
        let fixture = try TimelineProjectionFixture()
        let duplicateID = UUID()
        let invalid: [[M3ActualInterval]] = [
            [fixture.actual(.focus, from: 0, to: 20), fixture.actual(.rest, from: 10, to: 30)],
            [fixture.actual(.focus, from: 0, to: 10, id: duplicateID),
             fixture.actual(.focus, from: 10, to: 30, id: duplicateID)],
            [fixture.actual(.focus, from: 0, to: nil), fixture.actual(.rest, from: 10, to: nil)]
        ]
        for records in invalid {
            #expect(throws: M3TodayTimelineError.invalidSnapshot) {
                try fixture.project(records, at: 30)
            }
        }
    }

    @Test("Missing prefix, middle and tail evidence remain visible projection errors")
    func coverageGapsFail() throws {
        let fixture = try TimelineProjectionFixture()
        let gaps: [[M3ActualInterval]] = [
            [fixture.actual(.idle, from: 10, to: 30)],
            [fixture.actual(.focus, from: 0, to: 10), fixture.actual(.rest, from: 20, to: 30)],
            [fixture.actual(.idle, from: 0, to: 10)]
        ]
        for records in gaps {
            #expect(throws: M3TodayTimelineError.incompleteCoverage) {
                try fixture.project(records, at: 30)
            }
        }
    }

    @Test("Missing or malformed typed Away evidence and an absent referenced lifecycle fail honestly")
    func malformedAwayEvidenceFails() throws {
        let fixture = try TimelineProjectionFixture()
        let orphaned = try JSONEncoder().encode(M3AwayActualEvidence(
            lifecycleIntervalID: UUID(), activeReasons: [.locked], signalAt: fixture.at(0)
        ))
        let invalidEvidence: [Data?] = [nil, Data("not-json".utf8), orphaned]
        for evidence in invalidEvidence {
            let record = fixture.actual(.away, from: 0, to: 10, reason: "away.locked", evidence: evidence)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project([record], at: 10)
            }
        }
    }

    @Test("Future Pending updates or event envelopes cannot explain an earlier Focus")
    func futurePendingEvidenceFails() throws {
        let fixture = try TimelineProjectionFixture()
        let actual = fixture.actual(.focus, from: 0, to: nil)
        let plan = fixture.plan(.rest, from: 5, to: 60)
        let cases: [(TimeInterval, TimeInterval)] = [(11, 10), (10, 11)]
        for (updatedAt, occurredAt) in cases {
            let pending = M3PendingPayload(
                generationID: UUID(), occurrenceID: plan.occurrenceID, status: .awaitingDecision,
                revision: 1, createdAt: fixture.at(5), updatedAt: fixture.at(updatedAt),
                askFirst: .init(topology: .asymmetric, targetKind: .rest, planRevision: plan.planRevision,
                    occurrenceStartsAt: plan.startsAt, occurrenceEndsAt: plan.endsAt,
                    initialBoundary: fixture.at(5), retryDelay: .off,
                    continuingFocusExecutionID: actual.executionID)
            )
            let event = try fixture.event(M3PendingPayload.eventKind, payload: pending, at: occurredAt)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project([actual], at: 10, plans: [plan], events: [event])
            }
        }
    }

    @Test("Future outcomes or event envelopes cannot mark a Rest as already missed")
    func futureOutcomeEvidenceFails() throws {
        let fixture = try TimelineProjectionFixture()
        let actual = fixture.actual(.focus, from: 0, to: nil)
        let plan = fixture.plan(.rest, from: 5, to: 60)
        let cases: [(TimeInterval, TimeInterval)] = [(11, 10), (10, 11)]
        for (resolvedAt, occurredAt) in cases {
            let outcome = M3AskFirstOutcomeEvent(
                generationID: UUID(), occurrenceID: plan.occurrenceID, kind: .missedNoResponse,
                initialBoundary: fixture.at(5), resolvedAt: fixture.at(resolvedAt),
                continuingFocusExecutionID: actual.executionID
            )
            let event = try fixture.event(M3AskFirstOutcomeEvent.eventKind, payload: outcome, at: occurredAt)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project([actual], at: 10, plans: [plan], events: [event])
            }
        }
    }

    @Test("Away signals must occur within their recorded lifecycle and observation boundary")
    func temporallyInconsistentAwaySignalsFail() throws {
        let fixture = try TimelineProjectionFixture()
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: fixture.at(0),
                                            endedAt: nil, reasonCode: "away.locked")
        for signalAt in [-1.0, 11.0] {
            let evidence = try JSONEncoder().encode(M3AwayActualEvidence(
                lifecycleIntervalID: lifecycle.intervalID, activeReasons: [.locked], signalAt: fixture.at(signalAt)
            ))
            let actual = fixture.actual(.away, from: 0, to: 10, reason: "away.locked", evidence: evidence)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project([actual], at: 10, lifecycle: [lifecycle])
            }
        }
    }

    @Test("An already closed lifecycle cannot carry a future end into an earlier snapshot")
    func futureClosedLifecycleFails() throws {
        let fixture = try TimelineProjectionFixture()
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: fixture.at(0),
                                            endedAt: fixture.at(11), reasonCode: "away.locked")
        let evidence = try JSONEncoder().encode(M3AwayActualEvidence(
            lifecycleIntervalID: lifecycle.intervalID, activeReasons: [.locked], signalAt: fixture.at(0)
        ))
        let actual = fixture.actual(.away, from: 0, to: 10, reason: "away.locked", evidence: evidence)
        #expect(throws: M3TodayTimelineError.invalidEvidence) {
            try fixture.project([actual], at: 10, lifecycle: [lifecycle])
        }
    }

    @Test("Planned timestamps cannot silently disappear behind a mismatched date key")
    func mismatchedPlanDayFails() throws {
        let fixture = try TimelineProjectionFixture()
        let plan = M3PlannedOccurrence(occurrenceID: UUID(), dateKey: "2026-10-03", planRevision: 4,
            kind: .rest, startsAt: fixture.at(0), endsAt: fixture.at(60),
            anchorTimeZoneIdentifier: fixture.day.timeZoneIdentifier)
        let actual = fixture.actual(.idle, from: 0, to: nil)
        #expect(throws: M3TodayTimelineError.inconsistentWorkday) {
            try fixture.project([actual], at: 10, plans: [plan])
        }
    }

    @Test("Presentation ticks grow only the open endpoint and preserve immutable identities")
    func presentationTicksOnlyGrowOpenEndpoint() throws {
        let fixture = try TimelineProjectionFixture()
        let completed = fixture.actual(.focus, from: 0, to: 10)
        let open = fixture.actual(.rest, from: 10, to: nil)
        let plan = fixture.plan(.focus, from: 0, to: 60)
        let projection = try fixture.project([completed, open], at: 20, plans: [plan])
        let first = try #require(projection.presentation(at: fixture.at(20)).openSegment)
        let later = try #require(projection.presentation(at: fixture.at(21)).openSegment)

        #expect(first.id == later.id)
        #expect(first.recordID == open.executionID)
        #expect(first.start == later.start)
        #expect(first.source == later.source)
        #expect(later.sourceEnd == nil)
        #expect(first.end == fixture.at(20))
        #expect(later.end == fixture.at(21))
        #expect(projection.completedActual.map(\.source) == [.actual(completed)])
        #expect(projection.completedActual.first?.end == fixture.at(10))
        #expect(projection.planned.map(\.source) == [.planned(plan)])
        #expect(projection.observedAt == fixture.at(20))
        #expect(projection.presentation(at: fixture.at(21)).issue == nil)
    }

    @Test("An open execution appears at exactly five seconds without creating a new identity")
    func openExecutionThreshold() throws {
        let fixture = try TimelineProjectionFixture()
        for kind in [M3ActualKind.focus, .rest] {
            let record = fixture.actual(kind, from: 0, to: nil)
            let projection = try fixture.project([record], at: 4.999)
            let short = projection.presentation(at: fixture.at(4.999))
            let eligible = projection.presentation(at: fixture.at(5))
            #expect(short.openSegment == nil)
            #expect(short.hidesShortOpenExecution)
            #expect(eligible.openSegment?.recordID == record.executionID)
            #expect(eligible.openSegment?.end == fixture.at(5))
            #expect(!eligible.hidesShortOpenExecution)
            #expect(projection.openActual?.interval == record)
        }
    }

    @Test("A clock beyond Workday reports a missing transition without fabricating closure")
    func staleOpenIntervalStopsAtWorkday() throws {
        let fixture = try TimelineProjectionFixture()
        let record = fixture.actual(.idle, from: 0, to: nil)
        let projection = try fixture.project([record], at: 10)
        let presentation = projection.presentation(at: fixture.workday.endsAt.addingTimeInterval(60))
        let segment = try #require(presentation.openSegment)

        #expect(presentation.issue == .awaitingTransition)
        #expect(segment.end == fixture.workday.endsAt)
        #expect(segment.sourceEnd == nil)
        #expect(segment.source == .actual(record))
        #expect(projection.completedActual.isEmpty)
        #expect(projection.openActual?.interval.endedAt == nil)
    }

    @Test("A rewind or nonfinite clock suppresses the open segment with an explicit issue")
    func clockRewindIsExplicit() throws {
        let fixture = try TimelineProjectionFixture()
        let projection = try fixture.project([fixture.actual(.focus, from: 0, to: nil)], at: 10)
        for time in [fixture.at(9), Date(timeIntervalSinceReferenceDate: .infinity)] {
            let presentation = projection.presentation(at: time)
            #expect(presentation.issue == .clockBeforeSnapshot)
            #expect(presentation.openSegment == nil)
            #expect(presentation.now == projection.observedAt)
            #expect(!presentation.hidesShortOpenExecution)
        }
    }
}

private struct TimelineProjectionFixture {
    let workday: M3WorkdaySnapshot
    let day: M3TodayTimelineDay

    init() throws {
        let civil = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "America/Vancouver",
                                           workday: nil)
        workday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 8, localDayKey: civil.dateKey,
                                    startsAt: civil.start.addingTimeInterval(9 * 3600),
                                    endsAt: civil.start.addingTimeInterval(17 * 3600),
                                    timeZoneIdentifier: civil.timeZoneIdentifier)
        day = try M3TodayTimelineDay(dateKey: civil.dateKey, timeZoneIdentifier: civil.timeZoneIdentifier,
                                     workday: workday)
    }

    func at(_ seconds: TimeInterval) -> Date { workday.startsAt.addingTimeInterval(seconds) }

    func actual(_ kind: M3ActualKind, from start: TimeInterval, to end: TimeInterval?, id: UUID = UUID(),
                occurrenceID: UUID? = nil, reason: String = "test.recorded", evidence: Data? = nil) -> M3ActualInterval {
        M3ActualInterval(executionID: id, kind: kind, startedAt: at(start), endedAt: end.map(at),
                          plannedOccurrenceID: occurrenceID, reasonCode: reason, evidencePayload: evidence,
                          workdaySnapshot: workday)
    }

    func plan(_ kind: M3PlanKind, from start: TimeInterval, to end: TimeInterval) -> M3PlannedOccurrence {
        M3PlannedOccurrence(occurrenceID: UUID(), dateKey: day.dateKey, planRevision: 4, kind: kind,
                            startsAt: at(start), endsAt: at(end), anchorTimeZoneIdentifier: day.timeZoneIdentifier)
    }

    func project(_ actuals: [M3ActualInterval], at seconds: TimeInterval,
                 plans: [M3PlannedOccurrence] = [], lifecycle: [M3LifecycleInterval] = [],
                 events: [M3ActionEvent] = []) throws -> M3TodayTimelineProjection {
        try M3TodayTimelineProjector.project(
            snapshot: Self.snapshot(actuals, plans: plans, lifecycle: lifecycle, events: events),
            day: day, observedAt: at(seconds)
        )
    }

    func event<Payload: Encodable>(_ kind: String, payload: Payload, at seconds: TimeInterval) throws -> M3ActionEvent {
        M3ActionEvent(eventID: UUID(), idempotencyKey: UUID(), occurredAt: at(seconds), kind: kind,
                      payload: try JSONEncoder().encode(payload))
    }

    static func snapshot(_ actuals: [M3ActualInterval], plans: [M3PlannedOccurrence] = [],
                         lifecycle: [M3LifecycleInterval] = [], events: [M3ActionEvent] = []) -> M3DataSnapshot {
        M3DataSnapshot(plannedOccurrences: plans, actualIntervals: actuals, runtime: nil, quarantine: [],
                       lifecycleIntervals: lifecycle, actionEvents: events)
    }
}
