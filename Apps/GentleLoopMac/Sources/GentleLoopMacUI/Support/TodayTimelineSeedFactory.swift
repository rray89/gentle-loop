import Foundation

import GentleLoopCore

enum TodayTimelineSeedFactory {
    /// Whether `timeline` carries nothing but an empty axis.
    static func isEmpty(_ timeline: TodayTimeline) -> Bool {
        timeline == (try? empty(
            axisStart: timeline.axisStart,
            axisEnd: timeline.axisEnd,
            at: timeline.observationBoundary
        ))
    }

    static func empty(
        at date: Date,
        timeZone: TimeZone
    ) throws -> TodayTimeline {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.dateComponents(
            [.year, .month, .day],
            from: date
        )
        guard
            let axisStart = calendar.date(from: DateComponents(
                timeZone: timeZone,
                year: day.year,
                month: day.month,
                day: day.day,
                hour: 9
            )),
            let axisEnd = calendar.date(from: DateComponents(
                timeZone: timeZone,
                year: day.year,
                month: day.month,
                day: day.day,
                hour: 17
            ))
        else {
            throw TodayTimelineError.invalidAxis
        }

        return try empty(
            axisStart: axisStart,
            axisEnd: axisEnd,
            at: date
        )
    }

    static func empty(
        axisStart: Date,
        axisEnd: Date,
        at date: Date
    ) throws -> TodayTimeline {
        guard axisStart < axisEnd else {
            throw TodayTimelineError.invalidAxis
        }
        let observationBoundary = min(max(date, axisStart), axisEnd)
        let observedSegments: [TimelineSegment]
        if axisStart < observationBoundary {
            observedSegments = [
                TimelineSegment(
                    id: "observed-unknown-live",
                    lane: .observed,
                    category: .unknown,
                    start: axisStart,
                    end: observationBoundary,
                    disposition: .elapsed
                ),
            ]
        } else {
            observedSegments = []
        }

        return try TodayTimeline(
            axisStart: axisStart,
            axisEnd: axisEnd,
            observationBoundary: observationBoundary,
            observedCoverage: .complete,
            segments: observedSegments
        )
    }
}
