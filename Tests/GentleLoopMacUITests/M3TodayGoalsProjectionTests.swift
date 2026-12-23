import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("M3-A22 native Today goals accounting")
struct M3TodayGoalsProjectionTests {
    @Test("Focus retains 75 minutes and its uncapped 125 percent against a 60 minute plan")
    func focusPercentageIsUncapped() throws {
        let fixture = try GoalsProjectionFixture()
        let plan = fixture.plan(.focus, from: 0, to: 60 * 60)
        let actual = fixture.actual(.focus, from: 0, to: 75 * 60, occurrenceID: plan.occurrenceID)
        let result = try fixture.project([actual], at: 75 * 60, plans: [plan])

        #expect(result.plannedFocusSeconds == 3_600)
        #expect(result.actualFocusSeconds == 4_500)
        #expect(result.focusPercentage == 125)
        #expect(result.plannedRestSeconds == 0)
        #expect(result.restPercentage == nil)
    }

    @Test("Rest caps only its percentage while retaining 10 minutes Guided Rest plus 25 minutes Away")
    func restCapRetainsItsNumeratorAndComponents() throws {
        let fixture = try GoalsProjectionFixture()
        let plan = fixture.plan(.rest, from: 0, to: 20 * 60)
        let rest = fixture.actual(.rest, from: 0, to: 10 * 60, occurrenceID: plan.occurrenceID)
        let away = fixture.actual(.away, from: 10 * 60, to: 35 * 60)
        let result = try fixture.project([rest, away], at: 35 * 60, plans: [plan])

        #expect(result.plannedRestSeconds == 1_200)
        #expect(result.guidedRestSeconds == 600)
        #expect(result.awaySeconds == 1_500)
        #expect(result.restCreditSeconds == 2_100)
        #expect(result.restPercentage == 100)
        #expect(result.actualFocusSeconds == 0)
    }

    @Test("Away of 4.999 seconds supplies positive Rest credit without a synthetic Rest execution")
    func shortAwayIsNotExecutionNoise() throws {
        let fixture = try GoalsProjectionFixture()
        let away = fixture.actual(.away, from: 0, to: 4.999)
        let result = try fixture.project([away], at: 4.999,
                                         plans: [fixture.plan(.rest, from: 0, to: 60)])
        let percentage = try #require(result.restPercentage)

        #expect(abs(result.awaySeconds - 4.999) < 0.000_001)
        #expect(result.restCreditSeconds == result.awaySeconds)
        #expect(result.guidedRestSeconds == 0)
        #expect(percentage > 0 && percentage < 100)
        #expect(result.excludedExecutionIDs.isEmpty)
        #expect(result.summaryReasons.contains { $0.kind == .awayCredit && $0.executionID == away.executionID })
    }

    @Test("Focus and Rest denominators independently suppress only their own percentage")
    func zeroDenominatorsAreIndependent() throws {
        let fixture = try GoalsProjectionFixture()
        let actuals = [fixture.actual(.focus, from: 0, to: 10),
                       fixture.actual(.rest, from: 10, to: 20),
                       fixture.actual(.away, from: 20, to: 30)]
        for includeFocus in [false, true] {
            for includeRest in [false, true] {
                let plans = (includeFocus ? [fixture.plan(.focus, from: 0, to: 20)] : [])
                    + (includeRest ? [fixture.plan(.rest, from: 20, to: 40)] : [])
                let result = try fixture.project(actuals, at: 30, plans: plans)

                #expect(result.focusPercentage == (includeFocus ? 50 : nil))
                #expect(result.restPercentage == (includeRest ? 100 : nil))
                #expect(result.actualFocusSeconds == 10)
                #expect(result.guidedRestSeconds == 10)
                #expect(result.awaySeconds == 10)
                #expect(result.restCreditSeconds == 20)
            }
        }
        let idleOnly = try fixture.project([fixture.actual(.idle, from: 0, to: 10)], at: 10)
        #expect(idleOnly.focusPercentage == nil && idleOnly.restPercentage == nil)
        #expect(idleOnly.actualFocusSeconds == 0)
        #expect(idleOnly.guidedRestSeconds == 0 && idleOnly.awaySeconds == 0)
    }

    @Test("Closed Focus and Rest qualify at exactly five seconds without rounding short executions")
    func exactClosedExecutionThreshold() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3ActualKind.focus, .rest] {
            for duration in [4.999, 5.0] {
                let actual = fixture.actual(kind, from: 0, to: duration)
                let result = try fixture.project([actual], at: duration)
                let qualifying = kind == .focus ? result.actualFocusSeconds : result.guidedRestSeconds

                #expect(qualifying == (duration < 5 ? 0 : 5))
                #expect(result.excludedExecutionIDs == (duration < 5 ? [actual.executionID] : []))
                #expect(result.summaryReasons.contains {
                    $0.kind == .excludedShortExecution && $0.executionID == actual.executionID
                } == (duration < 5))
                #expect(actual.endedAt == fixture.at(duration))
            }
        }
    }

    @Test("Open Focus and Rest qualify only at their explicitly observed five second boundary")
    func exactOpenExecutionThreshold() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3ActualKind.focus, .rest] {
            let actual = fixture.actual(kind, from: 0, to: nil)
            let short = try fixture.project([actual], at: 4.999)
            let eligible = try fixture.project([actual], at: 5)

            #expect(short.actualFocusSeconds == 0 && short.guidedRestSeconds == 0)
            #expect(short.excludedExecutionIDs == [actual.executionID])
            #expect(eligible.actualFocusSeconds == (kind == .focus ? 5 : 0))
            #expect(eligible.guidedRestSeconds == (kind == .rest ? 5 : 0))
            #expect(eligible.excludedExecutionIDs.isEmpty)
            #expect(short.observedAt == fixture.at(4.999))
            #expect(eligible.observedAt == fixture.at(5))
            #expect(actual.endedAt == nil)
        }
    }

    @Test("Qualification uses the complete source execution before Workday clipping, closed or open")
    func sourceThresholdPrecedesClipping() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3ActualKind.focus, .rest] {
            for isOpen in [false, true] {
                for sourceDuration in [4.999, 5.0] {
                    let actual = fixture.actual(kind, from: 1 - sourceDuration, to: isOpen ? nil : 1)
                    let result = try fixture.project([actual], at: 1)
                    let qualifying = kind == .focus ? result.actualFocusSeconds : result.guidedRestSeconds

                    #expect(qualifying == (sourceDuration < 5 ? 0 : 1))
                    #expect(result.excludedExecutionIDs == (sourceDuration < 5 ? [actual.executionID] : []))
                    #expect(actual.startedAt < fixture.workday.startsAt)
                }
            }
        }
    }

    @Test("Two separate three second executions cannot combine to cross the five second threshold")
    func separateShortExecutionsDoNotMerge() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3ActualKind.focus, .rest] {
            let first = fixture.actual(kind, from: 0, to: 3)
            let second = fixture.actual(kind, from: 3, to: 6)
            let split = try fixture.project([first, second], at: 6)
            let continuous = try fixture.project([fixture.actual(kind, from: 0, to: 6)], at: 6)

            #expect(split.actualFocusSeconds == 0 && split.guidedRestSeconds == 0)
            #expect(Set(split.excludedExecutionIDs) == Set([first.executionID, second.executionID]))
            #expect(continuous.actualFocusSeconds == (kind == .focus ? 6 : 0))
            #expect(continuous.guidedRestSeconds == (kind == .rest ? 6 : 0))
            #expect(continuous.excludedExecutionIDs.isEmpty)
        }
    }

    @Test("Returning to the same occurrence adds executions once and does not multiply its denominator")
    func occurrenceReentryCountsPlanOnce() throws {
        let fixture = try GoalsProjectionFixture()
        let plan = fixture.plan(.focus, from: 0, to: 20)
        let first = fixture.actual(.focus, from: 0, to: 5, occurrenceID: plan.occurrenceID)
        let rest = fixture.actual(.rest, from: 5, to: 10)
        let reentry = fixture.actual(.focus, from: 10, to: 15, occurrenceID: plan.occurrenceID)
        let result = try fixture.project([first, rest, reentry], at: 15, plans: [plan])

        #expect(result.actualFocusSeconds == 10)
        #expect(result.guidedRestSeconds == 5)
        #expect(result.plannedFocusSeconds == 20)
        #expect(result.focusPercentage == 50)
        #expect(result.excludedExecutionIDs.isEmpty)
    }

    @Test("All six states retain coverage but only Focus, Rest and Away supply their proper numerators")
    func sixStatesAndTemporaryExecutions() throws {
        let fixture = try GoalsProjectionFixture()
        let kinds: [M3ActualKind] = [.focus, .rest, .idle, .away, .unavailable, .unknown]
        let actuals = kinds.enumerated().map { index, kind in
            fixture.actual(kind, from: Double(index * 10), to: Double((index + 1) * 10))
        }
        let result = try fixture.project(actuals, at: 60)

        #expect(result.actualFocusSeconds == 10)
        #expect(result.guidedRestSeconds == 10)
        #expect(result.awaySeconds == 10)
        #expect(result.restCreditSeconds == 20)
        #expect(result.excludedExecutionIDs.isEmpty)
        for (kind, actual) in zip(kinds, actuals) {
            let reasonKind: M3TodayGoalsSummaryReason.Kind?
            switch kind {
            case .focus: reasonKind = .temporaryFocus
            case .rest: reasonKind = .temporaryRest
            case .away: reasonKind = .awayCredit
            case .unavailable: reasonKind = .unavailable
            case .unknown: reasonKind = .unknown
            case .idle: reasonKind = nil
            }
            if let reasonKind {
                #expect(result.summaryReasons.contains {
                    $0.kind == reasonKind && $0.executionID == actual.executionID && $0.occurrenceID == nil
                })
            }
        }
    }

    @Test("Sub-five-second non-execution states remain covered and short Away remains credited")
    func shortNonExecutionStatesKeepCoverage() throws {
        let fixture = try GoalsProjectionFixture()
        let kinds: [M3ActualKind] = [.idle, .away, .unavailable, .unknown]
        let actuals = kinds.enumerated().map { index, kind in
            fixture.actual(kind, from: Double(index), to: Double(index + 1))
        }
        let result = try fixture.project(actuals, at: 4)

        #expect(result.actualFocusSeconds == 0 && result.guidedRestSeconds == 0)
        #expect(result.awaySeconds == 1 && result.restCreditSeconds == 1)
        #expect(result.excludedExecutionIDs.isEmpty)
    }

    @Test("An effective future-unstarted plan edit changes only the denominator, preserving historical Actual")
    func futureEffectivePlanChangesOnlyDenominator() throws {
        let fixture = try GoalsProjectionFixture()
        let historicalPlan = fixture.plan(.focus, from: 0, to: 30)
        let futurePlan = fixture.plan(.rest, from: 60, to: 120)
        let replacement = M3PlannedOccurrence(occurrenceID: futurePlan.occurrenceID,
            dateKey: futurePlan.dateKey, planRevision: futurePlan.planRevision + 1,
            kind: .rest, startsAt: futurePlan.startsAt, endsAt: fixture.at(180),
            anchorTimeZoneIdentifier: futurePlan.anchorTimeZoneIdentifier)
        let actual = fixture.actual(.focus, from: 0, to: 10, occurrenceID: historicalPlan.occurrenceID)
        let beforeSnapshot = GoalsProjectionFixture.snapshot([actual], plans: [historicalPlan, futurePlan])
        let afterSnapshot = GoalsProjectionFixture.snapshot([actual], plans: [historicalPlan, replacement])
        let before = try M3TodayGoalsProjector.project(snapshot: beforeSnapshot, day: fixture.day,
                                                       observedAt: fixture.at(10))
        let after = try M3TodayGoalsProjector.project(snapshot: afterSnapshot, day: fixture.day,
                                                      observedAt: fixture.at(10))

        #expect(beforeSnapshot.actualIntervals == afterSnapshot.actualIntervals)
        #expect(before.day == after.day && before.observedAt == after.observedAt)
        #expect(before.plannedFocusSeconds == after.plannedFocusSeconds)
        #expect(before.plannedRestSeconds == 60 && after.plannedRestSeconds == 120)
        #expect(before.actualFocusSeconds == after.actualFocusSeconds)
        #expect(before.guidedRestSeconds == after.guidedRestSeconds && before.awaySeconds == after.awaySeconds)
        #expect(before.excludedExecutionIDs == after.excludedExecutionIDs)
        #expect(before.summaryReasons == after.summaryReasons)
    }

    @Test("Linked overnight lifecycle and overlapping source timestamps contribute only each owned daily Workday slice")
    func overnightLifecycleCountsDailyActualOnly() throws {
        let first = try GoalsProjectionFixture(dateKey: "2026-10-02")
        let second = try GoalsProjectionFixture(dateKey: "2026-10-03")
        let awayStarted = first.at(8.5 * 3_600)
        let awayEnded = second.at(0.5 * 3_600)
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: awayStarted,
                                            endedAt: awayEnded, reasonCode: "away.locked")
        let evidence = try JSONEncoder().encode(M3AwayActualEvidence(
            lifecycleIntervalID: lifecycle.intervalID, activeReasons: [.locked], signalAt: awayStarted))
        func dailyActual(_ fixture: GoalsProjectionFixture) -> M3ActualInterval {
            M3ActualInterval(executionID: UUID(), kind: .away, startedAt: awayStarted, endedAt: awayEnded,
                plannedOccurrenceID: nil, reasonCode: "away.locked", evidencePayload: evidence,
                workdaySnapshot: fixture.workday)
        }
        let firstAway = dailyActual(first)
        let secondAway = dailyActual(second)
        let snapshot = GoalsProjectionFixture.snapshot(
            [first.actual(.idle, from: 0, to: 8.5 * 3_600), firstAway, secondAway],
            plans: [first.plan(.rest, from: 0, to: 3_600), second.plan(.rest, from: 0, to: 1_800)],
            lifecycle: [lifecycle])
        let previous = try M3TodayGoalsProjector.project(snapshot: snapshot, day: first.day, observedAt: awayEnded)
        let next = try M3TodayGoalsProjector.project(snapshot: snapshot, day: second.day, observedAt: awayEnded)

        #expect(previous.awaySeconds == 1_800 && next.awaySeconds == 1_800)
        #expect(previous.restCreditSeconds == 1_800 && next.restCreditSeconds == 1_800)
        #expect(previous.restPercentage == 50 && next.restPercentage == 100)
        #expect(previous.guidedRestSeconds == 0 && next.guidedRestSeconds == 0)
        #expect(previous.summaryReasons.contains { $0.kind == .awayCredit && $0.executionID == firstAway.executionID })
        #expect(next.summaryReasons.contains { $0.kind == .awayCredit && $0.executionID == secondAway.executionID })
        #expect(!previous.summaryReasons.contains { $0.executionID == secondAway.executionID })
        #expect(!next.summaryReasons.contains { $0.executionID == firstAway.executionID })
    }

    @Test("Both DST transition days use absolute elapsed seconds, including a source ending exactly at midnight")
    func daylightSavingUsesAbsoluteDuration() throws {
        for (dateKey, hours) in [("2026-03-08", 23.0), ("2026-11-01", 25.0)] {
            let fixture = try GoalsProjectionFixture(dateKey: dateKey, timeZone: "America/New_York", fullDay: true)
            let elapsed = fixture.day.end.timeIntervalSince(fixture.day.start)
            let plan = fixture.plan(.focus, from: 0, to: elapsed)
            let actual = fixture.actual(.focus, from: 0, to: elapsed, occurrenceID: plan.occurrenceID)
            let result = try fixture.project([actual], at: elapsed, plans: [plan])

            #expect(elapsed == hours * 3_600)
            #expect(result.plannedFocusSeconds == hours * 3_600)
            #expect(result.actualFocusSeconds == hours * 3_600)
            #expect(result.focusPercentage == 100)
            #expect(actual.endedAt == fixture.day.end)
        }
    }

    @Test("Focus and Rest ending or starting at midnight belong independently to their anchor-zone dates")
    func midnightOwnershipIsExclusive() throws {
        let first = try GoalsProjectionFixture(dateKey: "2026-10-02", startHour: 23, endHour: 24)
        let second = try GoalsProjectionFixture(dateKey: "2026-10-03", startHour: 0, endHour: 1)
        let focusPlan = first.plan(.focus, from: 0, to: 3_600)
        let restPlan = second.plan(.rest, from: 0, to: 3_600)
        let focus = first.actual(.focus, from: 0, to: 3_600, occurrenceID: focusPlan.occurrenceID)
        let rest = second.actual(.rest, from: 0, to: 3_600, occurrenceID: restPlan.occurrenceID)
        let snapshot = GoalsProjectionFixture.snapshot([focus, rest], plans: [focusPlan, restPlan])
        let previous = try M3TodayGoalsProjector.project(snapshot: snapshot, day: first.day,
                                                          observedAt: second.workday.endsAt)
        let next = try M3TodayGoalsProjector.project(snapshot: snapshot, day: second.day,
                                                      observedAt: second.workday.endsAt)

        #expect(focus.endedAt == rest.startedAt)
        #expect(previous.actualFocusSeconds == 3_600 && previous.guidedRestSeconds == 0)
        #expect(next.actualFocusSeconds == 0 && next.guidedRestSeconds == 3_600)
        #expect(previous.plannedFocusSeconds == 3_600 && previous.plannedRestSeconds == 0)
        #expect(next.plannedFocusSeconds == 0 && next.plannedRestSeconds == 3_600)
        #expect(previous.focusPercentage == 100 && previous.restPercentage == nil)
        #expect(next.focusPercentage == nil && next.restPercentage == 100)
    }

    @Test("Stale open Focus and Rest fail at unresolved Workday or civil-day boundaries")
    func staleOpenExecutionsFailHonestly() throws {
        for fullDay in [false, true] {
            let fixture = try GoalsProjectionFixture(fullDay: fullDay)
            let elapsed = fixture.workday.endsAt.timeIntervalSince(fixture.workday.startsAt)
            for kind in [M3ActualKind.focus, .rest] {
                let actual = fixture.actual(kind, from: 0, to: nil)
                #expect(throws: M3TodayGoalsError.unresolvedBoundary) {
                    try fixture.project([actual], at: elapsed + 1)
                }
                #expect(actual.endedAt == nil)
            }
        }
    }

    @Test("An open Away lifecycle may outlive the Workday while credit remains bounded to that Workday")
    func openLifecycleIsBoundedWithoutSyntheticClosure() throws {
        let fixture = try GoalsProjectionFixture()
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: fixture.at(-60),
                                            endedAt: nil, reasonCode: "away.locked")
        let evidence = try JSONEncoder().encode(M3AwayActualEvidence(lifecycleIntervalID: lifecycle.intervalID,
            activeReasons: [.locked], signalAt: fixture.at(-60)))
        let actual = fixture.actual(.away, from: -60, to: nil, reason: "away.locked", evidence: evidence)
        let result = try fixture.project([actual], at: 9 * 3_600 + 60, lifecycle: [lifecycle])

        #expect(result.awaySeconds == 9 * 3_600)
        #expect(result.restCreditSeconds == 9 * 3_600)
        #expect(actual.endedAt == nil && lifecycle.endedAt == nil)
    }

    @Test("An explicitly untracked empty day stays empty without materializing raw lifecycle evidence")
    func untrackedDayIsExplicitlyEmpty() throws {
        let day = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "America/Vancouver", workday: nil)
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: day.start,
                                            endedAt: day.end, reasonCode: "away.locked")
        let result = try M3TodayGoalsProjector.project(
            snapshot: GoalsProjectionFixture.snapshot([], lifecycle: [lifecycle]), day: day, observedAt: day.end)

        #expect(result.day.workday == nil)
        #expect(result.plannedFocusSeconds == 0 && result.plannedRestSeconds == 0)
        #expect(result.actualFocusSeconds == 0 && result.guidedRestSeconds == 0 && result.awaySeconds == 0)
        #expect(result.focusPercentage == nil && result.restPercentage == nil)
        #expect(result.summaryReasons.isEmpty)
    }

    @Test("Duplicate identities, conflicting overlaps and multiple opens cannot produce totals")
    func conflictingActualFails() throws {
        let fixture = try GoalsProjectionFixture()
        let duplicateID = UUID()
        let cases = [
            [fixture.actual(.focus, from: 0, to: 10, id: duplicateID),
             fixture.actual(.focus, from: 10, to: 20, id: duplicateID)],
            [fixture.actual(.focus, from: 0, to: 15), fixture.actual(.rest, from: 10, to: 20)],
            [fixture.actual(.focus, from: 0, to: nil), fixture.actual(.rest, from: 10, to: nil)]
        ]
        for actuals in cases {
            #expect(throws: M3TodayGoalsError.invalidSnapshot) {
                try fixture.project(actuals, at: 20)
            }
        }
    }

    @Test("Invalid or future Actual timestamps fail instead of silently clipping into the past")
    func invalidAndFutureActualFails() throws {
        let fixture = try GoalsProjectionFixture()
        for actual in [fixture.actual(.focus, from: 0, to: 11), fixture.actual(.rest, from: 11, to: nil)] {
            #expect(throws: M3TodayGoalsError.futureActual) {
                try fixture.project([actual], at: 10)
            }
        }
        for actual in [fixture.actual(.focus, from: 0, to: 0), fixture.actual(.focus, from: 5, to: 4),
                       fixture.actual(.rest, from: 0, to: .infinity)] {
            #expect(throws: M3TodayGoalsError.invalidSnapshot) {
                try fixture.project([actual], at: 10)
            }
        }
        #expect(throws: M3TodayGoalsError.invalidSnapshot) {
            try fixture.project([], at: .nan)
        }
    }

    @Test("Missing or conflicting immutable Workday evidence cannot fall back to current settings")
    func missingAndConflictingWorkdayFail() throws {
        let fixture = try GoalsProjectionFixture()
        let missing = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: fixture.at(0),
            endedAt: fixture.at(10), plannedOccurrenceID: nil, reasonCode: "test.recorded")
        #expect(throws: M3TodayGoalsError.missingWorkday) {
            try fixture.project([missing], at: 10)
        }
        let changed = M3WorkdaySnapshot(ruleID: fixture.workday.ruleID,
            ruleRevision: fixture.workday.ruleRevision + 1, localDayKey: fixture.workday.localDayKey,
            startsAt: fixture.workday.startsAt, endsAt: fixture.workday.endsAt,
            timeZoneIdentifier: fixture.workday.timeZoneIdentifier)
        let conflicting = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: fixture.at(0),
            endedAt: fixture.at(10), plannedOccurrenceID: nil, reasonCode: "test.recorded", workdaySnapshot: changed)
        #expect(throws: M3TodayGoalsError.inconsistentWorkday) {
            try fixture.project([conflicting], at: 10)
        }
    }

    @Test("Closed Focus and Rest may start before Workday but must remain in their owned civil day")
    func executionCannotCrossItsCivilDay() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3ActualKind.focus, .rest] {
            let actual = M3ActualInterval(executionID: UUID(), kind: kind,
                startedAt: fixture.day.start.addingTimeInterval(-1), endedAt: fixture.at(10),
                plannedOccurrenceID: nil, reasonCode: "test.recorded", workdaySnapshot: fixture.workday)
            #expect(throws: M3TodayGoalsError.inconsistentWorkday) {
                try fixture.project([actual], at: 10)
            }
        }
    }

    @Test("Unexplained prefix, middle or trailing time fails even when surrounding executions qualify")
    func incompleteCoverageFails() throws {
        let fixture = try GoalsProjectionFixture()
        let cases = [
            [fixture.actual(.focus, from: 1, to: 30)],
            [fixture.actual(.focus, from: 0, to: 10), fixture.actual(.rest, from: 11, to: 30)],
            [fixture.actual(.focus, from: 0, to: 29)],
            []
        ]
        for actuals in cases {
            #expect(throws: M3TodayGoalsError.incompleteCoverage) {
                try fixture.project(actuals, at: 30)
            }
        }
    }

    @Test("Duplicate or overlapping effective plans and mislabeled civil dates fail without guessing a denominator")
    func invalidEffectivePlansFail() throws {
        let fixture = try GoalsProjectionFixture()
        let first = fixture.plan(.focus, from: 0, to: 20)
        let actual = fixture.actual(.idle, from: 0, to: 10)
        for plans in [[first, first], [first, fixture.plan(.rest, from: 10, to: 30)]] {
            #expect(throws: M3TodayGoalsError.invalidSnapshot) {
                try fixture.project([actual], at: 10, plans: plans)
            }
        }
        let wrongDate = M3PlannedOccurrence(occurrenceID: UUID(), dateKey: "2026-10-03", planRevision: 1,
            kind: .rest, startsAt: fixture.at(0), endsAt: fixture.at(20),
            anchorTimeZoneIdentifier: fixture.day.timeZoneIdentifier)
        #expect(throws: M3TodayGoalsError.inconsistentWorkday) {
            try fixture.project([actual], at: 10, plans: [wrongDate])
        }
    }

    @Test("Recognized Away reasons require valid typed evidence and exactly one matching lifecycle")
    func corruptAwayEvidenceFails() throws {
        let fixture = try GoalsProjectionFixture()
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: .away, startedAt: fixture.at(0),
                                            endedAt: fixture.at(10), reasonCode: "away.locked")
        let valid = try JSONEncoder().encode(M3AwayActualEvidence(lifecycleIntervalID: lifecycle.intervalID,
            activeReasons: [.locked], signalAt: fixture.at(0)))
        let orphan = try JSONEncoder().encode(M3AwayActualEvidence(lifecycleIntervalID: UUID(),
            activeReasons: [.locked], signalAt: fixture.at(0)))
        let futureSignal = try JSONEncoder().encode(M3AwayActualEvidence(lifecycleIntervalID: lifecycle.intervalID,
            activeReasons: [.locked], signalAt: fixture.at(11)))
        let cases: [(Data?, [M3LifecycleInterval])] = [
            (nil, [lifecycle]), (Data("not-json".utf8), [lifecycle]), (orphan, [lifecycle]),
            (valid, []), (valid, [lifecycle, lifecycle]), (futureSignal, [lifecycle])
        ]
        for (evidence, lifecycles) in cases {
            let actual = fixture.actual(.away, from: 0, to: 10, reason: "away.locked", evidence: evidence)
            #expect(throws: M3TodayGoalsError.invalidEvidence) {
                try fixture.project([actual], at: 10, lifecycle: lifecycles)
            }
        }
    }

    @Test("Corrupt typed action evidence fails rather than supplying a fabricated explanation")
    func corruptActionEvidenceFails() throws {
        let fixture = try GoalsProjectionFixture()
        let event = M3ActionEvent(eventID: UUID(), idempotencyKey: UUID(), occurredAt: fixture.at(10),
                                  kind: M3PendingPayload.eventKind, payload: Data("not-json".utf8))
        #expect(throws: M3TodayGoalsError.invalidEvidence) {
            try fixture.project([fixture.actual(.focus, from: 0, to: 10)], at: 10, events: [event])
        }
    }

    @Test("Started, Skipped and Expired outcomes require their retained Pending generation to be closed")
    func pendingOutcomeRequiresClosedGeneration() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3AskFirstOutcomeKind.started, .skipped, .expiredNoResponse] {
            let resolvedAt: TimeInterval = kind == .expiredNoResponse ? 20 : 10
            let awaiting = try fixture.pendingOutcomeSnapshot(status: .awaitingDecision, kind: kind,
                                                               resolvedAt: resolvedAt)
            #expect(throws: M3TodayGoalsError.invalidEvidence) {
                try M3TodayGoalsProjector.project(snapshot: awaiting, day: fixture.day, observedAt: fixture.at(30))
            }
            let closed = try fixture.pendingOutcomeSnapshot(status: .closed, kind: kind, resolvedAt: resolvedAt)
            let result = try M3TodayGoalsProjector.project(snapshot: closed, day: fixture.day,
                                                           observedAt: fixture.at(30))
            #expect(result.plannedRestSeconds == 15)
            #expect(result.guidedRestSeconds == (kind == .started ? 20 : 0))
            if kind == .expiredNoResponse {
                #expect(result.summaryReasons.contains { $0.kind == .expiredNoResponse })
                #expect(!result.summaryReasons.contains { $0.kind == .missedNoResponse })
            }
        }
    }

    @Test("A Started outcome without its bound target Actual execution cannot explain a completed transition")
    func pendingStartedOutcomeRequiresRecordedTargetExecution() throws {
        let fixture = try GoalsProjectionFixture()
        let snapshot = try fixture.pendingOutcomeSnapshot(status: .closed, kind: .started,
                                                           resolvedAt: 10, includeStartedActual: false)
        #expect(throws: M3TodayGoalsError.invalidEvidence) {
            try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(30))
        }
    }

    @Test("Started and Skipped outcomes must resolve strictly before their target occurrence ends")
    func pendingUserOutcomeCannotResolveAtOrAfterTargetEnd() throws {
        let fixture = try GoalsProjectionFixture()
        for kind in [M3AskFirstOutcomeKind.started, .skipped] {
            for resolvedAt in [20.0, 21.0] {
                let snapshot = try fixture.pendingOutcomeSnapshot(status: .closed, kind: kind,
                                                                   resolvedAt: resolvedAt)
                #expect(throws: M3TodayGoalsError.invalidEvidence) {
                    try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(30))
                }
            }
        }
    }

    @Test("An Expired outcome must resolve exactly at its target occurrence end")
    func pendingExpiryRequiresExactTargetEnd() throws {
        let fixture = try GoalsProjectionFixture()
        for resolvedAt in [19.0, 21.0] {
            let snapshot = try fixture.pendingOutcomeSnapshot(status: .closed, kind: .expiredNoResponse,
                                                               resolvedAt: resolvedAt)
            #expect(throws: M3TodayGoalsError.invalidEvidence) {
                try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(30))
            }
        }
    }

    @Test("An unresolved or Away-interrupted Protected state cannot coexist with a finalized skipped winner")
    func protectedUnresolvedPhasesRejectFinalizedWinner() throws {
        let fixture = try GoalsProjectionFixture()
        for phase in [M3ProtectedRestPhase.delayed, .suppressionLocked, .interruptedByAway] {
            let snapshot = try fixture.protectedSnapshot(phase: phase, includeSkippedWinner: true)
            #expect(throws: M3TodayGoalsError.invalidEvidence) {
                try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(30))
            }
        }
    }

    @Test("A resolved Protected state without its Protected outcome remains unavailable")
    func protectedResolvedPhaseRequiresFinalizedWinner() throws {
        let fixture = try GoalsProjectionFixture()
        let snapshot = try fixture.protectedSnapshot(phase: .resolved, includeSkippedWinner: false)
        #expect(throws: M3TodayGoalsError.invalidEvidence) {
            try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(30))
        }
    }

    #if DEBUG
    @Test("A17 Unknown and Unavailable gaps require a matching checkpoint Workday and bounded-gap reason")
    func a17RecoveryUsesOwnedCheckpointEvidence() throws {
        let fixture = try GoalsProjectionFixture()
        let historical = A17HistoricalDaySnapshot(id: UUID(), workday: fixture.workday)
        let cases: [(M3ActualKind, A17EvidenceClass, A17EvidenceReason)] = [
            (.unknown, .unknown, .missingMarker),
            (.unknown, .unknown, .processReopenedWithoutCleanMarker),
            (.unknown, .unknown, .malformedMarker),
            (.unavailable, .unavailable, .cleanExit),
            (.unavailable, .unavailable, .logout),
            (.unavailable, .unavailable, .knownShutdown)
        ]
        for (kind, classification, reason) in cases {
            let snapshot = try fixture.recoverySnapshot(kind: kind, classification: classification,
                reason: reason, historicalDays: [historical])
            let result = try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day,
                                                           observedAt: fixture.at(10))
            let actual = try #require(snapshot.actualIntervals.first)
            let checkpoint = try #require(snapshot.actionEvents.first)
            let lifecycle = try #require(snapshot.lifecycleIntervals.first)
            let explanation = try #require(result.summaryReasons.first {
                $0.kind == (kind == .unknown ? .unknown : .unavailable)
            })

            #expect(result.actualFocusSeconds == 0 && result.guidedRestSeconds == 0 && result.awaySeconds == 0)
            #expect(explanation.executionID == actual.executionID)
            #expect(Set(explanation.evidenceIDs) == Set([checkpoint.eventID, lifecycle.intervalID]))
            #expect(result.excludedExecutionIDs.isEmpty)
        }
    }

    @Test("A17 cannot claim a gap from an empty, different or revised checkpoint Workday")
    func a17MissingOrConflictingCheckpointOwnershipFails() throws {
        let fixture = try GoalsProjectionFixture()
        let anotherDay = try GoalsProjectionFixture(dateKey: "2026-10-03")
        let revised = M3WorkdaySnapshot(ruleID: fixture.workday.ruleID,
            ruleRevision: fixture.workday.ruleRevision + 1, localDayKey: fixture.workday.localDayKey,
            startsAt: fixture.workday.startsAt, endsAt: fixture.workday.endsAt,
            timeZoneIdentifier: fixture.workday.timeZoneIdentifier)
        let histories: [[A17HistoricalDaySnapshot]] = [
            [], [.init(id: UUID(), workday: anotherDay.workday)], [.init(id: UUID(), workday: revised)]
        ]
        for history in histories {
            let snapshot = try fixture.recoverySnapshot(kind: .unknown, classification: .unknown,
                reason: .missingMarker, historicalDays: history)
            #expect(throws: M3TodayGoalsError.invalidEvidence) {
                try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(10))
            }
        }
    }

    @Test("A17 rejects corrupt evidence and a classification that contradicts its recorded reason")
    func a17CorruptOrContradictoryEvidenceFails() throws {
        let fixture = try GoalsProjectionFixture()
        let historical = A17HistoricalDaySnapshot(id: UUID(), workday: fixture.workday)
        let cases: [(M3ActualKind, A17EvidenceClass, A17EvidenceReason, Bool)] = [
            (.unknown, .unknown, .incoherentMarker, false),
            (.unknown, .unknown, .cleanExit, false),
            (.unavailable, .unavailable, .missingMarker, false),
            (.unknown, .unknown, .missingMarker, true)
        ]
        for (kind, classification, reason, corrupt) in cases {
            let snapshot = try fixture.recoverySnapshot(kind: kind, classification: classification,
                reason: reason, historicalDays: [historical], corruptEvidence: corrupt)
            #expect(throws: M3TodayGoalsError.invalidEvidence) {
                try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(10))
            }
        }
    }
    #endif

    @Test("Repeated projection is deterministic and byte-preserving; a new observation never mutates the old result")
    func detachedProjectionPreservesSnapshot() throws {
        let fixture = try GoalsProjectionFixture()
        let actual = fixture.actual(.focus, from: 0, to: nil)
        let snapshot = GoalsProjectionFixture.snapshot([actual], plans: [fixture.plan(.focus, from: 0, to: 60)])
        let original = snapshot
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let originalBytes = try encoder.encode(snapshot)
        let first = try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day, observedAt: fixture.at(10))
        for _ in 0..<3 {
            let repeated = try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day,
                                                             observedAt: fixture.at(10))
            #expect(repeated == first)
        }
        let refreshed = try M3TodayGoalsProjector.project(snapshot: snapshot, day: fixture.day,
                                                          observedAt: fixture.at(11))

        #expect(snapshot == original)
        #expect(try encoder.encode(snapshot) == originalBytes)
        #expect(snapshot.actualIntervals.first?.endedAt == nil)
        #expect(first.actualFocusSeconds == 10 && first.observedAt == fixture.at(10))
        #expect(refreshed.actualFocusSeconds == 11 && refreshed.observedAt == fixture.at(11))
        #expect(first.plannedFocusSeconds == refreshed.plannedFocusSeconds)
    }
}

private struct GoalsProjectionFixture {
    let workday: M3WorkdaySnapshot
    let day: M3TodayTimelineDay

    init(dateKey: String = "2026-10-02", timeZone: String = "America/Vancouver",
         startHour: Double = 9, endHour: Double = 18, fullDay: Bool = false) throws {
        let civil = try M3TodayTimelineDay(dateKey: dateKey, timeZoneIdentifier: timeZone, workday: nil)
        workday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 8, localDayKey: civil.dateKey,
            startsAt: fullDay ? civil.start : civil.start.addingTimeInterval(startHour * 3_600),
            endsAt: fullDay ? civil.end : civil.start.addingTimeInterval(endHour * 3_600),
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
                 events: [M3ActionEvent] = []) throws -> M3TodayGoalsProjection {
        try M3TodayGoalsProjector.project(
            snapshot: Self.snapshot(actuals, plans: plans, lifecycle: lifecycle, events: events),
            day: day, observedAt: at(seconds))
    }

    func pendingOutcomeSnapshot(status: M3PendingPayload.Status, kind: M3AskFirstOutcomeKind,
                                resolvedAt: TimeInterval, includeStartedActual: Bool = true) throws -> M3DataSnapshot {
        let plan = plan(.rest, from: 5, to: 20)
        let origin = actual(kind == .expiredNoResponse ? .idle : .focus,
                            from: 0, to: kind == .started && includeStartedActual ? resolvedAt : 30)
        let focusID: UUID? = kind == .expiredNoResponse ? nil : origin.executionID
        let details = M3AskFirstPendingDetails(topology: .asymmetric, targetKind: .rest,
            planRevision: plan.planRevision, occurrenceStartsAt: plan.startsAt, occurrenceEndsAt: plan.endsAt,
            initialBoundary: at(5), retryDelay: .off, continuingFocusExecutionID: focusID)
        let pending = M3PendingPayload(generationID: UUID(), occurrenceID: plan.occurrenceID,
            status: status, revision: 0, createdAt: at(5),
            updatedAt: status == .closed ? at(resolvedAt) : at(5), askFirst: details)
        let outcome = M3AskFirstOutcomeEvent(generationID: pending.generationID, occurrenceID: plan.occurrenceID,
            kind: kind, initialBoundary: at(5), resolvedAt: at(resolvedAt), continuingFocusExecutionID: focusID)
        let pendingID = UUID()
        let outcomeID = UUID()
        let events = [
            M3ActionEvent(eventID: pendingID, idempotencyKey: pendingID, occurredAt: pending.updatedAt,
                kind: M3PendingPayload.eventKind, payload: try JSONEncoder().encode(pending)),
            M3ActionEvent(eventID: outcomeID, idempotencyKey: outcomeID, occurredAt: at(resolvedAt),
                kind: M3AskFirstOutcomeEvent.eventKind, payload: try JSONEncoder().encode(outcome))
        ]
        let actuals = [origin] + (kind == .started && includeStartedActual
            ? [actual(.rest, from: resolvedAt, to: 30, occurrenceID: plan.occurrenceID)] : [])
        return Self.snapshot(actuals, plans: [plan], events: events)
    }

    func protectedSnapshot(phase: M3ProtectedRestPhase, includeSkippedWinner: Bool) throws -> M3DataSnapshot {
        let plan = plan(.rest, from: 5, to: 20)
        let origin = actual(.focus, from: 0, to: phase == .interruptedByAway ? 10 : 30)
        let state = M3ProtectedRestState(generationID: UUID(), revision: 0,
            occurrenceID: plan.occurrenceID, planRevision: plan.planRevision,
            occurrenceStartsAt: plan.startsAt, occurrenceEndsAt: plan.endsAt, workday: workday,
            originExecutionID: origin.executionID, originKind: .focus, strategy: .autoStart,
            firstDelayedAt: at(5), updatedAt: phase == .delayed ? at(5) : at(10),
            protectedBundleIdentifier: "test.protected", protectionReason: "test.recorded", phase: phase)
        let stateID = UUID()
        var events = [M3ActionEvent(eventID: stateID, idempotencyKey: stateID, occurredAt: state.updatedAt,
            kind: M3ProtectedRestState.eventKind, payload: try JSONEncoder().encode(state))]
        if includeSkippedWinner {
            let pending = M3PendingPayload(generationID: state.generationID, occurrenceID: plan.occurrenceID,
                status: .closed, revision: 0, createdAt: at(5), updatedAt: at(10),
                askFirst: .init(topology: .asymmetric, targetKind: .rest, planRevision: plan.planRevision,
                    occurrenceStartsAt: plan.startsAt, occurrenceEndsAt: plan.endsAt, initialBoundary: at(5),
                    retryDelay: .off, continuingFocusExecutionID: origin.executionID))
            let pendingID = UUID()
            events.append(M3ActionEvent(eventID: pendingID, idempotencyKey: pendingID, occurredAt: at(10),
                kind: M3PendingPayload.eventKind, payload: try JSONEncoder().encode(pending)))
            let outcome = M3AskFirstOutcomeEvent(generationID: state.generationID, occurrenceID: plan.occurrenceID,
                kind: .skipped, initialBoundary: at(5), resolvedAt: at(10),
                continuingFocusExecutionID: origin.executionID)
            let outcomeID = UUID()
            events.append(M3ActionEvent(eventID: outcomeID, idempotencyKey: outcomeID, occurredAt: at(10),
                kind: M3AskFirstOutcomeEvent.eventKind, payload: try JSONEncoder().encode(outcome)))
        }
        let actuals = [origin] + (phase == .interruptedByAway ? [actual(.away, from: 10, to: 30)] : [])
        return Self.snapshot(actuals, plans: [plan], events: events)
    }

    #if DEBUG
    func recoverySnapshot(kind: M3ActualKind, classification: A17EvidenceClass, reason: A17EvidenceReason,
                          historicalDays: [A17HistoricalDaySnapshot], corruptEvidence: Bool = false) throws -> M3DataSnapshot {
        let checkpoint = A17LastValidCheckpoint(id: UUID(), sessionID: UUID(), at: at(0),
            openExecutionID: nil, openKind: nil, historicalDays: historicalDays)
        let encoder = JSONEncoder()
        let evidence: Data
        if corruptEvidence {
            evidence = Data("not-json".utf8)
        } else {
            evidence = try encoder.encode(A17RecoverySegmentEvidence(version: 1, checkpointID: checkpoint.id,
                                                                      classification: classification, reason: reason))
        }
        let reasonCode = kind == .unknown ? "a17.lifecycle.unknown" : "a17.lifecycle.unavailable"
        let lifecycle = M3LifecycleInterval(intervalID: UUID(), kind: kind == .unknown ? .unknown : .unavailable,
            startedAt: at(0), endedAt: at(10), reasonCode: reasonCode, evidencePayload: evidence)
        let event = M3ActionEvent(eventID: checkpoint.id, idempotencyKey: checkpoint.id,
            occurredAt: checkpoint.at, kind: A17LifecycleEventKind.checkpoint, payload: try encoder.encode(checkpoint))
        return Self.snapshot([actual(kind, from: 0, to: 10, reason: reasonCode, evidence: evidence)],
                             lifecycle: [lifecycle], events: [event])
    }
    #endif

    static func snapshot(_ actuals: [M3ActualInterval], plans: [M3PlannedOccurrence] = [],
                         lifecycle: [M3LifecycleInterval] = [], events: [M3ActionEvent] = []) -> M3DataSnapshot {
        M3DataSnapshot(plannedOccurrences: plans, actualIntervals: actuals, runtime: nil, quarantine: [],
                       lifecycleIntervals: lifecycle, actionEvents: events)
    }
}
