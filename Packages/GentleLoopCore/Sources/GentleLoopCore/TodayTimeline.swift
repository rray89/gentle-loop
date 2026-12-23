import Foundation

public enum TimelineLane: String, Equatable, Hashable, Sendable {
    case planned
    case observed
}

public enum TimelineCategory: String, CaseIterable, Equatable, Hashable, Sendable {
    case plannedFocus
    case plannedRest
    case activeUse
    case breakScreenVisible
    case away
    case unknown
}

public enum TimelineDisposition: String, Equatable, Hashable, Sendable {
    case elapsed
    case scheduled
}

public enum ObservedCoverage: Equatable, Sendable {
    /// Preview or incremental data may leave intentional gaps.
    case partial

    /// Base buckets must exactly partition axis start through the boundary.
    case complete
}

public struct TimelineSegment: Equatable, Identifiable, Sendable {
    public let id: String
    public let lane: TimelineLane
    public let category: TimelineCategory
    public let start: Date
    public let end: Date
    public let disposition: TimelineDisposition

    public init(
        id: String,
        lane: TimelineLane,
        category: TimelineCategory,
        start: Date,
        end: Date,
        disposition: TimelineDisposition
    ) {
        self.id = id
        self.lane = lane
        self.category = category
        self.start = start
        self.end = end
        self.disposition = disposition
    }
}

public struct TimelineFrame: Equatable, Sendable {
    public let start: Double
    public let width: Double

    public init(start: Double, width: Double) {
        self.start = start
        self.width = width
    }
}

public enum TodayTimelineError: Error, Equatable {
    case invalidAxis
    case invalidObservationBoundary
    case invalidSegment(String)
    case duplicateSegmentID(String)
    case invalidClassification(String)
    case observedExtendsPastBoundary(String)
    case overlappingSegments(TimelineLane)
    case incompleteObservedCoverage
}

public struct TodayTimeline: Equatable, Sendable {
    public let axisStart: Date
    public let axisEnd: Date
    public let observationBoundary: Date
    public let observedCoverage: ObservedCoverage
    public let allSegments: [TimelineSegment]

    public init(
        axisStart: Date,
        axisEnd: Date,
        observationBoundary: Date,
        observedCoverage: ObservedCoverage = .partial,
        segments: [TimelineSegment]
    ) throws {
        guard axisStart < axisEnd else {
            throw TodayTimelineError.invalidAxis
        }
        guard observationBoundary >= axisStart, observationBoundary <= axisEnd else {
            throw TodayTimelineError.invalidObservationBoundary
        }

        var segmentIDs = Set<String>()
        for segment in segments {
            guard segmentIDs.insert(segment.id).inserted else {
                throw TodayTimelineError.duplicateSegmentID(segment.id)
            }
            guard segment.hasValidClassification else {
                throw TodayTimelineError.invalidClassification(segment.id)
            }
            guard
                segment.start < segment.end,
                segment.start >= axisStart,
                segment.end <= axisEnd
            else {
                throw TodayTimelineError.invalidSegment(segment.id)
            }
            if segment.lane == .observed, segment.end > observationBoundary {
                throw TodayTimelineError.observedExtendsPastBoundary(segment.id)
            }
        }

        for lane in [TimelineLane.planned, .observed] {
            let laneSegments = segments
                .filter { $0.lane == lane }
                .sorted { $0.start < $1.start }
            for pair in zip(laneSegments, laneSegments.dropFirst()) {
                if pair.1.start < pair.0.end {
                    throw TodayTimelineError.overlappingSegments(lane)
                }
            }
        }

        if observedCoverage == .complete {
            let observedSegments = segments
                .filter { $0.lane == .observed }
                .sorted { $0.start < $1.start }
            if observationBoundary == axisStart {
                guard observedSegments.isEmpty else {
                    throw TodayTimelineError.incompleteObservedCoverage
                }
            } else {
                guard
                    observedSegments.first?.start == axisStart,
                    observedSegments.last?.end == observationBoundary
                else {
                    throw TodayTimelineError.incompleteObservedCoverage
                }
                for pair in zip(
                    observedSegments,
                    observedSegments.dropFirst()
                ) {
                    guard pair.0.end == pair.1.start else {
                        throw TodayTimelineError.incompleteObservedCoverage
                    }
                }
            }
        }

        self.axisStart = axisStart
        self.axisEnd = axisEnd
        self.observationBoundary = observationBoundary
        self.observedCoverage = observedCoverage
        self.allSegments = segments
    }

    public var elapsedObservedDuration: TimeInterval {
        allSegments
            .filter { $0.lane == .observed && $0.disposition == .elapsed }
            .reduce(0) { total, segment in
                total + segment.end.timeIntervalSince(segment.start)
            }
    }

    public func elapsedDuration(for category: TimelineCategory) -> TimeInterval {
        allSegments
            .filter {
                $0.category == category && $0.disposition == .elapsed
            }
            .reduce(0) { total, segment in
                let clippedEnd = min(segment.end, observationBoundary)
                return total + max(0, clippedEnd.timeIntervalSince(segment.start))
            }
    }

    public func normalizedFrame(forSegmentID id: String) -> TimelineFrame? {
        guard let segment = allSegments.first(where: { $0.id == id }) else {
            return nil
        }
        let axisDuration = axisEnd.timeIntervalSince(axisStart)
        return TimelineFrame(
            start: segment.start.timeIntervalSince(axisStart) / axisDuration,
            width: segment.end.timeIntervalSince(segment.start) / axisDuration
        )
    }

    public func normalizedPosition(of date: Date) -> Double {
        let axisDuration = axisEnd.timeIntervalSince(axisStart)
        let rawPosition = date.timeIntervalSince(axisStart) / axisDuration
        return min(max(rawPosition, 0), 1)
    }

    public func segments(in lane: TimelineLane) -> [TimelineSegment] {
        allSegments.filter { $0.lane == lane }
    }
}

private extension TimelineSegment {
    var hasValidClassification: Bool {
        switch (lane, category, disposition) {
        case
            (.planned, .plannedFocus, .elapsed),
            (.planned, .plannedFocus, .scheduled),
            (.planned, .plannedRest, .elapsed),
            (.planned, .plannedRest, .scheduled),
            (.observed, .activeUse, .elapsed),
            (.observed, .breakScreenVisible, .elapsed),
            (.observed, .away, .elapsed),
            (.observed, .unknown, .elapsed):
            true

        default:
            false
        }
    }
}
