import Foundation

import GentleLoopCore
import GentleLoopDesign

public struct FoundationFixture: Equatable, Sendable {
    public let sessionState: SessionState
    public let timeline: TodayTimeline
    public let ambientSnapshot: AmbientSnapshot

    public init(
        sessionState: SessionState,
        timeline: TodayTimeline,
        ambientSnapshot: AmbientSnapshot
    ) {
        self.sessionState = sessionState
        self.timeline = timeline
        self.ambientSnapshot = ambientSnapshot
    }
}

public enum FoundationFixtureFactory {
    public static func make(
        _ configuration: UIFixtureConfiguration
    ) throws -> FoundationFixture {
        guard let timeZone = TimeZone(
            identifier: configuration.timeZoneIdentifier
        ) else {
            throw UITestConfigurationError.invalidValue(
                configuration.timeZoneIdentifier
            )
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        func localTime(_ hour: Int, _ minute: Int) throws -> Date {
            let day = calendar.dateComponents(
                [.year, .month, .day],
                from: configuration.wallTime
            )
            guard let date = calendar.date(from: DateComponents(
                timeZone: timeZone,
                year: day.year,
                month: day.month,
                day: day.day,
                hour: hour,
                minute: minute
            )) else {
                throw UITestConfigurationError.invalidValue(
                    "\(hour):\(minute)"
                )
            }
            return date
        }

        let workdayStart = try localTime(9, 0)
        let noon = try localTime(12, 0)
        let firstObservedEnd = try localTime(12, 5)
        let breakScreenEnd = try localTime(12, 42)
        let awayEnd = try localTime(13, 2)
        let restStart = try localTime(14, 50)
        let restEnd = try localTime(15, 0)
        let workdayEnd = try localTime(17, 0)

        func continuousReading(at wallTime: Date) -> ContinuousClockReading {
            ContinuousClockReading(
                scopeID: configuration.continuousTime.scopeID,
                seconds: configuration.continuousTime.seconds
                    - configuration.wallTime.timeIntervalSince(wallTime)
            )
        }

        func fixedID(_ value: Int) -> UUID {
            UUID(
                uuidString: String(
                    format:
                        "00000000-0000-0000-0000-%012d",
                    value
                )
            )!
        }

        let currentWorkdayID = fixedID(400)
        let currentLogicalWorkdayID = fixedID(401)
        let currentWorkday = WorkdayInstance(
            id: currentWorkdayID,
            logicalWorkdayID: currentLogicalWorkdayID,
            ruleID: fixedID(402),
            ruleRevision: 2,
            lineageSegment: 0,
            localDayKey: localDayKey(
                workdayStart,
                timeZone: timeZone
            ),
            startAt: workdayStart,
            endAt: workdayEnd,
            timeZoneIdentifier: timeZone.identifier,
            utcOffsetAtStart:
                timeZone.secondsFromGMT(for: workdayStart)
        )
        var historicalWorkdays: [WorkdayInstance] = []
        var historicalTransitions: [PresenceTransition] = []
        var historicalIntents: [CompletedIntent] = []
        for (index, dayOffset) in (-5 ... -1).enumerated() {
            guard
                let start = calendar.date(
                    byAdding: .day,
                    value: dayOffset,
                    to: workdayStart
                ),
                let end = calendar.date(
                    byAdding: .hour,
                    value: 8,
                    to: start
                )
            else {
                throw UITestConfigurationError.invalidValue(
                    "history-day-\(dayOffset)"
                )
            }
            let workdayID = fixedID(410 + index)
            let logicalID = fixedID(420 + index)
            let workday = WorkdayInstance(
                id: workdayID,
                logicalWorkdayID: logicalID,
                ruleID: fixedID(402),
                ruleRevision: 1,
                lineageSegment: 0,
                localDayKey: localDayKey(
                    start,
                    timeZone: timeZone
                ),
                startAt: start,
                endAt: end,
                timeZoneIdentifier: timeZone.identifier,
                utcOffsetAtStart:
                    timeZone.secondsFromGMT(for: start)
            )
            historicalWorkdays.append(workday)

            let awayStart = start.addingTimeInterval(
                TimeInterval((2 * 60 + index * 18) * 60)
            )
            let awayEnd = awayStart.addingTimeInterval(
                TimeInterval((18 + index * 4) * 60)
            )
            let breakStart = start.addingTimeInterval(5.5 * 60 * 60)
            let breakEnd = breakStart.addingTimeInterval(
                TimeInterval((8 + index * 2) * 60)
            )
            historicalTransitions.append(contentsOf: [
                PresenceTransition(
                    id: fixedID(500 + index * 4),
                    workdayInstanceID: workdayID,
                    at: start,
                    bucket: .activeUse
                ),
                PresenceTransition(
                    id: fixedID(501 + index * 4),
                    workdayInstanceID: workdayID,
                    at: awayStart,
                    bucket: .away
                ),
                PresenceTransition(
                    id: fixedID(502 + index * 4),
                    workdayInstanceID: workdayID,
                    at: awayEnd,
                    bucket: .activeUse
                ),
                PresenceTransition(
                    id: fixedID(503 + index * 4),
                    workdayInstanceID: workdayID,
                    at: breakStart,
                    bucket: .breakScreenVisible
                ),
                PresenceTransition(
                    id: fixedID(550 + index),
                    workdayInstanceID: workdayID,
                    at: breakEnd,
                    bucket: .activeUse
                ),
            ])

            let focusStart = start.addingTimeInterval(15 * 60)
            let focusDuration = TimeInterval((40 + index * 5) * 60)
            historicalIntents.append(CompletedIntent(
                intent: Intent(
                    id: fixedID(600 + index),
                    kind: .focus,
                    source: .manual,
                    clockAnchor: IntentClockAnchor(
                        wallStartedAt: focusStart,
                        continuousStartedAt: continuousReading(
                            at: focusStart
                        ),
                        plannedDuration: focusDuration
                    ),
                    workdayInstanceID: workdayID
                ),
                endedAt: focusStart.addingTimeInterval(focusDuration),
                reason: .completed
            ))
        }

        let timeline = try TodayTimeline(
            axisStart: workdayStart,
            axisEnd: workdayEnd,
            observationBoundary: configuration.wallTime,
            observedCoverage: .complete,
            segments: [
                TimelineSegment(
                    id: "scheduled-rest",
                    lane: .planned,
                    category: .plannedRest,
                    start: restStart,
                    end: restEnd,
                    disposition: .scheduled
                ),
                TimelineSegment(
                    id: "scheduled-focus",
                    lane: .planned,
                    category: .plannedFocus,
                    start: restEnd,
                    end: workdayEnd,
                    disposition: .scheduled
                ),
                TimelineSegment(
                    id: "observed-active-morning",
                    lane: .observed,
                    category: .activeUse,
                    start: workdayStart,
                    end: firstObservedEnd,
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-break-screen",
                    lane: .observed,
                    category: .breakScreenVisible,
                    start: firstObservedEnd,
                    end: breakScreenEnd,
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-away",
                    lane: .observed,
                    category: .away,
                    start: breakScreenEnd,
                    end: awayEnd,
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-active-afternoon",
                    lane: .observed,
                    category: .activeUse,
                    start: awayEnd,
                    end: configuration.wallTime,
                    disposition: .elapsed
                ),
            ]
        )
        let activeIntent: Intent
        if configuration.fixture == .restAfternoon {
            activeIntent = Intent(
                id: UUID(
                    uuidString: "00000000-0000-0000-0000-000000000302"
                )!,
                kind: .timedRest,
                source: .manual,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: configuration.wallTime,
                    continuousStartedAt: configuration.continuousTime,
                    plannedDuration: 10 * 60
                ),
                workdayInstanceID: currentWorkdayID
            )
        } else {
            activeIntent = Intent(
                id: UUID(
                    uuidString: "00000000-0000-0000-0000-000000000301"
                )!,
                kind: .focus,
                source: .routine,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: noon,
                    continuousStartedAt: continuousReading(at: noon),
                    plannedDuration: restStart.timeIntervalSince(noon)
                ),
                workdayInstanceID: currentWorkdayID
            )
        }
        return FoundationFixture(
            sessionState: SessionState(
                activeIntent: activeIntent,
                automation: .running,
                completedIntents: historicalIntents + [
                    CompletedIntent(
                        intent: Intent(
                            id: UUID(
                                uuidString:
                                    "00000000-0000-0000-0000-000000000300"
                            )!,
                            kind: .focus,
                            source: .routine,
                            clockAnchor: IntentClockAnchor(
                                wallStartedAt: workdayStart,
                                continuousStartedAt: continuousReading(
                                    at: workdayStart
                                ),
                                plannedDuration: noon.timeIntervalSince(
                                    workdayStart
                                )
                            ),
                            workdayInstanceID: currentWorkdayID
                        ),
                        endedAt: noon,
                        reason: .completed
                    ),
                ],
                routineCompletedFocusCount: 1,
                routineCadenceSequence: 1,
                routineLogicalWorkdayID: currentLogicalWorkdayID,
                workdayInstances:
                    historicalWorkdays + [currentWorkday],
                currentWorkdayInstanceID: currentWorkdayID,
                pendingRoutineRest: nil,
                activeRoutineRest: nil,
                completedRoutineOccurrences: [],
                presenceTransitions: historicalTransitions + [
                    PresenceTransition(
                        id: fixedID(700),
                        workdayInstanceID: currentWorkdayID,
                        at: workdayStart,
                        bucket: .activeUse
                    ),
                    PresenceTransition(
                        id: fixedID(701),
                        workdayInstanceID: currentWorkdayID,
                        at: firstObservedEnd,
                        bucket: .breakScreenVisible
                    ),
                    PresenceTransition(
                        id: fixedID(702),
                        workdayInstanceID: currentWorkdayID,
                        at: breakScreenEnd,
                        bucket: .away
                    ),
                    PresenceTransition(
                        id: fixedID(703),
                        workdayInstanceID: currentWorkdayID,
                        at: awayEnd,
                        bucket: .activeUse
                    ),
                ],
                commandResultsByID: [:]
            ),
            timeline: timeline,
            ambientSnapshot: AmbientSnapshotResolver.resolve(
                at: configuration.wallTime,
                timeZone: timeZone
            )
        )
    }

    private static func localDayKey(
        _ date: Date,
        timeZone: TimeZone
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
