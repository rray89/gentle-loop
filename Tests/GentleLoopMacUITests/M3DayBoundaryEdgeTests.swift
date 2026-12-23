#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B02 daily ownership edge contracts") @MainActor
struct M3DayBoundaryEdgeTests {
    @Test("One real Away lifecycle owns two daily Actual slices without carrying Pending or inferring missed decisions")
    func awayAcrossAdjacentWorkdays() throws {
        let f = try M3DayBoundaryLabAuthority(
            kind: .focus, policy: .automatic,
            oldBlocks: M3DayBoundaryLabScenario.focusPending.oldBlocks)
        defer { try? f.close() }
        let boundary = M3DayBoundaryService(repository: f.repository)
        _ = try boundary.apply(#require(try boundary.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let ask = M3AskFirstRuntimeService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        _ = try ask.advance(at: reading(f.start.addingTimeInterval(600)), topology: .asymmetric, retryDelay: .oneMinute)
        let originalPending = try #require(try M3PendingPayload.current(in: f.repository.loadSnapshot().actionEvents))
        #expect(originalPending.status == .awaitingDecision)
        let actions = M3RuntimeActionService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        let away = try M3AwayCoordinator(
            repository: f.repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: f.repository, fallbackTimeZone: f.deviceZone),
            readClock: { self.reading(f.start) }, applyRuntime: { try actions.apply($0) })
        let awayAt = f.start.addingTimeInterval(900)
        let entered = away.makeLabBoundary(change: .reasonsChanged(added: [.locked], removed: []), reading: reading(awayAt))
        _ = try away.receive(entered)
        let enteredSnapshot = try f.repository.loadSnapshot()
        let lifecycleID = try #require(enteredSnapshot.lifecycleIntervals.first?.intervalID)
        let interrupted = try #require(try M3PendingPayload.current(in: enteredSnapshot.actionEvents))
        #expect(interrupted.generationID == originalPending.generationID)
        #expect(interrupted.status == .interruptedByAway)

        // The day owner must defer to A16; only the existing Away coordinator
        // may materialize intersections of its one continuous lifecycle.
        #expect(try boundary.prepare(at: reading(f.midnight), globalPolicy: .askFirst) == nil)
        #expect(try f.repository.loadSnapshot() == enteredSnapshot)
        _ = try away.advanceWorkday(to: reading(f.midnight))
        let atMidnight = try f.repository.loadSnapshot()
        let slices = atMidnight.actualIntervals.filter { $0.kind == .away }.sorted { $0.startedAt < $1.startedAt }
        #expect(slices.count == 2)
        let oldSlice = try #require(slices.first)
        let newSlice = try #require(slices.last)
        #expect(oldSlice.executionID != newSlice.executionID)
        #expect(oldSlice.startedAt == awayAt && oldSlice.endedAt == f.midnight)
        #expect(newSlice.startedAt == f.midnight && newSlice.endedAt == nil)
        #expect(oldSlice.workdaySnapshot?.localDayKey == f.day.storageKey)
        #expect(newSlice.workdaySnapshot?.localDayKey == f.nextDay.storageKey)
        #expect(atMidnight.lifecycleIntervals.count == 1)
        #expect(atMidnight.lifecycleIntervals.first?.intervalID == lifecycleID)
        #expect(atMidnight.lifecycleIntervals.first?.endedAt == nil)
        for slice in slices {
            let evidence = try JSONDecoder().decode(M3AwayActualEvidence.self, from: #require(slice.evidencePayload))
            #expect(evidence.lifecycleIntervalID == lifecycleID)
        }
        _ = try away.advanceWorkday(to: reading(f.midnight))
        #expect(try f.repository.loadSnapshot() == atMidnight)

        let returnedAt = f.midnight.addingTimeInterval(600)
        let returned = away.makeLabBoundary(change: .reasonsChanged(added: [], removed: [.locked]), reading: reading(returnedAt))
        _ = try away.receive(returned)
        let after = try f.repository.loadSnapshot()
        let current = try #require(after.actualIntervals.first { $0.endedAt == nil })
        #expect(current.kind == .focus && current.startedAt == returnedAt)
        #expect(current.workdaySnapshot?.localDayKey == f.nextDay.storageKey)
        #expect(current.plannedOccurrenceID != originalPending.occurrenceID)
        #expect(after.lifecycleIntervals.count == 1)
        #expect(after.lifecycleIntervals.first?.startedAt == awayAt)
        #expect(after.lifecycleIntervals.first?.endedAt == returnedAt)
        #expect(after.actualIntervals.first { $0.executionID == newSlice.executionID }?.endedAt == returnedAt)
        #expect(try M3PendingPayload.current(in: after.actionEvents) == interrupted)
        #expect(try M3AskFirstOutcomeEvent.all(in: after.actionEvents).isEmpty)
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try ask.startPending(expected: M3AskFirstPendingToken(originalPending), at: reading(returnedAt))
        }
        #expect(try f.repository.loadSnapshot() == after)

        let observedAt = returnedAt.addingTimeInterval(600)
        let oldDay = try f.timelineDay(f.day), nextDay = try f.timelineDay(f.nextDay)
        let oldTimeline = try M3TodayTimelineProjector.project(snapshot: after, day: oldDay, observedAt: observedAt)
        let newTimeline = try M3TodayTimelineProjector.project(snapshot: after, day: nextDay, observedAt: observedAt)
        #expect(oldTimeline.openActual == nil && oldTimeline.completedActual.count == 2)
        #expect(newTimeline.completedActual.count == 1)
        #expect(newTimeline.openActual?.interval.executionID == current.executionID)
        let oldGoals = try M3TodayGoalsProjector.project(snapshot: after, day: oldDay, observedAt: observedAt)
        let newGoals = try M3TodayGoalsProjector.project(snapshot: after, day: nextDay, observedAt: observedAt)
        #expect(oldGoals.plannedFocusSeconds == 600 && oldGoals.plannedRestSeconds == 1_200)
        #expect(oldGoals.actualFocusSeconds == 900 && oldGoals.awaySeconds == 900)
        #expect(newGoals.plannedFocusSeconds == 3_600 && newGoals.plannedRestSeconds == 0)
        #expect(newGoals.actualFocusSeconds == 600 && newGoals.awaySeconds == 600)
        #expect(oldGoals.guidedRestSeconds == 0 && newGoals.guidedRestSeconds == 0)
        #expect(oldGoals.restCreditSeconds == 900 && newGoals.restCreditSeconds == 600)
        #expect(!oldGoals.summaryReasons.contains { $0.kind == .missedNoResponse })
        #expect(!newGoals.summaryReasons.contains { $0.kind == .missedNoResponse })
        #expect(oldGoals.summaryReasons.contains { $0.kind == .awayCredit && $0.executionID == oldSlice.executionID })
        #expect(newGoals.summaryReasons.contains { $0.kind == .awayCredit && $0.executionID == newSlice.executionID })
        #expect(!oldGoals.summaryReasons.contains { $0.executionID == newSlice.executionID })
        #expect(!newGoals.summaryReasons.contains { $0.executionID == oldSlice.executionID })
        #expect(after.plannedOccurrences == enteredSnapshot.plannedOccurrences)
        try f.repository.validate()
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == after)
    }

    @Test("B01 and A23 reject overnight and overlapping authoring atomically while explicit 1440 stays valid")
    func sameDateAuthoringGuardrails() throws {
        let f = try M3DayBoundaryLabAuthority()
        defer { try? f.close() }
        let authoredAt = try SelectedDayPlanTime.instant(on: .init(year: 2026, month: 10, day: 5), minute: 540, in: f.zone)
        let plans = planService(repository: f.repository, authoredAt: authoredAt, zone: f.zone)
        let workdays = FutureWorkdayService(repository: f.repository, clock: { authoredAt }, timeZone: f.deviceZone)
        let initial = try f.repository.loadSnapshot()
        let original = try plans.load(for: f.day)
        let workday = try workdays.load(for: f.day)
        #expect(workday.workday.endMinute == 1_440)
        #expect(original.blocks.first?.endMinute == 1_440)
        #expect(initial.plannedOccurrences.first { $0.dateKey == f.day.storageKey }?.endsAt == f.midnight)
        #expect(original.resolutionEvidence?.anchorTimeZoneIdentifier == f.zone.identifier)

        for end in [0, 30] {
            #expect(throws: FutureWorkdayError.invalidTime) {
                try workdays.save(.init(isEnabled: true, startMinute: 1_410, endMinute: end), replacing: workday)
            }
            #expect(try f.repository.loadSnapshot() == initial)
            let overnight = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 1_410, endMinute: end, note: "Invalid overnight")
            #expect(throws: PlanCommandServiceError.invalidPlan(.invalidRange(overnight.id))) {
                try plans.save(blocks: [overnight], for: f.day, expectedRevision: original.revision, within: workday.workday)
            }
            #expect(try f.repository.loadSnapshot() == initial)
        }
        let first = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 1_410, endMinute: 1_430, note: "Overlap A")
        let second = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 1_420, endMinute: 1_440, note: "Overlap B")
        #expect(throws: PlanCommandServiceError.invalidPlan(.overlap(first.id, second.id))) {
            try plans.save(blocks: [first, second], for: f.day, expectedRevision: original.revision, within: workday.workday)
        }
        #expect(try f.repository.loadSnapshot() == initial)

        // Commit a new valid explicit endpoint through both real write seams.
        try workdays.save(.init(isEnabled: true, startMinute: 1_400, endMinute: 1_440), replacing: workday)
        let accepted = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 1_400, endMinute: 1_440, note: "Explicit day endpoint")
        let saved = try plans.save(blocks: [accepted], for: f.day, expectedRevision: original.revision, within: plans.workday(for: f.day))
        #expect(saved.revision == original.revision + 1)
        let after = try f.repository.loadSnapshot()
        let occurrence = try #require(after.plannedOccurrences.first { $0.occurrenceID == accepted.id })
        #expect(occurrence.dateKey == f.day.storageKey && occurrence.endsAt == f.midnight)
        #expect(occurrence.anchorTimeZoneIdentifier == f.zone.identifier)
        #expect(after.actualIntervals.isEmpty && after.actionReceipts.isEmpty)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == after)
    }

    @Test("Native rollover uses the next civil midnight on sampled 23 and 25 hour days", arguments: [true, false])
    func historicalDaylightSavingDay(spring: Bool) throws {
        let day = SelectedDayPlanDate(year: 2024, month: spring ? 3 : 11, day: spring ? 10 : 3)
        let f = try B02CivilDayFixture(day: day)
        defer { try? f.repository.shutdown() }
        let elapsed = TimeInterval((spring ? 23 : 25) * 3_600)
        #expect(f.end.timeIntervalSince(f.start) == elapsed)
        #expect(f.end != f.start.addingTimeInterval(86_400))
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let oldExecution = try #require(try f.repository.loadSnapshot().runtime?.activeExecutionID)
        let rollover = try #require(try service.prepare(at: reading(f.end), globalPolicy: .automatic))
        _ = try service.apply(rollover)
        let after = try f.repository.loadSnapshot()
        let old = try #require(after.actualIntervals.first { $0.executionID == oldExecution })
        let current = try #require(after.actualIntervals.first { $0.endedAt == nil })
        #expect(old.startedAt == f.start && old.endedAt == f.end)
        #expect(old.workdaySnapshot?.localDayKey == day.storageKey)
        #expect(current.startedAt == f.end && current.workdaySnapshot?.localDayKey == f.nextDay.storageKey)
        #expect(current.executionID != old.executionID && current.plannedOccurrenceID != old.plannedOccurrenceID)
        let selector = ConfigurationM3AwayPlanSelector(repository: f.repository, fallbackTimeZone: .gmt)
        let edges = try selector.trackingBoundaries(from: f.start, through: f.end.addingTimeInterval(600))
        #expect(edges.map(\.at) == [f.end, f.end])
        #expect(edges.map(\.startsTracking) == [false, true])
        #expect(edges.map { $0.workday.localDayKey } == [day.storageKey, f.nextDay.storageKey])
        let oldDay = try M3TodayTimelineDay(dateKey: day.storageKey, timeZoneIdentifier: f.zone.identifier, workday: old.workdaySnapshot)
        let nextDay = try M3TodayTimelineDay(dateKey: f.nextDay.storageKey, timeZoneIdentifier: f.zone.identifier, workday: current.workdaySnapshot)
        let observedAt = f.end.addingTimeInterval(600)
        let oldGoals = try M3TodayGoalsProjector.project(snapshot: after, day: oldDay, observedAt: observedAt)
        let nextGoals = try M3TodayGoalsProjector.project(snapshot: after, day: nextDay, observedAt: observedAt)
        #expect(oldGoals.plannedFocusSeconds == elapsed && oldGoals.actualFocusSeconds == elapsed)
        #expect(nextGoals.plannedFocusSeconds == 3_600 && nextGoals.actualFocusSeconds == 600)
        #expect(try M3TodayTimelineProjector.project(snapshot: after, day: oldDay, observedAt: observedAt).completedActual.count == 1)
        #expect(try M3TodayTimelineProjector.project(snapshot: after, day: nextDay, observedAt: observedAt).openActual?.interval.executionID == current.executionID)
        try f.repository.validate()
        try f.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == after)
        #expect(try M3DayBoundaryService(repository: reopened).apply(rollover).childReceipts.count == 2)
        #expect(try reopened.loadSnapshot() == after)
    }

    private func reading(_ date: Date) -> ClockReading {
        .init(wallTime: date, continuousTime: .init(scopeID: UUID(), seconds: 1))
    }

    private func planService(repository: CoreDataM3DataRepository, authoredAt: Date, zone: TimeZone) -> PlanCommandService {
        PlanCommandService(store: M3SelectedDayPlanStore(repository: repository, timeZone: zone, observationClock: { authoredAt }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: M3GentleLoopConfigurationStore(repository: repository)),
            editPolicy: .unstarted(now: { authoredAt }, timeZoneIdentifier: zone.identifier))
    }
}

/// Author two resolved civil dates into a fresh private authority. No Actual or
/// Pending is seeded; the production boundary service generates both executions.
private final class B02CivilDayFixture {
    let zone: TimeZone
    let storeURL: URL
    let repository: CoreDataM3DataRepository
    let start: Date
    let end: Date
    let nextDay: SelectedDayPlanDate

    init(day: SelectedDayPlanDate) throws {
        let zone = TimeZone(identifier: "America/New_York")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let start = try SelectedDayPlanTime.instant(on: day, minute: 0, in: zone)
        let end = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        let nextDay = WorkdayCalendar.date(at: end, in: zone)
        #expect(try SelectedDayPlanTime.instant(on: day, minute: 1_440, in: zone) == end)
        let authoredAt = try #require(calendar.date(byAdding: .day, value: -2, to: start))
        let root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-b02-civil-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let storeURL = root.appending(path: "civil-day.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        do {
            let rules = Weekday.allCases.map {
                WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: false,
                    localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 17, minute: 0))
            }
            let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
                workdayCalendar: .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
            let deviceID = UUID()
            try repository.install(.init(plannedOccurrences: [], actualIntervals: [],
                runtime: .init(deviceID: deviceID, configuration: try JSONEncoder().encode(configuration), session: nil, onboarding: nil, activeExecutionID: nil),
                quarantine: [], deviceIdentities: [.init(deviceID: deviceID, createdAt: authoredAt)]))
            let workdays = FutureWorkdayService(repository: repository, clock: { authoredAt }, timeZone: .gmt)
            let plans = PlanCommandService(
                store: M3SelectedDayPlanStore(repository: repository, timeZone: try workdays.anchorTimeZone(), observationClock: { authoredAt }),
                workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: M3GentleLoopConfigurationStore(repository: repository)),
                editPolicy: .unstarted(now: { authoredAt }, timeZoneIdentifier: zone.identifier))
            for (date, endMinute) in [(day, 1_440), (nextDay, 60)] {
                try workdays.save(.init(isEnabled: true, startMinute: 0, endMinute: endMinute), replacing: workdays.load(for: date))
                _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 0, endMinute: endMinute,
                    note: "Civil date ownership", startPolicyOverride: .automatic)], for: date, expectedRevision: 0, within: plans.workday(for: date))
            }
        } catch {
            try? repository.shutdown()
            throw error
        }
        self.zone = zone
        self.start = start
        self.end = end
        self.nextDay = nextDay
        self.storeURL = storeURL
        self.repository = repository
    }
}
#endif
