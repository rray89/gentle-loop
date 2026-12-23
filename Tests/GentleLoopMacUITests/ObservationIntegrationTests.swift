import AppKit
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Observed history integration")
@MainActor
struct ObservationIntegrationTests {
    @Test("System idle backdates Away to last input and recovers")
    func systemIdleBackdatesAway() async throws {
        let timeZone = try #require(
            TimeZone(identifier: "America/Vancouver")
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = try #require(calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: 2026,
            month: 7,
            day: 29,
            hour: 10
        )))
        let clock = ClockBox(date: now)
        let idle = IdleDurationBox(0)
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: clock.read,
            systemIdleDuration: { idle.value },
            workdayRules: DefaultWorkdaySchedule.rules,
            makeID: UUID.init
        )

        await store.startRuntime()
        clock.advance(by: 6 * 60)
        idle.value = 5 * 60
        await store.synchronizeRuntime()

        #expect(
            store.sessionState.presenceTransitions.map(\.bucket)
                == [.activeUse, .away]
        )
        #expect(
            store.sessionState.presenceTransitions.last?.at
                == now.addingTimeInterval(60)
        )

        clock.advance(by: 2)
        idle.value = 0
        await store.synchronizeRuntime()

        #expect(
            store.sessionState.presenceTransitions.last?.bucket
                == .activeUse
        )
        #expect(
            store.sessionState.presenceTransitions.last?.at
                == clock.date
        )
    }

    @Test("Unavailable aggregate idle evidence records Unknown")
    func unavailableIdleIsUnknown() async throws {
        let rig = try Rig()
        await rig.store.startRuntime()

        rig.clock.advance(by: 60)
        rig.idle.value = nil
        await rig.store.synchronizeRuntime()

        #expect(
            rig.store.sessionState.presenceTransitions.last?.bucket
                == .unknown
        )
    }

    @Test("Runtime boundaries persist active, break, away, and Unknown truth")
    func runtimeRecordsPresenceTruth() async throws {
        let rig = try Rig()

        await rig.store.startRuntime()
        let workdayID = try #require(
            rig.store.sessionState.currentWorkdayInstanceID
        )
        #expect(
            rig.store.sessionState.presenceTransitions.last?.bucket
                == .activeUse
        )

        rig.clock.advance(by: 60)
        await rig.store.updateBreakPresentationVisibility(true)
        #expect(
            rig.store.sessionState.presenceTransitions.last?.bucket
                == .breakScreenVisible
        )

        rig.clock.advance(by: 60)
        rig.presence.value = .away
        await rig.store.synchronizeRuntime()
        #expect(
            rig.store.sessionState.presenceTransitions.last?.bucket
                == .away
        )

        rig.clock.advance(by: 60)
        rig.presence.value = .unknown
        await rig.store.synchronizeRuntime()
        #expect(
            rig.store.sessionState.presenceTransitions.last?.bucket
                == .unknown
        )
        #expect(
            Set(
                rig.store.sessionState.presenceTransitions.map(
                    \.workdayInstanceID
                )
            ) == [workdayID]
        )
    }

    @Test("Today summary projects durable presence instead of fabricated use")
    func todaySummaryUsesPresenceHistory() async throws {
        let rig = try Rig()
        await rig.store.startRuntime()

        rig.clock.advance(by: 5 * 60)
        rig.presence.value = .away
        await rig.store.synchronizeRuntime()
        rig.clock.advance(by: 5 * 60)
        await rig.store.synchronizeRuntime()

        let summary = rig.store.status().todaySummary
        #expect(summary.activeUseSeconds == 5 * 60)
        #expect(summary.breakScreenSeconds == 0)
        #expect(summary.awaySeconds == 5 * 60)
        #expect(summary.unknownSeconds == 60 * 60)
        #expect(
            summary.activeUseSeconds
                + summary.breakScreenSeconds
                + summary.awaySeconds
                + summary.unknownSeconds
                == 70 * 60
        )
    }

    @Test("Session-inactive and unconfirmed screen state are Unknown")
    func trackerSeparatesUnknownFromAway() {
        var tracker = DeadlinePresenceTracker()
        #expect(tracker.observationPresence == .active)

        tracker.add(.sleeping)
        #expect(tracker.observationPresence == .away)

        tracker.add(.sessionInactive)
        #expect(tracker.observationPresence == .unknown)

        tracker.remove(.sessionInactive)
        tracker.add(.screenStateUnconfirmed)
        #expect(tracker.observationPresence == .unknown)
    }

    @Test("App Delete History retains only the fresh paused lineage")
    func appDeletesHistoryTransactionally() async throws {
        let rig = try Rig()
        await rig.store.startRuntime()
        rig.clock.advance(by: 5 * 60)
        rig.presence.value = .away
        await rig.store.synchronizeRuntime()
        let deletionDate = rig.clock.date

        _ = await rig.store.send(.deleteHistory)

        #expect(rig.store.sessionState.completedIntents.isEmpty)
        #expect(rig.store.sessionState.workdayInstances.count == 1)
        #expect(
            rig.store.sessionState.workdayInstances.first?.startAt
                == deletionDate
        )
        #expect(
            rig.store.sessionState.presenceTransitions.map(\.bucket)
                == [.away]
        )
        #expect(
            rig.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
        #expect(rig.store.timeline.axisStart == deletionDate)
        #expect(rig.store.timeline.observationBoundary == deletionDate)
        #expect(rig.store.timeline.segments(in: .observed).isEmpty)
    }

    @Test("History retention changes through the shared serialized store")
    func appChangesRetentionPolicy() async throws {
        let rig = try Rig()
        await rig.store.startRuntime()

        _ = await rig.store.send(
            .setHistoryRetention(.forever)
        )

        #expect(
            rig.store.sessionState.historyRetentionPolicy == .forever
        )
        #expect(rig.store.insights().retentionPolicy == .forever)
    }

    @Test("Lock and unlock push exact presence boundaries while paused")
    func lifecycleNotificationsPushPresenceWhilePaused() async throws {
        let rig = try Rig()
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let monitor = SystemDeadlinePresenceMonitor(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            systemCenter: NotificationCenter(),
            queryScreenLockState: { false },
            readClock: rig.clock.read
        )
        monitor.onPresenceBoundary = { boundary in
            await rig.store.synchronizePresenceBoundary(boundary)
        }
        await rig.store.startRuntime()
        _ = await rig.store.send(.deleteHistory)

        rig.clock.advance(by: 60)
        let lockedAt = rig.clock.date
        distributedCenter.post(
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        await monitor.waitForPendingPresenceBoundaries()

        rig.clock.advance(by: 6 * 60 * 60)
        let unlockedAt = rig.clock.date
        distributedCenter.post(
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        await monitor.waitForPendingPresenceBoundaries()

        #expect(rig.store.sessionState.activeIntent == nil)
        let transitions = rig.store.sessionState.presenceTransitions
        #expect(transitions.map(\.bucket) == [
            .activeUse,
            .away,
            .activeUse,
        ])
        #expect(transitions[1].at == lockedAt)
        #expect(transitions[2].at == unlockedAt)
    }
}

private final class ClockBox {
    private let scopeID = UUID()
    private(set) var date: Date
    private(set) var seconds: TimeInterval = 10_000

    init(date: Date) {
        self.date = date
    }

    func advance(by duration: TimeInterval) {
        date = date.addingTimeInterval(duration)
        seconds += duration
    }

    func read() -> ClockReading {
        ClockReading(
            wallTime: date,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: seconds
            )
        )
    }
}

private final class PresenceBox {
    var value = ObservationPresence.active
}

private final class IdleDurationBox: @unchecked Sendable {
    var value: TimeInterval?

    init(_ value: TimeInterval?) {
        self.value = value
    }
}

@MainActor
private struct Rig {
    let clock: ClockBox
    let presence: PresenceBox
    let idle: IdleDurationBox
    let store: GentleLoopAppStore

    init() throws {
        let presence = PresenceBox()
        self.presence = presence
        let idle = IdleDurationBox(0)
        self.idle = idle
        let timeZone = try #require(
            TimeZone(identifier: "America/Vancouver")
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = try #require(calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: 2026,
            month: 7,
            day: 29,
            hour: 10
        )))
        clock = ClockBox(date: now)
        let workdayRule = WorkdayRule(
            id: UUID(),
            revision: 0,
            weekday: .wednesday,
            enabled: true,
            localStartTime: LocalTime(hour: 9, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )
        store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: clock.read,
            deadlinePresence: {
                presence.value == .active ? .active : .away
            },
            observationPresence: {
                presence.value
            },
            systemIdleDuration: {
                idle.value
            },
            workdayRules: [workdayRule],
            makeID: UUID.init
        )
    }
}
