import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Schedule notification backup")
struct ScheduleNotificationTests {
    @Test("The backup plan contains future occurrences with stable IDs")
    func futureNotificationPlan() throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let ruleID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000740"
        )!
        let rule = ScheduleRule(
            id: ruleID,
            revision: 3,
            kind: .rest,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 0),
            duration: 600,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 600,
            timeZoneMode: .floatingLocal
        )
        let start = try localDate(
            "2026-07-27T09:00:00",
            timeZone: timeZone
        )
        let end = try localDate(
            "2026-08-04T09:00:00",
            timeZone: timeZone
        )
        let firstDelivery = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )

        let requests = ScheduleNotificationPlanner.requests(
            after: start,
            through: end,
            rules: [rule],
            timeZone: timeZone
        )

        #expect(requests.count == 2)
        #expect(
            requests.map(\.identifier)
                == [
                    "gentle-loop.schedule.00000000-0000-0000-0000-000000000740.3.2026-07-27",
                    "gentle-loop.schedule.00000000-0000-0000-0000-000000000740.3.2026-08-03",
                ]
        )
        #expect(requests.map(\.kind) == [.rest, .rest])
        #expect(requests.first?.deliveryDate == firstDelivery)
    }

    @Test("An occurrence that already began is not scheduled as a backup")
    func begunOccurrenceIsExcluded() throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let now = try localDate(
            "2026-07-27T10:00:00",
            timeZone: timeZone
        )
        let rule = ScheduleRule(
            id: UUID(),
            revision: 0,
            kind: .focus,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 0),
            duration: 1_800,
            enabled: true,
            startPolicy: .autoStart,
            gracePeriod: 600,
            timeZoneMode: .floatingLocal
        )

        let requests = ScheduleNotificationPlanner.requests(
            after: now,
            through: now.addingTimeInterval(6 * 24 * 60 * 60),
            rules: [rule],
            timeZone: timeZone
        )

        #expect(requests.isEmpty)
    }

    @Test("A materialized logical slot is not rescheduled after editing")
    func materializedSlotIsExcludedAcrossRuleRevisions() throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let ruleID = UUID(
            uuidString: "00000000-0000-0000-0000-000000000742"
        )!
        let now = try localDate(
            "2026-07-27T09:00:00",
            timeZone: timeZone
        )
        let editedRule = ScheduleRule(
            id: ruleID,
            revision: 2,
            kind: .focus,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 0),
            duration: 1_800,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 600,
            timeZoneMode: .floatingLocal
        )
        let originalSlot = ScheduleOccurrenceID(
            ruleID: ruleID,
            ruleRevision: 1,
            logicalLocalDate: "2026-07-27"
        ).logicalSlot

        let requests = ScheduleNotificationPlanner.requests(
            after: now,
            through: now.addingTimeInterval(24 * 60 * 60),
            rules: [editedRule],
            timeZone: timeZone,
            excludingLogicalSlots: [originalSlot]
        )

        #expect(requests.isEmpty)
    }

    @Test("Pausing reminders clears scheduled notification backups")
    @MainActor
    func pauseClearsNotificationBackups() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let now = try localDate(
            "2026-07-27T09:00:00",
            timeZone: timeZone
        )
        let rule = ScheduleRule(
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000741"
            )!,
            revision: 0,
            kind: .focus,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 0),
            duration: 1_800,
            enabled: true,
            startPolicy: .autoStart,
            gracePeriod: 600,
            timeZoneMode: .floatingLocal
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 100
            )
        )
        let scheduler = RecordingScheduleNotificationScheduler()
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
            clock: { reading },
            workdayRules: DefaultWorkdaySchedule.rules,
            scheduleRules: [rule],
            scheduleNotificationScheduler: scheduler,
            makeID: UUID.init
        )

        await store.startRuntime()
        #expect(await scheduler.lastBatch()?.isEmpty == false)

        _ = await store.send(.pauseReminders)

        #expect(await scheduler.lastBatch() == [])
    }

    @Test("Launch clears stale notifications even with no schedule")
    @MainActor
    func emptyScheduleClearsStaleRequests() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let now = try localDate(
            "2026-07-27T09:00:00",
            timeZone: timeZone
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 100
            )
        )
        let scheduler = RecordingScheduleNotificationScheduler()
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
            clock: { reading },
            scheduleNotificationScheduler: scheduler,
            makeID: UUID.init
        )

        await store.startRuntime()

        #expect(await scheduler.lastBatch() == [])
    }

    @Test("Removing the final schedule clears notification backups")
    @MainActor
    func removingFinalScheduleClearsBackups() async throws {
        let timeZone = TimeZone(
            identifier: "America/Vancouver"
        )!
        let now = try localDate(
            "2026-07-27T09:00:00",
            timeZone: timeZone
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 100
            )
        )
        let rule = ScheduleRule(
            id: UUID(),
            revision: 0,
            kind: .focus,
            weekdays: [.monday],
            localStartTime: LocalTime(hour: 10, minute: 0),
            duration: 1_800,
            enabled: true,
            startPolicy: .notify,
            gracePeriod: 600,
            timeZoneMode: .floatingLocal
        )
        let scheduler = RecordingScheduleNotificationScheduler()
        var initial = GentleLoopConfiguration.fresh {
            UUID()
        }
        for source in DefaultWorkdaySchedule.rules {
            let index = try #require(
                initial.workdayRules.firstIndex {
                    $0.weekday == source.weekday
                }
            )
            let editableRule = initial.workdayRules[index]
            initial.workdayRules[index] = WorkdayRule(
                id: editableRule.id,
                revision: editableRule.revision,
                weekday: source.weekday,
                enabled: source.enabled,
                localStartTime: source.localStartTime,
                localEndTime: source.localEndTime
            )
        }
        initial.scheduleRules = [rule]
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
            clock: { reading },
            configuration: initial,
            scheduleNotificationScheduler: scheduler,
            makeID: UUID.init
        )
        await store.startRuntime()
        #expect(await scheduler.lastBatch()?.isEmpty == false)
        var updatedDraft = GentleLoopConfigurationDraft(initial)
        updatedDraft.schedules = []
        let updated = try updatedDraft.configuration()

        try await store.updateConfiguration(updated)

        #expect(await scheduler.lastBatch() == [])
    }

    @Test(
        "Denied authorization still removes previously owned requests"
    )
    func deniedAuthorizationStillRemovesOwnedRequests() async throws {
        let center = DeniedScheduleNotificationCenter()
        let scheduler = SystemScheduleNotificationScheduler(
            center: center
        )
        let now = Date(timeIntervalSince1970: 1_785_321_600)

        try await scheduler.replacePending(
            with: [
                ScheduleNotificationRequest(
                    identifier: "gentle-loop.schedule.new",
                    kind: .rest,
                    deliveryDate: now.addingTimeInterval(60)
                ),
            ],
            now: now
        )

        #expect(
            center.events
                == [
                    .loadedPending,
                    .removed([
                        "gentle-loop.schedule.old",
                    ]),
                    .checkedAuthorization,
                ]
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

private actor RecordingScheduleNotificationScheduler:
    ScheduleNotificationScheduling
{
    private var batches: [[ScheduleNotificationRequest]] = []

    func replacePending(
        with requests: [ScheduleNotificationRequest],
        now _: Date
    ) {
        batches.append(requests)
    }

    func lastBatch() -> [ScheduleNotificationRequest]? {
        batches.last
    }
}

private final class DeniedScheduleNotificationCenter:
    ScheduleNotificationCenterServing,
    @unchecked Sendable
{
    enum Event: Equatable {
        case loadedPending
        case removed([String])
        case checkedAuthorization
        case added
    }

    private let lock = NSLock()
    private var recordedEvents: [Event] = []

    var events: [Event] {
        lock.withLock {
            recordedEvents
        }
    }

    func pendingRequestIdentifiers() async -> [String] {
        record(.loadedPending)
        return [
            "gentle-loop.schedule.old",
            "another-app.request",
        ]
    }

    func removePendingRequestIdentifiers(
        _ identifiers: [String]
    ) {
        record(.removed(identifiers))
    }

    func authorizationAllowsDelivery() async -> Bool {
        record(.checkedAuthorization)
        return false
    }

    func add(
        _ request: ScheduleNotificationRequest,
        now: Date
    ) async throws {
        record(.added)
    }

    private func record(_ event: Event) {
        lock.withLock {
            recordedEvents.append(event)
        }
    }
}
