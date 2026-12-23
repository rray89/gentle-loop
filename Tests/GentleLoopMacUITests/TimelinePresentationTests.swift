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
