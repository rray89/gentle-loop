import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Timeline presentation")
struct TimelinePresentationTests {
    @Test("The popover summary exposes every observed category")
    func popoverSummaryIsComplete() {
        let summary = TodaySummary(
            activeUseSeconds: 15_660,
            breakScreenSeconds: 2_220,
            awaySeconds: 1_200,
            unknownSeconds: 600
        )

        #expect(TodaySummaryPresentation.components(for: summary) == [
            "Active use 4h 21m",
            "Break screen 37m",
            "Away 20m",
            "Unknown 10m",
        ])
    }

    @Test("The legend covers every timeline category with a distinct symbol")
    func legendIsCompleteWithoutRelyingOnColor() {
        let descriptors = TodayTimelinePresentation.legendDescriptors

        #expect(descriptors.map(\.category) == TimelineCategory.allCases)
        #expect(Set(descriptors.map(\.symbolName)).count == descriptors.count)
    }

    @Test("Axis labels sit on their time and stay inside the axis", arguments: [
        (0.0, 0.0), (0.25, 80.0), (0.5, 180.0), (0.75, 280.0), (1.0, 360.0),
    ])
    func axisLabelsMatchTheLanes(fraction: Double, leading: Double) {
        #expect(TodayTimelinePresentation.axisLabelLeading(
            fraction: fraction,
            labelWidth: 40,
            axisWidth: 400
        ) == CGFloat(leading))
    }

    @Test("Before the first session Today's axis is the saved Workday")
    @MainActor
    func axisFollowsSavedWorkdayBeforeFirstSession() throws {
        // Thursday 1970-01-01 12:00 UTC, with a Workday of 08:30 to 20:00.
        let zone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 43_200)
        var configuration = GentleLoopConfiguration.fresh { UUID() }
        configuration.workdayRules = configuration.workdayRules.map {
            WorkdayRule(
                id: $0.id, revision: 1, weekday: $0.weekday, enabled: true,
                localStartTime: LocalTime(hour: 8, minute: 30),
                localEndTime: LocalTime(hour: 20, minute: 0)
            )
        }
        let scopeID = UUID()
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: zone),
            timeZone: zone,
            clock: {
                ClockReading(
                    wallTime: now,
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID, seconds: 1_000
                    )
                )
            },
            configuration: configuration,
            makeID: UUID.init
        )

        #expect(store.sessionState.currentWorkdayInstanceID == nil)
        #expect(store.timeline.axisStart == Date(timeIntervalSince1970: 8.5 * 3_600))
        #expect(store.timeline.axisEnd == Date(timeIntervalSince1970: 20 * 3_600))
    }

    @Test("Scheduled segments are described honestly outside narrow bars")
    func scheduledSegmentDescription() throws {
        let segment = TimelineSegment(
            id: "rest",
            lane: .planned,
            category: .plannedRest,
            start: Date(timeIntervalSince1970: 10_000),
            end: Date(timeIntervalSince1970: 10_600),
            disposition: .scheduled
        )

        #expect(
            TodayTimelinePresentation.segmentTitle(segment)
                == "Rest · Scheduled"
        )

        let timeline = try TodayTimeline(
            axisStart: Date(timeIntervalSince1970: 0),
            axisEnd: Date(timeIntervalSince1970: 20_000),
            observationBoundary: Date(timeIntervalSince1970: 10_000),
            segments: [segment]
        )
        #expect(
            TodayTimelinePresentation.totalDuration(
                for: .plannedRest,
                in: timeline
            ) == 0
        )
    }

    @Test("Observed timeline merges every lineage segment on the axis")
    func observedTimelineMergesLineages() throws {
        let scopeID = UUID()
        let axisStart = Date(timeIntervalSince1970: 10_000)
        let middle = axisStart.addingTimeInterval(60 * 60)
        let boundary = middle.addingTimeInterval(60 * 60)
        let axisEnd = boundary.addingTimeInterval(60 * 60)
        let logicalID = UUID()
        let first = workday(
            logicalID: logicalID,
            segment: 0,
            start: axisStart,
            end: middle
        )
        let second = workday(
            logicalID: logicalID,
            segment: 1,
            start: middle,
            end: boundary
        )
        let state = SessionState(
            activeIntent: nil,
            automation: .paused(until: .indefinitely),
            completedIntents: [],
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: logicalID,
            workdayInstances: [first, second],
            currentWorkdayInstanceID: second.id,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            presenceTransitions: [
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: first.id,
                    at: axisStart,
                    bucket: .activeUse
                ),
                PresenceTransition(
                    id: UUID(),
                    workdayInstanceID: second.id,
                    at: middle,
                    bucket: .away
                ),
            ],
            commandResultsByID: [:]
        )
        let seed = try TodayTimeline(
            axisStart: axisStart,
            axisEnd: axisEnd,
            observationBoundary: axisStart,
            observedCoverage: .complete,
            segments: []
        )

        let timeline = try TodayTimelineProjector.project(
            seed: seed,
            sessionState: state,
            at: ClockReading(
                wallTime: boundary,
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 0
                )
            )
        )

        #expect(
            timeline.segments(in: .observed).map(\.category)
                == [.activeUse, .away]
        )
        #expect(
            timeline.elapsedDuration(for: .activeUse) == 60 * 60
        )
        #expect(timeline.elapsedDuration(for: .away) == 60 * 60)
    }

    private func workday(
        logicalID: UUID,
        segment: Int,
        start: Date,
        end: Date
    ) -> WorkdayInstance {
        WorkdayInstance(
            id: UUID(),
            logicalWorkdayID: logicalID,
            ruleID: UUID(),
            ruleRevision: 1,
            lineageSegment: segment,
            localDayKey: "2026-07-29",
            startAt: start,
            endAt: end,
            timeZoneIdentifier: "America/Vancouver",
            utcOffsetAtStart: -25_200
        )
    }
}
