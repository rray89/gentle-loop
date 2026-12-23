import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Today timeline")
struct TodayTimelineTests {
    @Test("Segment identifiers are unique across both lanes")
    func segmentIDsAreUniqueAcrossLanes() {
        #expect(throws: TodayTimelineError.duplicateSegmentID("same-id")) {
            try TodayTimeline(
                axisStart: Date(timeIntervalSince1970: 0),
                axisEnd: Date(timeIntervalSince1970: 10_000),
                observationBoundary: Date(timeIntervalSince1970: 5_000),
                segments: [
                    TimelineSegment(
                        id: "same-id",
                        lane: .planned,
                        category: .plannedFocus,
                        start: Date(timeIntervalSince1970: 0),
                        end: Date(timeIntervalSince1970: 1_000),
                        disposition: .elapsed
                    ),
                    TimelineSegment(
                        id: "same-id",
                        lane: .observed,
                        category: .activeUse,
                        start: Date(timeIntervalSince1970: 1_000),
                        end: Date(timeIntervalSince1970: 2_000),
                        disposition: .elapsed
                    ),
                ]
            )
        }
    }

    @Test("Lane, category, and disposition combinations stay semantically valid")
    func segmentClassificationsAreValid() {
        let invalidSegments = [
            TimelineSegment(
                id: "planned-base-bucket",
                lane: .planned,
                category: .activeUse,
                start: Date(timeIntervalSince1970: 0),
                end: Date(timeIntervalSince1970: 1_000),
                disposition: .elapsed
            ),
            TimelineSegment(
                id: "observed-intent",
                lane: .observed,
                category: .plannedFocus,
                start: Date(timeIntervalSince1970: 0),
                end: Date(timeIntervalSince1970: 1_000),
                disposition: .elapsed
            ),
            TimelineSegment(
                id: "scheduled-observation",
                lane: .observed,
                category: .away,
                start: Date(timeIntervalSince1970: 0),
                end: Date(timeIntervalSince1970: 1_000),
                disposition: .scheduled
            ),
        ]

        for segment in invalidSegments {
            #expect(
                throws: TodayTimelineError.invalidClassification(segment.id)
            ) {
                try TodayTimeline(
                    axisStart: Date(timeIntervalSince1970: 0),
                    axisEnd: Date(timeIntervalSince1970: 10_000),
                    observationBoundary: Date(timeIntervalSince1970: 5_000),
                    segments: [segment]
                )
            }
        }
    }

    @Test("Complete Observed coverage is an exact base-bucket partition")
    func completeObservedCoverageFormsExactPartition() throws {
        let timeline = try TodayTimeline(
            axisStart: Date(timeIntervalSince1970: 0),
            axisEnd: Date(timeIntervalSince1970: 10_000),
            observationBoundary: Date(timeIntervalSince1970: 5_000),
            observedCoverage: .complete,
            segments: [
                TimelineSegment(
                    id: "active",
                    lane: .observed,
                    category: .activeUse,
                    start: Date(timeIntervalSince1970: 0),
                    end: Date(timeIntervalSince1970: 1_000),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "break",
                    lane: .observed,
                    category: .breakScreenVisible,
                    start: Date(timeIntervalSince1970: 1_000),
                    end: Date(timeIntervalSince1970: 2_000),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "away",
                    lane: .observed,
                    category: .away,
                    start: Date(timeIntervalSince1970: 2_000),
                    end: Date(timeIntervalSince1970: 4_000),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "unknown",
                    lane: .observed,
                    category: .unknown,
                    start: Date(timeIntervalSince1970: 4_000),
                    end: Date(timeIntervalSince1970: 5_000),
                    disposition: .elapsed
                ),
            ]
        )

        #expect(timeline.elapsedObservedDuration == 5_000)
    }

    @Test("Complete Observed coverage rejects leading, internal, and trailing gaps")
    func completeObservedCoverageRejectsGaps() {
        let gapCases: [[TimelineSegment]] = [
            [
                TimelineSegment(
                    id: "leading-gap",
                    lane: .observed,
                    category: .activeUse,
                    start: Date(timeIntervalSince1970: 1),
                    end: Date(timeIntervalSince1970: 5_000),
                    disposition: .elapsed
                ),
            ],
            [
                TimelineSegment(
                    id: "before-gap",
                    lane: .observed,
                    category: .activeUse,
                    start: Date(timeIntervalSince1970: 0),
                    end: Date(timeIntervalSince1970: 2_000),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "after-gap",
                    lane: .observed,
                    category: .away,
                    start: Date(timeIntervalSince1970: 2_001),
                    end: Date(timeIntervalSince1970: 5_000),
                    disposition: .elapsed
                ),
            ],
            [
                TimelineSegment(
                    id: "trailing-gap",
                    lane: .observed,
                    category: .unknown,
                    start: Date(timeIntervalSince1970: 0),
                    end: Date(timeIntervalSince1970: 4_999),
                    disposition: .elapsed
                ),
            ],
        ]

        for segments in gapCases {
            #expect(throws: TodayTimelineError.incompleteObservedCoverage) {
                try TodayTimeline(
                    axisStart: Date(timeIntervalSince1970: 0),
                    axisEnd: Date(timeIntervalSince1970: 10_000),
                    observationBoundary: Date(timeIntervalSince1970: 5_000),
                    observedCoverage: .complete,
                    segments: segments
                )
            }
        }
    }

    @Test("Partial Observed fixtures may intentionally contain gaps")
    func partialObservedCoverageAllowsGaps() throws {
        let timeline = try TodayTimeline(
            axisStart: Date(timeIntervalSince1970: 0),
            axisEnd: Date(timeIntervalSince1970: 10_000),
            observationBoundary: Date(timeIntervalSince1970: 5_000),
            observedCoverage: .partial,
            segments: [
                TimelineSegment(
                    id: "known-slice",
                    lane: .observed,
                    category: .activeUse,
                    start: Date(timeIntervalSince1970: 1_000),
                    end: Date(timeIntervalSince1970: 2_000),
                    disposition: .elapsed
                ),
            ]
        )

        #expect(timeline.elapsedObservedDuration == 1_000)
    }

    @Test("Planned and Observed stay separate on one aligned axis")
    func alignedLanesKeepHonestTotals() throws {
        let axisStart = Date(timeIntervalSince1970: 0)
        let observationBoundary = Date(timeIntervalSince1970: 9_000)
        let axisEnd = Date(timeIntervalSince1970: 28_800)
        let timeline = try TodayTimeline(
            axisStart: axisStart,
            axisEnd: axisEnd,
            observationBoundary: observationBoundary,
            segments: [
                TimelineSegment(
                    id: "planned-focus",
                    lane: .planned,
                    category: .plannedFocus,
                    start: axisStart,
                    end: Date(timeIntervalSince1970: 7_200),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "scheduled-rest",
                    lane: .planned,
                    category: .plannedRest,
                    start: Date(timeIntervalSince1970: 21_600),
                    end: Date(timeIntervalSince1970: 23_400),
                    disposition: .scheduled
                ),
                TimelineSegment(
                    id: "active-use",
                    lane: .observed,
                    category: .activeUse,
                    start: axisStart,
                    end: Date(timeIntervalSince1970: 5_400),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "break-screen",
                    lane: .observed,
                    category: .breakScreenVisible,
                    start: Date(timeIntervalSince1970: 5_400),
                    end: Date(timeIntervalSince1970: 7_200),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "away",
                    lane: .observed,
                    category: .away,
                    start: Date(timeIntervalSince1970: 7_200),
                    end: observationBoundary,
                    disposition: .elapsed
                ),
            ]
        )

        #expect(timeline.elapsedDuration(for: .plannedFocus) == 7_200)
        #expect(timeline.elapsedDuration(for: .plannedRest) == 0)
        #expect(timeline.elapsedDuration(for: .activeUse) == 5_400)
        #expect(timeline.elapsedDuration(for: .breakScreenVisible) == 1_800)
        #expect(timeline.elapsedDuration(for: .away) == 1_800)
        #expect(timeline.elapsedObservedDuration == 9_000)

        let activeFrame = timeline.normalizedFrame(forSegmentID: "active-use")
        #expect(activeFrame == TimelineFrame(start: 0, width: 0.1875))
        #expect(timeline.normalizedPosition(of: observationBoundary) == 0.3125)
        #expect(timeline.segments(in: .planned).map(\.id) == [
            "planned-focus",
            "scheduled-rest",
        ])
        #expect(timeline.segments(in: .observed).map(\.id) == [
            "active-use",
            "break-screen",
            "away",
        ])
    }

    @Test("Observed data cannot extend into the future")
    func observedCannotExtendPastBoundary() {
        #expect(throws: TodayTimelineError.self) {
            try TodayTimeline(
                axisStart: Date(timeIntervalSince1970: 0),
                axisEnd: Date(timeIntervalSince1970: 28_800),
                observationBoundary: Date(timeIntervalSince1970: 9_000),
                segments: [
                    TimelineSegment(
                        id: "future-observed",
                        lane: .observed,
                        category: .activeUse,
                        start: Date(timeIntervalSince1970: 8_000),
                        end: Date(timeIntervalSince1970: 10_000),
                        disposition: .elapsed
                    ),
                ]
            )
        }
    }

    @Test("Segments in one lane cannot overlap")
    func sameLaneSegmentsCannotOverlap() {
        #expect(throws: TodayTimelineError.self) {
            try TodayTimeline(
                axisStart: Date(timeIntervalSince1970: 0),
                axisEnd: Date(timeIntervalSince1970: 28_800),
                observationBoundary: Date(timeIntervalSince1970: 9_000),
                segments: [
                    TimelineSegment(
                        id: "first",
                        lane: .planned,
                        category: .plannedFocus,
                        start: Date(timeIntervalSince1970: 0),
                        end: Date(timeIntervalSince1970: 7_200),
                        disposition: .elapsed
                    ),
                    TimelineSegment(
                        id: "overlap",
                        lane: .planned,
                        category: .plannedRest,
                        start: Date(timeIntervalSince1970: 7_000),
                        end: Date(timeIntervalSince1970: 8_000),
                        disposition: .elapsed
                    ),
                ]
            )
        }
    }
}
