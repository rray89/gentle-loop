import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Routine app-store integration")
@MainActor
struct RoutineAppStoreTests {
    @Test("Enforcement style controls only automatic full-screen takeover")
    func enforcementStyleControlsAutomaticPresentation() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let start = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let cadence = RoutineCadence(
            focusDuration: 5 * 60,
            shortRestDuration: 5 * 60,
            longRestDuration: 10 * 60,
            longRestAfterFocusCount: 3,
            headsUpDuration: 30
        )

        func makeRig(
            style: BreakEnforcementStyle
        ) throws -> (GentleLoopAppStore, RoutineMutableClock) {
            let clock = RoutineMutableClock(
                wallTime: start,
                continuousSeconds: 100
            )
            var configuration = GentleLoopConfiguration.fresh {
                UUID()
            }
            for index in configuration.workdayRules.indices {
                let rule = configuration.workdayRules[index]
                configuration.workdayRules[index] = WorkdayRule(
                    id: rule.id,
                    revision: 1,
                    weekday: rule.weekday,
                    enabled: [
                        Weekday.monday,
                        .tuesday,
                        .wednesday,
                        .thursday,
                        .friday,
                    ].contains(rule.weekday),
                    localStartTime: LocalTime(hour: 9, minute: 0),
                    localEndTime: LocalTime(hour: 17, minute: 0)
                )
            }
            configuration.routineCadence = cadence
            configuration.breakExperience =
                BreakExperienceConfiguration(
                    enforcementStyle: style,
                    soundEnabled: false,
                    displaySelection: .allDisplays
                )
            try configuration.validate()
            let store = GentleLoopAppStore(
                sessionState: emptyState(),
                timeline: try emptyTimeline(
                    at: start,
                    timeZone: timeZone
                ),
                timeZone: timeZone,
                clock: { clock.reading },
                routineProtection: { .clear },
                configuration: configuration,
                makeID: UUID.init
            )
            return (store, clock)
        }

        let gentle = try makeRig(style: .gentle)
        await gentle.0.startRuntime()
        gentle.1.advance(by: 330)
        await gentle.0.synchronizeRuntime()

        #expect(gentle.0.sessionState.activeIntent?.kind == .timedRest)
        #expect(gentle.0.breakPresentation() == nil)
        #expect(gentle.0.status().controls.contains(.showBreak))

        let immersive = try makeRig(style: .immersive)
        await immersive.0.startRuntime()
        immersive.1.advance(by: 330)
        await immersive.0.synchronizeRuntime()

        #expect(immersive.0.sessionState.activeIntent?.kind == .timedRest)
        #expect(
            immersive.0.breakPresentation()?.phaseID
                == immersive.0.sessionState.activeIntent?.id
        )
    }

    @Test("A blocked routine break is delayed but remains user-startable")
    func blockedRoutineCanBeExplicitlyStarted() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let start = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let clock = RoutineMutableClock(
            wallTime: start,
            continuousSeconds: 100
        )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: start,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { clock.reading },
            routineProtection: { .blocked },
            workdayRules: DefaultWorkdaySchedule.rules,
            routineCadence: RoutineCadence(
                focusDuration: 60,
                shortRestDuration: 60,
                longRestDuration: 120,
                longRestAfterFocusCount: 3,
                headsUpDuration: 10
            ),
            makeID: UUID.init
        )

        await store.startRuntime()
        clock.advance(by: 70)
        await store.synchronizeRuntime()
        let delayedRevision = try #require(
            store.sessionState.pendingRoutineRest?.revision
        )

        #expect(
            store.status().protectionDelay?.confidence == .blocked
        )
        #expect(
            store.status().protectionDelay?.reason
                == .conditionalSignalBlocked
        )

        _ = await store.send(.beginRoutineRest)

        #expect(store.sessionState.activeIntent?.kind == .timedRest)
        #expect(
            store.sessionState.activeRoutineRest?.revision
                == delayedRevision + 1
        )
    }

    @Test("Excluded frontmost app produces blocked coarse evidence")
    func excludedApplicationBlocksProtection() throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let start = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let clock = RoutineMutableClock(
            wallTime: start,
            continuousSeconds: 100
        )
        var configuration = GentleLoopConfiguration.fresh(
            makeID: UUID.init
        )
        configuration.interruptionProtection =
            InterruptionProtectionConfiguration(
                idleThreshold: 5 * 60,
                excludedBundleIdentifiers: [
                    "com.example.presentation",
                ]
            )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(
                at: start,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: { clock.reading },
            protectionInputs: {
                InterruptionProtectionInputs(
                    frontmostBundleIdentifier:
                        "com.example.presentation",
                    conditionalContext: nil
                )
            },
            configuration: configuration,
            makeID: UUID.init
        )

        let evaluation = store.currentProtectionEvaluation()

        #expect(evaluation.confidence == .blocked)
        #expect(evaluation.reason == .excludedApplication)
    }

    @Test("A suppressed automatic break leaves a dismissible prompt")
    func suppressedBreakLeavesDismissiblePrompt() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let date = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        var state = emptyState()
        state.protectionSuppression = ProtectionSuppressionRecord(
            source: .routine,
            confidence: .blocked,
            suppressedAt: date
        )
        let store = GentleLoopAppStore(
            sessionState: state,
            timeline: try emptyTimeline(at: date, timeZone: timeZone),
            timeZone: timeZone,
            clock: {
                ClockReading(
                    wallTime: date,
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(),
                        seconds: 100
                    )
                )
            },
            makeID: UUID.init
        )

        let notice = try #require(
            store.status().protectionSuppression
        )
        #expect(notice.source == .routine)
        #expect(notice.confidence == .blocked)

        _ = await store.send(.dismissProtectionSuppression)

        #expect(store.status().protectionSuppression == nil)
        #expect(store.sessionState.protectionSuppression == nil)
    }

    @Test("Starting a break clears an earlier suppression prompt")
    func startingBreakClearsSuppressionPrompt() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let date = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        var state = emptyState()
        state.protectionSuppression = ProtectionSuppressionRecord(
            source: .schedule,
            confidence: .unknown,
            suppressedAt: date
        )
        let store = GentleLoopAppStore(
            sessionState: state,
            timeline: try emptyTimeline(at: date, timeZone: timeZone),
            timeZone: timeZone,
            clock: {
                ClockReading(
                    wallTime: date,
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(),
                        seconds: 100
                    )
                )
            },
            makeID: UUID.init
        )

        _ = await store.send(.startRest)

        #expect(store.sessionState.activeIntent?.kind == .timedRest)
        #expect(store.sessionState.protectionSuppression == nil)
    }

    @Test("Runtime drives focus through a snoozed pending break into rest")
    func routineCycleIsSharedByStatusAndActions() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let start = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let clock = RoutineMutableClock(
            wallTime: start,
            continuousSeconds: 100
        )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(at: start, timeZone: timeZone),
            timeZone: timeZone,
            clock: { clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            routineCadence: RoutineCadence(
                focusDuration: 60,
                shortRestDuration: 60,
                longRestDuration: 120,
                longRestAfterFocusCount: 3,
                headsUpDuration: 10
            ),
            makeID: UUID.init
        )

        await store.startRuntime()
        #expect(store.status().phase == .focus)
        #expect(store.status().context == .routine)
        let commandCountAfterStart =
            store.sessionState.commandResultsByID.count
        clock.advance(by: 30)
        await store.synchronizeRuntime()
        #expect(
            store.sessionState.commandResultsByID.count
                == commandCountAfterStart
        )

        clock.advance(by: 30)
        await store.synchronizeRuntime()
        let pending = try #require(
            store.sessionState.pendingRoutineRest
        )
        #expect(store.status().phase == .breakPending)
        #expect(
            store.status().controls
                == [.beginRest, .snooze, .skip]
        )
        #expect(
            store.today().timeline.segments(in: .planned).contains {
                $0.category == .plannedRest
                    && $0.disposition == .scheduled
            }
        )

        _ = await store.send(.snoozeRoutineRest)
        #expect(store.sessionState.pendingRoutineRest?.id == pending.id)
        #expect(store.sessionState.pendingRoutineRest?.revision == 1)
        #expect(
            store.sessionState.pendingRoutineRest?
                .totalSnoozedDuration == 300
        )

        clock.advance(by: 310)
        _ = await store.send(.beginRoutineRest)
        #expect(store.status().phase == .rest)
        #expect(store.sessionState.activeRoutineRest?.id == pending.id)

        _ = await store.send(.extendRest(by: 5 * 60))
        #expect(
            store.sessionState.activeIntent?
                .clockAnchor.plannedDuration == 360
        )
        #expect(
            store.sessionState.activeRoutineRest?
                .totalExtendedDuration == 300
        )
    }

    @Test("Runtime remains ready outside configured work windows")
    func outsideWindowDoesNotAutoStart() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let date = try localDate(
            "2026-07-27T20:00:00",
            timeZone: timeZone
        )
        let clock = RoutineMutableClock(
            wallTime: date,
            continuousSeconds: 100
        )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(at: date, timeZone: timeZone),
            timeZone: timeZone,
            clock: { clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(store.sessionState.activeIntent == nil)
        #expect(store.sessionState.currentWorkdayInstanceID == nil)
        #expect(store.status().phase == .ready)
        #expect(store.status().isOutsideWorkWindow)
    }

    @Test("A manual rest past its work window never offers a dead extension")
    func manualRestPastWorkWindowCannotExtend() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let start = try localDate(
            "2026-07-27T16:59:00",
            timeZone: timeZone
        )
        let clock = RoutineMutableClock(
            wallTime: start,
            continuousSeconds: 100
        )
        let store = GentleLoopAppStore(
            sessionState: emptyState(),
            timeline: try emptyTimeline(at: start, timeZone: timeZone),
            timeZone: timeZone,
            clock: { clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            makeID: UUID.init
        )

        await store.startRuntime()
        _ = await store.send(.startRest)
        let intentID = try #require(
            store.sessionState.activeIntent?.id
        )
        let plannedEnd = try #require(
            store.sessionState.activeIntent?.plannedEnd
        )

        clock.advance(by: 2 * 60)
        await store.synchronizeRuntime()

        #expect(store.sessionState.activeIntent?.id == intentID)
        #expect(store.breakPresentation()?.canExtend == false)
        #expect(!store.status().controls.contains(.extend))

        _ = await store.send(.extendRest(by: 60))

        #expect(store.sessionState.activeIntent?.plannedEnd == plannedEnd)
    }

    @Test("An active immutable work window survives a time-zone projection change")
    func activeWindowSurvivesTimeZoneChange() async throws {
        let currentTimeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let date = try localDate(
            "2026-07-27T10:00:00",
            timeZone: currentTimeZone
        )
        let clock = RoutineMutableClock(
            wallTime: date,
            continuousSeconds: 100
        )
        let reading = clock.reading
        let workdayID = UUID()
        let logicalID = UUID()
        let intentID = UUID()
        let persistedMatch = WorkWindowMatch(
            ruleID: UUID(),
            ruleRevision: 7,
            localDayKey: "2026-07-27",
            startAt: date.addingTimeInterval(-3_600),
            endAt: date.addingTimeInterval(3_600),
            timeZoneIdentifier: "UTC",
            utcOffsetAtStart: 0
        )
        var state = emptyState()
        state.workdayInstances = [
            WorkdayInstance(
                id: workdayID,
                logicalWorkdayID: logicalID,
                match: persistedMatch
            ),
        ]
        state.currentWorkdayInstanceID = workdayID
        state.routineLogicalWorkdayID = logicalID
        state.routineCadenceSequence = 1
        state.activeIntent = Intent(
            id: intentID,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: date.addingTimeInterval(-30),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: reading.continuousTime.scopeID,
                    seconds: 70
                ),
                plannedDuration: 60
            ),
            workdayInstanceID: workdayID
        )
        let store = GentleLoopAppStore(
            sessionState: state,
            timeline: try emptyTimeline(
                at: date,
                timeZone: currentTimeZone
            ),
            timeZone: currentTimeZone,
            clock: { clock.reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(store.sessionState.currentWorkdayInstanceID == workdayID)
        #expect(store.sessionState.activeIntent?.id == intentID)
        #expect(
            store.sessionState.workdayInstances.first?
                .timeZoneIdentifier == "UTC"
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

    private func localDate(
        _ value: String,
        timeZone: TimeZone
    ) throws -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return try #require(formatter.date(from: value))
    }
}

private final class RoutineMutableClock: @unchecked Sendable {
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
