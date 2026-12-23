import AppKit
import Dispatch
import Foundation
import Observation
import Testing

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

@Suite("Mac store lifecycle projections")
@MainActor
struct GentleLoopAppStoreLifecycleTests {
    private let scopeID = UUID(
        uuidString: "00000000-0000-0000-0000-0000000004c0"
    )!
    private var restAnchor: IntentClockAnchor {
        IntentClockAnchor(
            wallStartedAt: Date(timeIntervalSince1970: 300),
            continuousStartedAt: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 700
            ),
            plannedDuration: 600
        )
    }

    @Test("Ambient art is resolved for each requested appearance time")
    func ambientResolvesOnDemand() throws {
        let timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = Date(timeIntervalSince1970: 1_785_024_000)
        let noon = midnight.addingTimeInterval(12 * 60 * 60)
        let store = try makeStore(
            now: midnight,
            timeZone: timeZone
        )

        let first = store.ambient(at: midnight)
        let reopened = store.ambient(at: noon)

        #expect(first.localMinuteOfDay == 0)
        #expect(first.phase == .night)
        #expect(reopened.localMinuteOfDay == 12 * 60)
        #expect(reopened.phase == .day)
        #expect(first != reopened)
    }

    @Test("An active rest exposes End Rest and reports bounded progress")
    func activeRestControlsAndProgress() throws {
        let now = Date(timeIntervalSince1970: 600)
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000401")!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: restAnchor
        )
        let store = try makeStore(now: now, activeIntent: intent)

        let status = store.status()

        #expect(
            status.controls
                == [
                    .showBreak,
                    .endRest,
                    .extend,
                    .startFocus,
                ]
        )
        #expect(status.remainingSeconds == 300)
        #expect(status.phaseProgress == 0.5)
    }

    @Test("Ending the current phase closes it exactly once as ended early")
    func endCurrentPhase() async throws {
        let now = Date(timeIntervalSince1970: 600)
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000402")!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: restAnchor
        )
        let store = try makeStore(now: now, activeIntent: intent)

        let effects = await store.send(.endCurrentPhase)
        #expect(effects.isEmpty)
        #expect(store.sessionState.activeIntent == nil)
        #expect(store.sessionState.completedIntents.count == 1)
        #expect(store.sessionState.completedIntents[0].endedAt == now)
        #expect(store.sessionState.completedIntents[0].reason == .endedEarly)
    }

    @Test("The Today planned lane is projected from session history")
    func todayTracksSessionHistory() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 36_100),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let store = try makeStore(
            now: clock.value.wallTime,
            clockProvider: { clock.value }
        )

        _ = await store.send(.startFocus)
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 36_160),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_060
            )
        )

        let today = store.today()

        #expect(
            today.timeline.elapsedDuration(for: .plannedFocus) == 60
        )
        #expect(
            today.timeline.segments(in: .planned)
                .contains { $0.category == .plannedFocus }
        )
    }

    @Test("A wall-clock edit is projected conservatively until runtime closes it")
    func wallClockEditClosesAtLastTrustedObservation() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000403"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: restAnchor
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value }
        )

        #expect(store.status().remainingSeconds == 300)
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 90_000),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        )

        #expect(store.status().remainingSeconds == 300)
        #expect(store.sessionState.activeIntent == intent)
        #expect(
            store.status().transitionAt
                == Date(timeIntervalSince1970: 900)
        )
        #expect(
            store.timeline.elapsedDuration(for: .plannedFocus) == 300
        )
        #expect(
            store.timeline.observationBoundary
                == Date(timeIntervalSince1970: 600)
        )

        await store.synchronizeRuntime()

        #expect(store.sessionState.activeIntent == nil)
        #expect(
            store.sessionState.completedIntents.last?.endedAt
                == Date(timeIntervalSince1970: 600)
        )
        #expect(
            store.sessionState.completedIntents.last?.reason
                == .clockDiscontinuity
        )
    }

    @Test("A wall-clock rollback closes at the prior trusted observation")
    func wallClockRollbackClosesAtLastTrustedObservation() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000407"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: restAnchor
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value }
        )
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 100),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_010
            )
        )

        #expect(
            store.status().transitionAt
                == Date(timeIntervalSince1970: 900)
        )
        await store.synchronizeRuntime()

        #expect(store.sessionState.activeIntent == nil)
        #expect(
            store.sessionState.completedIntents.last?.endedAt
                == Date(timeIntervalSince1970: 600)
        )
        #expect(
            store.sessionState.completedIntents.last?.reason
                == .clockDiscontinuity
        )
        #expect(store.sessionState.routineCompletedFocusCount == 0)
    }

    @Test("A fresh phase after rollback starts a new Today display era")
    func freshPhaseAfterRollbackDoesNotOverlapPriorClockEra() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let oldIntent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-00000000040a"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: restAnchor
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: oldIntent,
            clockProvider: { clock.value }
        )
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 100),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_010
            )
        )
        await store.synchronizeRuntime()
        _ = await store.send(.startRest)

        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 400),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_310
            )
        )
        let timeline = store.today().timeline
        let planned = timeline.segments(in: .planned)

        #expect(timeline.observationBoundary == clock.value.wallTime)
        #expect(planned.count == 1)
        guard let segment = planned.first else {
            Issue.record("Expected the fresh phase in the Planned lane")
            return
        }
        #expect(segment.category == .plannedRest)
        #expect(segment.start == Date(timeIntervalSince1970: 100))
        #expect(segment.end == Date(timeIntervalSince1970: 400))
    }

    @Test("Clock-era overlay preserves every unambiguous earlier interval")
    func clockEraOverlayPreservesNonoverlappingHistory() throws {
        func completed(
            id: String,
            kind: IntentKind,
            start: TimeInterval,
            end: TimeInterval,
            reason: TerminalReason,
            continuousStart: TimeInterval
        ) -> CompletedIntent {
            CompletedIntent(
                intent: Intent(
                    id: UUID(uuidString: id)!,
                    kind: kind,
                    source: .manual,
                    clockAnchor: IntentClockAnchor(
                        wallStartedAt: Date(timeIntervalSince1970: start),
                        continuousStartedAt: ContinuousClockReading(
                            scopeID: scopeID,
                            seconds: continuousStart
                        ),
                        plannedDuration: end - start
                    )
                ),
                endedAt: Date(timeIntervalSince1970: end),
                reason: reason
            )
        }

        let boundary = Date(timeIntervalSince1970: 400)
        let seed = try TodayTimeline(
            axisStart: Date(timeIntervalSince1970: 0),
            axisEnd: Date(timeIntervalSince1970: 1_000),
            observationBoundary: boundary,
            observedCoverage: .complete,
            segments: [
                TimelineSegment(
                    id: "observed",
                    lane: .observed,
                    category: .unknown,
                    start: Date(timeIntervalSince1970: 0),
                    end: boundary,
                    disposition: .elapsed
                ),
            ]
        )
        let state = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [
                completed(
                    id: "00000000-0000-0000-0000-00000000040b",
                    kind: .focus,
                    start: 0,
                    end: 200,
                    reason: .completed,
                    continuousStart: 0
                ),
                completed(
                    id: "00000000-0000-0000-0000-00000000040c",
                    kind: .focus,
                    start: 300,
                    end: 600,
                    reason: .clockDiscontinuity,
                    continuousStart: 300
                ),
                completed(
                    id: "00000000-0000-0000-0000-00000000040d",
                    kind: .timedRest,
                    start: 100,
                    end: 150,
                    reason: .endedEarly,
                    continuousStart: 610
                ),
            ],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )

        let projected = try TodayTimelineProjector.project(
            seed: seed,
            sessionState: state,
            at: ClockReading(
                wallTime: boundary,
                continuousTime: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_000
                )
            )
        )

        #expect(
            projected.elapsedDuration(for: .plannedFocus) == 250
        )
        #expect(
            projected.elapsedDuration(for: .plannedRest) == 50
        )
        #expect(projected.segments(in: .planned).count == 4)
    }

    @Test("Status projection stays read-only when a deadline has elapsed")
    func statusDoesNotReconcileDeadlineDuringViewProjection() throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000404"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: restAnchor
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value }
        )
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 900),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_300
            )
        )

        #expect(store.status().phase == .focus)
        #expect(store.status().remainingSeconds == 0)
        #expect(store.sessionState.activeIntent == intent)
    }

    @Test("The injected runtime wake reconciles a deadline autonomously")
    func runtimeWakeReconcilesDeadline() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let scheduler = ManualRuntimeWakeScheduler()
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000405"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 300),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 700
                ),
                plannedDuration: 330
            )
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value },
            runtimeScheduler: scheduler
        )

        await store.startRuntime()

        #expect(scheduler.scheduledDelay == 30)
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 630),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_030
            )
        )
        await scheduler.fire()

        #expect(store.status().phase == .ready)
        #expect(store.sessionState.activeIntent == nil)
        #expect(
            store.sessionState.completedIntents.last?.endedAt
                == Date(timeIntervalSince1970: 630)
        )
        #expect(
            store.sessionState.completedIntents.last?.reason == .completed
        )
        #expect(store.sessionState.routineCompletedFocusCount == 1)
    }

    @Test("An early runtime wake re-arms only the remaining duration")
    func earlyRuntimeWakeRearmsRemainingDuration() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let scheduler = ManualRuntimeWakeScheduler()
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000409"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 300),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 700
                ),
                plannedDuration: 330
            )
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value },
            runtimeScheduler: scheduler
        )

        await store.startRuntime()
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 610),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_010
            )
        )
        await scheduler.fire()

        #expect(store.sessionState.activeIntent == intent)
        #expect(scheduler.scheduledDelay == 20)
    }

    @Test("A runtime wake invalidates the observed status minute")
    func runtimeWakeInvalidatesObservedStatusMinute() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let scheduler = ManualRuntimeWakeScheduler()
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000410"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 300),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 700
                ),
                plannedDuration: 600
            )
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value },
            runtimeScheduler: scheduler
        )

        await store.startRuntime()
        let observation = ObservationChangeFlag()
        let initialMinutes = withObservationTracking {
            store.status().remainingMinutes
        } onChange: {
            observation.didChange = true
        }

        #expect(initialMinutes == 5)
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 660),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_060
            )
        )
        await scheduler.fire()

        #expect(observation.didChange)
        #expect(store.status().remainingMinutes == 4)
    }

    @Test("A deadline reached while away never earns routine credit")
    func runtimeWakeUsesLiveDeadlinePresence() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let scheduler = ManualRuntimeWakeScheduler()
        let presence = MutableDeadlinePresence(.active)
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000406"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 300),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 700
                ),
                plannedDuration: 330
            )
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value },
            deadlinePresence: { presence.value },
            runtimeScheduler: scheduler
        )

        await store.startRuntime()
        presence.value = .away
        clock.value = ClockReading(
            wallTime: Date(timeIntervalSince1970: 630),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_030
            )
        )
        await scheduler.fire()

        #expect(
            store.sessionState.completedIntents.last?.reason
                == .elapsedWhileAway
        )
        #expect(store.sessionState.routineCompletedFocusCount == 0)
    }

    @Test("A canceled stale wake cannot mutate a replacement phase")
    func staleRuntimeWakeCannotCloseReplacement() async throws {
        let clock = MutableClock(ClockReading(
            wallTime: Date(timeIntervalSince1970: 600),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_000
            )
        ))
        let scheduler = ManualRuntimeWakeScheduler()
        let intent = Intent(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000408"
            )!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 300),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 700
                ),
                plannedDuration: 330
            )
        )
        let store = try makeStore(
            now: clock.value.wallTime,
            activeIntent: intent,
            clockProvider: { clock.value },
            runtimeScheduler: scheduler
        )

        await store.startRuntime()
        _ = await store.send(.startRest)
        await scheduler.fireIgnoringCancellation(at: 0)

        #expect(store.sessionState.activeIntent?.kind == .timedRest)
        #expect(store.sessionState.completedIntents.count == 1)
        #expect(
            store.sessionState.completedIntents.last?.reason
                == .replacedByManual
        )
    }

    @Test("Today derives a fresh local-day axis after an overnight run")
    func todayRollsToTheCurrentLocalDay() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dayOneNoon = Date(timeIntervalSince1970: 1_785_067_200)
        let clock = MutableClock(ClockReading(
            wallTime: dayOneNoon,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 10_000
            )
        ))
        let store = try makeStore(
            now: dayOneNoon,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clockProvider: { clock.value }
        )
        let firstAxisStart = store.today().timeline.axisStart

        clock.value = ClockReading(
            wallTime: dayOneNoon.addingTimeInterval(24 * 60 * 60),
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 10_000 + (24 * 60 * 60)
            )
        )
        await store.synchronizeRuntime()
        let nextDay = store.today().timeline
        let components = calendar.dateComponents(
            [.day, .hour],
            from: nextDay.axisStart
        )

        #expect(nextDay.axisStart != firstAxisStart)
        #expect(components.hour == 9)
        #expect(
            nextDay.elapsedDuration(for: .unknown)
                == nextDay.observationBoundary
                    .timeIntervalSince(nextDay.axisStart)
        )
    }

    private func makeStore(
        now: Date,
        activeIntent: Intent? = nil,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
        clockProvider: (() -> ClockReading)? = nil,
        deadlinePresence: @escaping () -> IntentDeadlinePresence = {
            .active
        },
        runtimeScheduler: (any RuntimeWakeScheduling)? = nil
    ) throws -> GentleLoopAppStore {
        let axisStart = now.addingTimeInterval(-600)
        let axisEnd = now.addingTimeInterval(600)
        let observed = TimelineSegment(
            id: "observed-unknown",
            lane: .observed,
            category: .unknown,
            start: axisStart,
            end: now,
            disposition: .elapsed
        )
        let timeline = try TodayTimeline(
            axisStart: axisStart,
            axisEnd: axisEnd,
            observationBoundary: now,
            observedCoverage: .complete,
            segments: [observed]
        )
        return GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: activeIntent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: timeline,
            timeZone: timeZone,
            clock: clockProvider ?? {
                ClockReading(
                    wallTime: now,
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 1_000
                    )
                )
            },
            deadlinePresence: deadlinePresence,
            runtimeScheduler: runtimeScheduler,
            makeID: UUID.init
        )
    }
}

private final class MutableClock: @unchecked Sendable {
    var value: ClockReading

    init(_ value: ClockReading) {
        self.value = value
    }
}

private final class ObservationChangeFlag: @unchecked Sendable {
    var didChange = false
}

@MainActor
private final class ManualRuntimeWakeScheduler: RuntimeWakeScheduling {
    private var action: (@MainActor () async -> Void)?
    private var allActions: [@MainActor () async -> Void] = []
    private var cancellation: ManualRuntimeWakeCancellation?

    private(set) var scheduledDelay: TimeInterval?

    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        let cancellation = ManualRuntimeWakeCancellation()
        self.cancellation = cancellation
        scheduledDelay = delay
        self.action = action
        allActions.append(action)
        return cancellation
    }

    func fire() async {
        guard cancellation?.isCancelled == false else {
            return
        }
        let pendingAction = action
        action = nil
        await pendingAction?()
    }

    func fireIgnoringCancellation(at index: Int) async {
        await allActions[index]()
    }
}

@MainActor
private final class ManualRuntimeWakeCancellation: RuntimeWakeCancellation {
    private(set) var isCancelled = false

    func cancel() {
        isCancelled = true
    }
}

private final class MutableDeadlinePresence: @unchecked Sendable {
    var value: IntentDeadlinePresence

    init(_ value: IntentDeadlinePresence) {
        self.value = value
    }
}

@Suite("System deadline presence fusion")
struct SystemDeadlinePresenceTrackerTests {
    @Test("External quit Apple events defer instead of canceling")
    @MainActor
    func externalQuitAppleEventsDefer() {
        #expect(
            SystemAppLifecycleMonitor.terminationMode(
                eventClass: kCoreEventClass,
                eventID: kAEQuitApplication
            ) == .deferAndReply
        )
        #expect(
            SystemAppLifecycleMonitor.terminationMode(
                eventClass: nil,
                eventID: nil
            ) == .cancelAndRetry
        )
        #expect(
            SystemAppLifecycleMonitor.terminationMode(
                eventClass: kCoreEventClass,
                eventID: kAEOpenApplication
            ) == .cancelAndRetry
        )
    }

    @Test("Termination cancels, prepares shutdown, and retries")
    @MainActor
    func terminationAdapterReportsOrderlyShutdown() async {
        let monitor = SystemAppLifecycleMonitor()
        var requestCount = 0
        var shutdownCount = 0
        var retryCount = 0
        var duplicateRetryCount = 0
        monitor.onTerminationRequested = {
            requestCount += 1
        }
        monitor.onOrderlyShutdown = {
            shutdownCount += 1
        }

        await withCheckedContinuation { continuation in
            let reply = monitor.beginTermination(
                mode: .cancelAndRetry
            ) {
                retryCount += 1
                continuation.resume()
            }
            #expect(reply == .terminateCancel)
            #expect(
                monitor.beginTermination(
                    mode: .cancelAndRetry
                ) {
                    duplicateRetryCount += 1
                } == .terminateCancel
            )
            #expect(requestCount == 1)
            #expect(retryCount == 0)
        }

        #expect(shutdownCount == 1)
        #expect(retryCount == 1)
        #expect(duplicateRetryCount == 0)
        #expect(requestCount == 1)
        #expect(
            monitor.beginTermination(
                mode: .cancelAndRetry
            ) {}
                == .terminateNow
        )
    }

    @Test("External termination replies after orderly shutdown")
    @MainActor
    func externalTerminationRepliesLater() async {
        let monitor = SystemAppLifecycleMonitor()
        monitor.onOrderlyShutdown = {}
        var replyCount = 0

        await withCheckedContinuation { continuation in
            let reply = monitor.beginTermination(
                mode: .deferAndReply
            ) {
                replyCount += 1
                continuation.resume()
            }
            #expect(reply == .terminateLater)
            #expect(replyCount == 0)
        }

        #expect(replyCount == 1)
    }

    @Test("Termination proceeds when no shutdown handler exists")
    @MainActor
    func terminationWithoutShutdownHandlerProceeds() {
        let monitor = SystemAppLifecycleMonitor()
        var retryCount = 0

        #expect(
            monitor.beginTermination(
                mode: .cancelAndRetry
            ) {
                retryCount += 1
            } == .terminateNow
        )
        #expect(retryCount == 0)
    }

    @Test("A shutdown timeout still retries termination once")
    @MainActor
    func shutdownTimeoutRetriesOnce() async {
        let monitor = SystemAppLifecycleMonitor(
            shutdownGracePeriod: .milliseconds(10)
        )
        var shutdownContinuation: CheckedContinuation<Void, Never>?
        var retryCount = 0
        monitor.onOrderlyShutdown = {
            await withCheckedContinuation { continuation in
                shutdownContinuation = continuation
            }
        }

        await withCheckedContinuation { continuation in
            let reply = monitor.beginTermination(
                mode: .cancelAndRetry
            ) {
                retryCount += 1
                continuation.resume()
            }
            #expect(reply == .terminateCancel)
        }
        #expect(retryCount == 1)

        shutdownContinuation?.resume()
        await Task.yield()
        #expect(retryCount == 1)
    }

    @Test("Sleep and lock reasons remain away until unlock is confirmed")
    func sleepAndLockFusion() {
        var tracker = DeadlinePresenceTracker()

        #expect(tracker.presence == .active)
        tracker.add(.sleeping)
        tracker.add(.locked)
        tracker.remove(.sleeping)
        #expect(tracker.presence == .away)

        tracker.confirmScreenUnlocked()
        #expect(tracker.presence == .active)
    }

    @Test("Display sleep and inactive session independently remain away")
    func independentAwayReasons() {
        var tracker = DeadlinePresenceTracker()

        tracker.add(.displaySleeping)
        tracker.add(.sessionInactive)
        tracker.remove(.displaySleeping)
        #expect(tracker.presence == .away)
        tracker.remove(.sessionInactive)
        #expect(tracker.presence == .active)
    }

    @Test("Unlock clears only screen state and preserves independent away reasons")
    func unlockPreservesIndependentAwayReasons() {
        var tracker = DeadlinePresenceTracker(screenLockState: true)
        tracker.add(.sleeping)
        tracker.add(.sessionInactive)

        tracker.confirmScreenUnlocked()

        #expect(!tracker.reasons.contains(.locked))
        #expect(tracker.reasons.contains(.sleeping))
        #expect(tracker.reasons.contains(.sessionInactive))
        #expect(tracker.presence == .away)
    }

    @Test("An unavailable screen query is conservatively non-active")
    func unavailableScreenStateIsAway() {
        var tracker = DeadlinePresenceTracker(screenLockState: nil)

        #expect(tracker.presence == .away)
        tracker.confirmScreenUnlocked()
        #expect(tracker.presence == .active)
    }

    @Test("Notification order preserves sleep through an unlock boundary")
    @MainActor
    func notificationOrderPreservesIndependentReasons() {
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let lockState = MutableScreenLockState(false)
        let monitor = SystemDeadlinePresenceMonitor(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            systemCenter: NotificationCenter(),
            queryScreenLockState: { lockState.value }
        )

        workspaceCenter.post(
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        distributedCenter.post(
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        #expect(monitor.deadlinePresence == .away)

        workspaceCenter.post(
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        #expect(monitor.deadlinePresence == .active)
    }

    @Test("A background notification is delivered on the main actor")
    @MainActor
    func backgroundNotificationMarshalsToMainActor() async {
        let workspaceCenter = NotificationCenter()
        let monitor = SystemDeadlinePresenceMonitor(
            workspaceCenter: workspaceCenter,
            distributedCenter: NotificationCenter(),
            systemCenter: NotificationCenter(),
            queryScreenLockState: { false }
        )
        var callbackWasOnMainThread = false
        monitor.onPresenceBoundary = { _ in
            MainActor.assertIsolated()
            callbackWasOnMainThread = true
        }

        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                workspaceCenter.post(
                    name: NSWorkspace.willSleepNotification,
                    object: nil
                )
                continuation.resume()
            }
        }
        await monitor.waitForPendingPresenceBoundaries()

        #expect(callbackWasOnMainThread)
        #expect(monitor.deadlinePresence == .away)
    }
}

private final class MutableScreenLockState: @unchecked Sendable {
    var value: Bool?

    init(_ value: Bool?) {
        self.value = value
    }
}
