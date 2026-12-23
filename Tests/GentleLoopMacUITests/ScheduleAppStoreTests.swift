import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Schedule app-store integration")
@MainActor
struct ScheduleAppStoreTests {
    @Test("Automatic scheduled rest stays pending with unknown evidence")
    func automaticRestWaitsForProtectionEvidence() async throws {
        let fixture = try makeFixture(at: "2026-07-27T12:00:00")
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            routineProtection: { .unknown },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [autoRestRule],
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(store.sessionState.activeIntent == nil)
        #expect(
            store.sessionState.pendingScheduleOccurrence?.reason
                == .protectionUnknown
        )
        #expect(
            store.status().protectionDelay?.confidence == .unknown
        )
        #expect(
            store.status().controls.first == .beginScheduled
        )
    }

    @Test("A due schedule starts before routine and appears in shared status")
    func scheduleStartsBeforeRoutine() async throws {
        let fixture = try makeFixture(at: "2026-07-27T10:00:00")
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            routineCadence: shortCadence,
            scheduleRules: [focusRule],
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(store.sessionState.activeIntent?.source == .schedule)
        #expect(store.sessionState.activeIntent?.kind == .focus)
        #expect(store.status().context == .schedule)
        #expect(store.status().phase == .focus)
        #expect(store.sessionState.routineCadenceSequence == 0)
        #expect(
            store.today().timeline.segments(in: .planned).contains {
                $0.id.hasPrefix("schedule-")
                    && $0.category == .plannedFocus
            }
        )
    }

    @Test("A pending scheduled rest uses schedule-specific controls")
    func pendingScheduleActions() async throws {
        let fixture = try makeFixture(at: "2026-07-27T12:00:00")
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [restRule],
            makeID: UUID.init
        )

        await store.startRuntime()
        let pendingID = try #require(
            store.sessionState.pendingScheduleOccurrence?.occurrence.id
        )

        #expect(store.status().context == .schedule)
        #expect(
            store.status().controls
                == [
                    .beginScheduled,
                    .snoozeSchedule,
                    .skipSchedule,
                ]
        )
        #expect(store.status().remainingSeconds == 600)

        _ = await store.send(.snoozeScheduledOccurrence)
        #expect(
            store.sessionState.pendingScheduleOccurrence?.occurrence.id
                == pendingID
        )
        #expect(
            store.sessionState.pendingScheduleOccurrence?
                .totalSnoozedDuration == 300
        )

        fixture.clock.advance(by: 301)
        _ = await store.send(.beginScheduledOccurrence)
        #expect(store.sessionState.activeIntent?.source == .schedule)
        #expect(
            store.sessionState.activeIntent?.scheduleOccurrenceID
                == pendingID
        )

        _ = await store.send(.extendRest(by: 5 * 60))

        #expect(
            store.sessionState.activeIntent?.totalExtendedDuration
                == 300
        )
        #expect(
            store.sessionState.activeScheduleOccurrence?.id
                == pendingID
        )
    }

    @Test("A manual rest can extend five minutes across the next Focus")
    func manualRestExtensionCrossesNextFocus() async throws {
        let fixture = try makeFixture(at: "2026-07-27T11:50:00")
        let nextFocus = ScheduleRule(
            id: UUID(),
            revision: 1,
            kind: .focus,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 12, minute: 1),
            duration: 30 * 60,
            enabled: true,
            startPolicy: .autoStart,
            gracePeriod: 10 * 60,
            timeZoneMode: .floatingLocal
        )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [nextFocus],
            makeID: UUID.init
        )

        await store.startRuntime()
        _ = await store.send(.startRest)

        #expect(store.status().restExtensionMinutes == 5)
        _ = await store.send(.extendRest(by: 5 * 60))
        #expect(
            store.sessionState.activeIntent?.totalExtendedDuration
                == TimeInterval(5 * 60)
        )
    }

    @Test("Returning from away starts an auto schedule with remaining time")
    func awayReturnStartsRemainingSchedule() async throws {
        let fixture = try makeFixture(at: "2026-07-27T10:00:00")
        let presence = MutablePresence(.away)
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            deadlinePresence: { presence.value },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [focusRule],
            makeID: UUID.init
        )

        await store.startRuntime()
        #expect(
            store.sessionState.pendingScheduleOccurrence?.reason
                == .away
        )

        fixture.clock.advance(by: 300)
        presence.value = .active
        await store.synchronizeRuntime()

        #expect(store.sessionState.activeIntent?.source == .schedule)
        #expect(
            abs(
                (store.sessionState.activeIntent?
                    .clockAnchor.plannedDuration ?? 0) - 1_500
            ) < 0.001
        )
    }

    @Test("A pending schedule never hides the active manual session")
    func manualSessionRemainsPrimary() async throws {
        let fixture = try makeFixture(at: "2026-07-27T12:00:00")
        var state = emptyState()
        state.activeIntent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000732"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: fixture.clock.reading.wallTime
                    .addingTimeInterval(-300),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: fixture.clock.reading.continuousTime.scopeID,
                    seconds: fixture.clock.reading.continuousTime.seconds
                        - 300
                ),
                plannedDuration: 1_800
            )
        )
        let store = GentleLoopAppStore(
            sessionState: state,
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [restRule],
            makeID: UUID.init
        )

        await store.startRuntime()
        let status = store.status()

        #expect(
            store.sessionState.pendingScheduleOccurrence?.reason
                == .blockedByManual
        )
        #expect(status.phase == .focus)
        #expect(status.context == .manual)
        #expect(status.remainingSeconds == 1_500)
        #expect(status.controls.contains(.endFocus))
        #expect(status.controls.contains(.snoozeSchedule))
        #expect(status.controls.contains(.skipSchedule))
        #expect(!status.controls.contains(.beginScheduled))
    }

    @Test("A completed schedule is removed from Today's planned lane")
    func completedScheduleIsNotProjected() throws {
        let fixture = try makeFixture(at: "2026-07-27T12:02:00")
        let occurrence = try #require(
            ScheduleRecurrenceResolver.relevantOccurrences(
                at: fixture.clock.reading.wallTime,
                rules: [restRule],
                timeZone: fixture.timeZone
            ).first
        )
        let originalRevision = ScheduleOccurrence(
            id: ScheduleOccurrenceID(
                ruleID: occurrence.id.ruleID,
                ruleRevision: occurrence.id.ruleRevision - 1,
                logicalLocalDate: occurrence.id.logicalLocalDate
            ),
            kind: occurrence.kind,
            startPolicy: occurrence.startPolicy,
            scheduledStartAt: occurrence.scheduledStartAt,
            scheduledEndAt: occurrence.scheduledEndAt,
            graceEndsAt: occurrence.graceEndsAt,
            timeZoneIdentifier: occurrence.timeZoneIdentifier,
            utcOffsetAtStart: occurrence.utcOffsetAtStart
        )
        var state = emptyState()
        state.completedScheduleOccurrences = [
            CompletedScheduleOccurrence(
                occurrence: originalRevision,
                endedAt: fixture.clock.reading.wallTime,
                reason: .skipped
            ),
        ]
        state.lastScheduleEvaluationAt = fixture.clock.reading.wallTime

        let timeline = try TodayTimelineProjector.project(
            seed: emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            sessionState: state,
            at: fixture.clock.reading,
            scheduleRules: [restRule],
            timeZone: fixture.timeZone
        )

        #expect(
            !timeline.segments(in: .planned).contains {
                $0.id.hasPrefix("schedule-")
            }
        )
    }

    @Test("One malformed rule does not disable an independent valid rule")
    func malformedRuleIsIsolated() async throws {
        let fixture = try makeFixture(at: "2026-07-27T10:00:00")
        let malformed = ScheduleRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000733"
            )!,
            revision: 0,
            kind: .rest,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 14, minute: 0),
            duration: 600,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 31 * 60,
            timeZoneMode: .floatingLocal
        )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: fixture.clock.reading.wallTime,
                timeZone: fixture.timeZone
            ),
            timeZone: fixture.timeZone,
            clock: { fixture.clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [malformed, focusRule],
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(store.sessionState.activeIntent?.source == .schedule)
        #expect(
            store.sessionState.activeScheduleOccurrence?.id.ruleID
                == focusRule.id
        )
    }

    private var focusRule: ScheduleRule {
        ScheduleRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000730"
            )!,
            revision: 1,
            kind: .focus,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 0),
            duration: 30 * 60,
            enabled: true,
            startPolicy: .autoStart,
            gracePeriod: 10 * 60,
            timeZoneMode: .floatingLocal
        )
    }

    private var restRule: ScheduleRule {
        ScheduleRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000731"
            )!,
            revision: 2,
            kind: .rest,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 12, minute: 0),
            duration: 30 * 60,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 10 * 60,
            timeZoneMode: .floatingLocal
        )
    }

    private var autoRestRule: ScheduleRule {
        ScheduleRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000734"
            )!,
            revision: 1,
            kind: .rest,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 12, minute: 0),
            duration: 30 * 60,
            enabled: true,
            startPolicy: .autoStart,
            gracePeriod: 10 * 60,
            timeZoneMode: .floatingLocal
        )
    }

    private var shortCadence: RoutineCadence {
        RoutineCadence(
            focusDuration: 60,
            shortRestDuration: 60,
            longRestDuration: 120,
            longRestAfterFocusCount: 3,
            headsUpDuration: 10
        )
    }

    private func makeFixture(
        at localValue: String
    ) throws -> (
        timeZone: TimeZone,
        clock: ScheduleMutableClock
    ) {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let date = try #require(formatter.date(from: localValue))
        return (
            timeZone,
            ScheduleMutableClock(
                wallTime: date,
                continuousSeconds: 100
            )
        )
    }

    private func emptyState() -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
    }

    private func emptyTimeline(
        at date: Date,
        timeZone: TimeZone
    ) throws -> TodayTimeline {
        try TodayTimelineSeedFactory.empty(
            at: date,
            timeZone: timeZone
        )
    }
}

private final class ScheduleMutableClock: @unchecked Sendable {
    private let scopeID = UUID()
    private var wallTime: Date
    private var continuousSeconds: TimeInterval

    var reading: ClockReading {
        ClockReading(
            wallTime: wallTime,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: continuousSeconds
            )
        )
    }

    init(
        wallTime: Date,
        continuousSeconds: TimeInterval
    ) {
        self.wallTime = wallTime
        self.continuousSeconds = continuousSeconds
    }

    func advance(by duration: TimeInterval) {
        wallTime = wallTime.addingTimeInterval(duration)
        continuousSeconds += duration
    }
}

private final class MutablePresence: @unchecked Sendable {
    var value: IntentDeadlinePresence

    init(_ value: IntentDeadlinePresence) {
        self.value = value
    }
}
