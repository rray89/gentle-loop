import Foundation
import Testing
import UserNotifications

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Selected-day reminder coordinator")
struct SelectedDayPlanReminderCoordinatorTests {
    @Test("unrelated authored revisions preserve delivered, pending and answered native reminder evidence across relaunch",
          arguments: [SelectedDayPlanTransitionStatus.headsUpDelivered, .pending, .continuedByUser])
    @MainActor
    func unrelatedEditsPreserveTransition(_ status: SelectedDayPlanTransitionStatus) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-reminder-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "store.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: url)
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                        localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 20, minute: 0))
        }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
            scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: TimeZone.gmt.identifier, baselineRules: rules))
        try repository.install(M3DataSnapshot(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: UUID(), configuration: try JSONEncoder().encode(configuration), session: nil, onboarding: nil, activeExecutionID: nil), quarantine: []))
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(isEnabled: true, startMinute: 540, endMinute: 1_200)
        let zone = TimeZone(secondsFromGMT: 0)!
        let store = M3SelectedDayPlanStore(repository: repository, timeZone: zone)
        let source = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 780, endMinute: 840, note: "Write")
        let rest = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 840, endMinute: 855, note: "Rest")
        let later = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 960, endMinute: 990, note: "Later")
        try store.replace(.init(date: day, revision: 1, blocks: [source, rest, later]), expectedRevision: 0)
        let editAt = instant(hour: status == .headsUpDelivered ? 13 : 14, minute: status == .headsUpDelivered ? 56 : 0)
        let service = PlanCommandService(store: store, workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday),
                                         editPolicy: .unstarted(now: { editAt }, timeZoneIdentifier: zone.identifier))
        let occurrences = M3SelectedDayPlanReminderOccurrenceStore(repository: repository)
        let coordinator = SelectedDayPlanReminderCoordinator(planService: service, timeZone: zone, occurrenceStore: occurrences)
        try coordinator.refresh(at: instant(hour: 13, minute: 55))
        #expect(coordinator.lastDeliveries == [.headsUp])
        if status != .headsUpDelivered { try coordinator.refresh(at: instant(hour: 14, minute: 0)) }
        if status == .continuedByUser { coordinator.respond(.continueCurrent) }

        let renamed = SelectedDayPlanBlock(id: later.id, kind: later.kind, startMinute: later.startMinute, endMinute: later.endMinute, note: "Renamed later")
        let added = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 1_020, endMinute: 1_035, note: "New future block")
        // Multiple authored revisions happen before the coordinator's next tick.
        let renamedPlan = try service.save(blocks: [source, rest, renamed], for: day, expectedRevision: 1, within: workday)
        let addedPlan = try service.save(blocks: renamedPlan.blocks + [added], for: day, expectedRevision: 2, within: workday)
        _ = try service.delete(added, for: day, expectedRevision: addedPlan.revision, within: workday)
        #expect(try occurrences.load(for: day).first?.planRevision == 4)
        try coordinator.refresh(at: editAt)
        #expect(coordinator.transitionStatus == status)
        #expect(coordinator.lastDeliveries.isEmpty)

        let reopened = try CoreDataM3DataRepository.open(storeURL: url)
        let reopenedService = PlanCommandService(store: M3SelectedDayPlanStore(repository: reopened, timeZone: zone),
                                                workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday))
        let relaunched = SelectedDayPlanReminderCoordinator(planService: reopenedService, timeZone: zone,
            occurrenceStore: M3SelectedDayPlanReminderOccurrenceStore(repository: reopened))
        try relaunched.refresh(at: editAt)
        #expect(relaunched.transitionStatus == status)
        #expect(relaunched.lastDeliveries.isEmpty)
        try relaunched.refresh(at: instant(hour: 14, minute: 5))
        #expect(relaunched.lastDeliveries == (status == .continuedByUser ? [] : [.finalReminder]))
        try relaunched.refresh(at: instant(hour: 14, minute: 6))
        #expect(relaunched.lastDeliveries.isEmpty)
        #expect(try reopenedService.load(for: day).blocks == [source, rest, renamed])
        #expect(try reopened.loadSnapshot().actualIntervals.isEmpty)
    }

    @Test("Reminder preview uses a Foundation-fixture time after observed coverage")
    func reminderPreviewLaunchTimeIsValidForItsProductionFixture() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(
            contentsOf: repository.appending(path: "script/build_and_run.sh"),
            encoding: .utf8
        )

        #expect(script.contains(
            "open_reminder_preview_at 2026-08-12T13:55:00Z"
        ))
    }

    @Test("Coordinator delivers the heads-up then exposes the transition action prompt without saving the plan")
    @MainActor
    func coordinatorAdvancesOneCurrentDayRuntimeWithoutPlanWrites() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-reminder-coordinator-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday)
        )
        let source = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 9 * 60, endMinute: 10 * 60,
            note: "Write"
        )
        let next = SelectedDayPlanBlock(
            id: UUID(), kind: .rest,
            startMinute: 10 * 60, endMinute: 10 * 60 + 15,
            note: "Rest"
        )
        let saved = try service.save(
            blocks: [source, next],
            for: date,
            expectedRevision: 0,
            within: workday
        )
        let coordinator = SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!
        )

        try coordinator.refresh(at: instant(hour: 9, minute: 55))
        #expect(coordinator.presentation == .headsUp)
        try coordinator.refresh(at: instant(hour: 10, minute: 0))
        #expect(coordinator.presentation == .actionPrompt)
        #expect(coordinator.transitionStatus == .pending)
        #expect(try service.load(for: date) == saved)
    }

    @Test("Coordinator Continue retains an execution-only Rest adjustment without saving")
    @MainActor
    func coordinatorContinueLeavesPersistedPlanUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-reminder-continue-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday)
        )
        let source = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 13 * 60, endMinute: 14 * 60, note: "Write"
        )
        let rest = SelectedDayPlanBlock(
            id: UUID(), kind: .rest,
            startMinute: 14 * 60, endMinute: 14 * 60 + 15, note: "Rest"
        )
        let saved = try service.save(
            blocks: [source, rest], for: date, expectedRevision: 0,
            within: workday
        )
        let coordinator = SelectedDayPlanReminderCoordinator(
            planService: service, timeZone: TimeZone(identifier: "UTC")!
        )

        try coordinator.refresh(at: instant(hour: 13, minute: 55))
        try coordinator.refresh(at: instant(hour: 14, minute: 0))
        try coordinator.refresh(at: instant(hour: 14, minute: 5))
        coordinator.respond(.continueCurrent)

        #expect(coordinator.transitionStatus == .continuedByUser)
        #expect(coordinator.dailyExecutionSchedule.restAdjustment == .shortened(
            blockID: rest.id,
            startMinute: 14 * 60 + 5,
            endMinute: 14 * 60 + 15
        ))
        #expect(try service.load(for: date) == saved)
    }

    @Test("System fallback maps only the same three explicit reminder actions")
    @MainActor
    func systemFallbackActionContractHasNoImplicitResponse() {
        #expect(
            SelectedDayPlanReminderNotificationFallback.action(
                for: SelectedDayPlanReminderNotificationFallback
                    .startActionIdentifier
            ) == .startNext
        )
        #expect(
            SelectedDayPlanReminderNotificationFallback.action(
                for: SelectedDayPlanReminderNotificationFallback
                    .skipActionIdentifier
            ) == .skipNext
        )
        #expect(
            SelectedDayPlanReminderNotificationFallback.action(
                for: SelectedDayPlanReminderNotificationFallback
                    .continueActionIdentifier
            ) == .continueCurrent
        )
        #expect(
            SelectedDayPlanReminderNotificationFallback.action(
                for: UNNotificationDefaultActionIdentifier
            ) == nil
        )
    }

    @Test("Fallback A delivers only a non-actionable heads-up and actionable final")
    @MainActor
    func systemFallbackUsesExactlyTwoApprovedDeliveries() async {
        let delivery = TestReminderNotificationDelivery()
        let fallback = SelectedDayPlanReminderNotificationFallback(
            delivery: delivery
        )

        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "transition")
        fallback.deliverIfNeeded(.actionPrompt, transitionIdentifier: "transition")
        fallback.deliverIfNeeded(.finalActionPrompt, transitionIdentifier: "transition")
        await Task.yield()

        #expect(delivery.requests.count == 2)
        #expect(delivery.requests[0].content.categoryIdentifier.isEmpty)
        #expect(
            delivery.requests[1].content.categoryIdentifier
                == SelectedDayPlanReminderNotificationFallback.categoryIdentifier
        )
    }

    @Test("Fallback replaces a prior transition notification before delivering a new heads-up")
    @MainActor
    func systemFallbackScopesDeduplicationToTransition() async {
        let delivery = TestReminderNotificationDelivery()
        let fallback = SelectedDayPlanReminderNotificationFallback(
            delivery: delivery
        )

        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "first")
        await Task.yield()
        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "second")
        await Task.yield()

        #expect(delivery.requests.count == 2)
        #expect(delivery.removedDeliveredIdentifiers.contains(
            "gentle-loop.selected-day-transition.fallback:first"
        ))
        #expect(delivery.requests[1].identifier.hasSuffix(":second"))
    }

    @Test("A delayed obsolete fallback completion cannot reclaim the newer transition")
    @MainActor
    func systemFallbackIgnoresOutOfOrderCompletion() async {
        let delivery = DelayedReminderNotificationDelivery()
        let fallback = SelectedDayPlanReminderNotificationFallback(
            delivery: delivery
        )

        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "first")
        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "second")
        delivery.completeRequest(at: 0)
        delivery.completeRequest(at: 1)
        await Task.yield()
        fallback.deliverIfNeeded(.finalActionPrompt, transitionIdentifier: "second")

        #expect(delivery.requests.count == 3)
        #expect(delivery.requests[2].identifier.hasSuffix(":second"))
        #expect(delivery.removedDeliveredIdentifiers.contains(
            "gentle-loop.selected-day-transition.fallback:first"
        ))
    }

    @Test("A failed fallback add releases ownership so the next refresh retries")
    @MainActor
    func systemFallbackRetriesAfterDeliveryFailure() async {
        let delivery = DelayedReminderNotificationDelivery()
        let fallback = SelectedDayPlanReminderNotificationFallback(
            delivery: delivery
        )

        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "transition")
        delivery.completeRequest(at: 0, error: CocoaError(.fileWriteUnknown))
        await Task.yield()
        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "transition")

        #expect(delivery.requests.count == 2)
    }

    @Test("A stale heads-up failure cannot release a newer final fallback request")
    @MainActor
    func systemFallbackKeepsFinalOwnershipAfterDelayedHeadsUpFailure() async {
        let delivery = DelayedReminderNotificationDelivery()
        let fallback = SelectedDayPlanReminderNotificationFallback(
            delivery: delivery
        )

        fallback.deliverIfNeeded(.headsUp, transitionIdentifier: "transition")
        fallback.deliverIfNeeded(.finalActionPrompt, transitionIdentifier: "transition")
        delivery.completeRequest(at: 0, error: CocoaError(.fileWriteUnknown))
        await Task.yield()
        fallback.deliverIfNeeded(.finalActionPrompt, transitionIdentifier: "transition")

        #expect(delivery.requests.count == 2)
    }

    @Test("Foreground delivery falls back only after both independent surfaces fail")
    func foregroundDeliveryOutcomeKeepsEitherSurfacePrimary() {
        #expect(!SelectedDayPlanReminderForegroundDeliveryOutcome(
            companionDelivered: true,
            toastDelivered: false
        ).requiresSystemFallback)
        #expect(!SelectedDayPlanReminderForegroundDeliveryOutcome(
            companionDelivered: false,
            toastDelivered: true
        ).requiresSystemFallback)
        #expect(SelectedDayPlanReminderForegroundDeliveryOutcome(
            companionDelivered: false,
            toastDelivered: false
        ).requiresSystemFallback)
    }

    @Test("A fresh process does not synthesize a late reminder and Start advances to the next eligible pair")
    @MainActor
    func coordinatorAvoidsLateReplayAndAdvancesAfterStart() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-reminder-sequence-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday)
        )
        let focus = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 9 * 60, endMinute: 10 * 60, note: "Write"
        )
        let rest = SelectedDayPlanBlock(
            id: UUID(), kind: .rest,
            startMinute: 10 * 60, endMinute: 11 * 60, note: "Rest"
        )
        let laterFocus = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 11 * 60, endMinute: 12 * 60, note: "Review"
        )
        _ = try service.save(
            blocks: [focus, rest, laterFocus], for: date, expectedRevision: 0,
            within: workday
        )

        let lateLaunch = SelectedDayPlanReminderCoordinator(
            planService: service, timeZone: TimeZone(identifier: "UTC")!
        )
        try lateLaunch.refresh(at: instant(hour: 10, minute: 5))
        #expect(lateLaunch.presentation == .none)

        let coordinator = SelectedDayPlanReminderCoordinator(
            planService: service, timeZone: TimeZone(identifier: "UTC")!
        )
        try coordinator.refresh(at: instant(hour: 9, minute: 55))
        try coordinator.refresh(at: instant(hour: 10, minute: 0))
        coordinator.respond(.skipNext, matching: "stale-transition")
        #expect(coordinator.transitionStatus == .pending)
        coordinator.respond(.startNext)
        try coordinator.refresh(at: instant(hour: 10, minute: 55))

        #expect(coordinator.presentation == .headsUp)
        #expect(coordinator.transitionStatus == .headsUpDelivered)
    }

    @Test("Persisted pending occurrence restores the final reminder after relaunch")
    @MainActor
    func coordinatorRecoversPendingOccurrenceAtGrace() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-reminder-recovery-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root.appending(path: "plans")),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday)
        )
        let source = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 13 * 60, endMinute: 14 * 60, note: "Write"
        )
        let rest = SelectedDayPlanBlock(
            id: UUID(), kind: .rest,
            startMinute: 14 * 60, endMinute: 14 * 60 + 15, note: "Rest"
        )
        _ = try service.save(
            blocks: [source, rest], for: date, expectedRevision: 0,
            within: workday
        )
        let occurrences = FileSelectedDayPlanReminderOccurrenceStore(
            rootURL: root.appending(path: "occurrences")
        )
        let first = SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!,
            occurrenceStore: occurrences
        )
        try first.refresh(at: instant(hour: 13, minute: 55))
        try first.refresh(at: instant(hour: 14, minute: 0))
        #expect(first.transitionStatus == .pending)

        let relaunched = SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!,
            occurrenceStore: occurrences
        )
        try relaunched.refresh(at: instant(hour: 14, minute: 5))

        #expect(relaunched.presentation == .finalActionPrompt)
        #expect(relaunched.transitionStatus == .pendingAfterFinalReminder)
        #expect(try service.load(for: date).blocks == [source, rest])
    }

    @Test("Unchanged reminder ticks do not repeat durable occurrence writes")
    @MainActor
    func coordinatorPersistsOnlyMeaningfulOccurrenceChanges() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-reminder-write-count-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root.appending(path: "plans")),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: workday)
        )
        let source = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 9 * 60, endMinute: 10 * 60, note: "Write"
        )
        let rest = SelectedDayPlanBlock(
            id: UUID(), kind: .rest,
            startMinute: 10 * 60, endMinute: 10 * 60 + 15, note: "Rest"
        )
        _ = try service.save(
            blocks: [source, rest], for: date, expectedRevision: 0,
            within: workday
        )
        let occurrences = CountingReminderOccurrenceStore()
        let coordinator = SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!,
            occurrenceStore: occurrences
        )

        try coordinator.refresh(at: instant(hour: 9, minute: 55))
        try coordinator.refresh(at: instant(hour: 9, minute: 56))
        try coordinator.refresh(at: instant(hour: 9, minute: 57))

        #expect(occurrences.saveCount == 1)
    }

    private func instant(hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            timeZone: calendar.timeZone,
            year: 2026, month: 8, day: 12,
            hour: hour, minute: minute
        ))!
    }
}

private final class TestReminderNotificationDelivery:
    SelectedDayPlanReminderNotificationDelivering,
    @unchecked Sendable
{
    private(set) var requests: [UNNotificationRequest] = []
    private(set) var removedDeliveredIdentifiers: [String] = []

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removedDeliveredIdentifiers.append(contentsOf: identifiers)
    }

    func add(
        _ request: UNNotificationRequest,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        requests.append(request)
        completionHandler(nil)
    }
}

private final class CountingReminderOccurrenceStore:
    SelectedDayPlanReminderOccurrenceStoring,
    @unchecked Sendable
{
    private(set) var occurrences: [SelectedDayPlanReminderOccurrence] = []
    private(set) var saveCount = 0

    func load(for date: SelectedDayPlanDate) throws -> [SelectedDayPlanReminderOccurrence] {
        occurrences.filter { $0.date == date }
    }

    func save(_ occurrence: SelectedDayPlanReminderOccurrence) throws {
        saveCount += 1
        occurrences.removeAll {
            $0.sourceBlockID == occurrence.sourceBlockID
                && $0.nextBlockID == occurrence.nextBlockID
        }
        occurrences.append(occurrence)
    }
}

private final class DelayedReminderNotificationDelivery:
    SelectedDayPlanReminderNotificationDelivering,
    @unchecked Sendable
{
    private(set) var requests: [UNNotificationRequest] = []
    private(set) var removedDeliveredIdentifiers: [String] = []
    private var completions: [@Sendable (Error?) -> Void] = []

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removedDeliveredIdentifiers.append(contentsOf: identifiers)
    }

    func add(
        _ request: UNNotificationRequest,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        requests.append(request)
        completions.append(completionHandler)
    }

    func completeRequest(at index: Int, error: Error? = nil) {
        completions[index](error)
    }
}
