import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Shared Mac app store")
@MainActor
struct GentleLoopAppStoreTests {
    @Test("Open Today emits one platform effect without creating a second state authority")
    func openTodayIsAPlatformEffectOnly() async throws {
        let fixture = try makeFixture()
        let store = GentleLoopAppStore(
            sessionState: fixture.sessionState,
            timeline: fixture.timeline,
            clock: { fixture.clock },
            makeID: {
                UUID(uuidString: "00000000-0000-0000-0000-000000000201")!
            }
        )
        let originalState = store.sessionState

        let firstEffects = await store.send(.openToday)
        let secondEffects = await store.send(.openToday)

        #expect(firstEffects == [.openToday])
        #expect(secondEffects == [.openToday])
        #expect(store.sessionState == originalState)
        #expect(store.status().remainingSeconds == 1_920)
    }

    @Test("A popover action updates the shared state used by every projection")
    func pauseUpdatesSharedState() async throws {
        let fixture = try makeFixture()
        let store = GentleLoopAppStore(
            sessionState: fixture.sessionState,
            timeline: fixture.timeline,
            clock: { fixture.clock },
            makeID: {
                UUID(uuidString: "00000000-0000-0000-0000-000000000202")!
            }
        )

        let effects = await store.send(.pauseReminders)

        #expect(effects.isEmpty)
        #expect(store.sessionState.activeIntent == nil)
        #expect(store.sessionState.automation == .paused(until: .indefinitely))
        #expect(store.sessionState.completedIntents.last?.reason == .pausedByUser)
        #expect(store.status().phase == .paused)
        #expect(store.status().controls == [
            .resume,
            .startFocus,
            .startRest,
        ])
    }

    @Test("The Focus projection preserves the popover information hierarchy")
    func focusProjection() throws {
        let fixture = try makeFixture()
        let store = GentleLoopAppStore(
            sessionState: fixture.sessionState,
            timeline: fixture.timeline,
            clock: { fixture.clock },
            makeID: UUID.init
        )

        let status = store.status()

        #expect(status.phase == .focus)
        #expect(status.remainingSeconds == 1_920)
        #expect(status.remainingMinutes == 32)
        #expect(status.transitionAt == fixture.now.addingTimeInterval(1_920))
        #expect(status.nextTransition == StatusTransition(
            at: fixture.now.addingTimeInterval(1_920),
            destination: .rest,
            plannedDurationSeconds: 600
        ))
        #expect(status.context == .routine)
        #expect(status.controls == [.endFocus, .startRest])
        #expect(status.todaySummary == TodaySummary(
            activeUseSeconds: 12_060,
            breakScreenSeconds: 2_220,
            awaySeconds: 1_200,
            unknownSeconds: 2_520
        ))

        let today = store.today()
        #expect(today.status == status)
        #expect(
            today.timeline.elapsedDuration(for: .plannedFocus) == 3_600
        )
        #expect(
            today.ambientSnapshot
                == store.ambient(at: fixture.now)
        )
    }

    private func makeFixture() throws -> (
        now: Date,
        clock: ClockReading,
        sessionState: SessionState,
        timeline: TodayTimeline
    ) {
        let now = Date(timeIntervalSince1970: 18_000)
        let scopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000002c0"
        )!
        let clock = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 3_700
            )
        )
        let intent = Intent(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000200")!,
            kind: .focus,
            source: .routine,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 14_400),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 100
                ),
                plannedDuration: 5_520
            )
        )
        let timeline = try TodayTimeline(
            axisStart: Date(timeIntervalSince1970: 0),
            axisEnd: Date(timeIntervalSince1970: 28_800),
            observationBoundary: now,
            observedCoverage: .complete,
            segments: [
                TimelineSegment(
                    id: "planned-focus",
                    lane: .planned,
                    category: .plannedFocus,
                    start: Date(timeIntervalSince1970: 0),
                    end: Date(timeIntervalSince1970: 21_000),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-active",
                    lane: .observed,
                    category: .activeUse,
                    start: Date(timeIntervalSince1970: 0),
                    end: Date(timeIntervalSince1970: 10_000),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-break",
                    lane: .observed,
                    category: .breakScreenVisible,
                    start: Date(timeIntervalSince1970: 10_000),
                    end: Date(timeIntervalSince1970: 12_220),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-away",
                    lane: .observed,
                    category: .away,
                    start: Date(timeIntervalSince1970: 12_220),
                    end: Date(timeIntervalSince1970: 13_420),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-unknown",
                    lane: .observed,
                    category: .unknown,
                    start: Date(timeIntervalSince1970: 13_420),
                    end: Date(timeIntervalSince1970: 15_940),
                    disposition: .elapsed
                ),
                TimelineSegment(
                    id: "observed-active-late",
                    lane: .observed,
                    category: .activeUse,
                    start: Date(timeIntervalSince1970: 15_940),
                    end: now,
                    disposition: .elapsed
                ),
            ]
        )
        let sessionState = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 1,
            commandResultsByID: [:]
        )
        return (now, clock, sessionState, timeline)
    }
}
