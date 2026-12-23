import Foundation
import Observation

import GentleLoopCore

/// Loads the current selected-day plan into the volatile M2 reminder runtime.
/// It deliberately has no write path: runtime responses and execution
/// compensation never mutate an authored selected-day plan.
@MainActor
@Observable
public final class SelectedDayPlanReminderCoordinator {
    public private(set) var presentation: SelectedDayPlanReminderPresentation = .none
    public private(set) var transitionStatus: SelectedDayPlanTransitionStatus = .ineligible
    public private(set) var dailyExecutionSchedule = SelectedDayPlanDailyExecutionSchedule()
    public private(set) var lastDeliveries: [SelectedDayPlanReminderDelivery] = []

    public var transitionIdentifier: String? {
        guard let runtime else { return nil }
        let date = runtime.plan.date
        let nextID = runtime.nextBlock?.id.uuidString ?? "none"
        return "\(date.year)-\(date.month)-\(date.day):\(runtime.sourceBlock.id.uuidString):\(nextID)"
    }

    private(set) var planService: PlanCommandService
    private(set) var timeZone: TimeZone
    private let readClock: () -> Date
    private var occurrenceStore: (any SelectedDayPlanReminderOccurrenceStoring)?
    private var historyPaused = false
    private var runtime: SelectedDayPlanReminderRuntime?
    private var runtimeDate: SelectedDayPlanDate?
    private var timer: Timer?
    private var lastPersistedOccurrence: SelectedDayPlanReminderOccurrence?
    private let occurrenceTiming: ((SelectedDayPlan, TimeZone) throws -> Bool)?
    private var timedPlan: SelectedDayPlan?
    private var timedPlanMatches = false
    @ObservationIgnored
    private var readPlanAnchors: (@MainActor () throws -> Set<String>?)?
    @ObservationIgnored
    private var resolvePlanAuthority: (@MainActor () -> Bool?)?
    private var observedPlanAnchors: Set<String>?
    private var isFollowingPlanAuthority = false

    /// `occurrenceTiming` confirms that a plan's persisted occurrences were
    /// authored at this zone's minute instants. Without that proof the day
    /// delivers nothing; it is never re-timed into the reminder zone.
    public init(
        planService: PlanCommandService,
        timeZone: TimeZone,
        occurrenceStore: (any SelectedDayPlanReminderOccurrenceStoring)? = nil,
        clock: @escaping () -> Date = Date.init,
        occurrenceTiming: ((SelectedDayPlan, TimeZone) throws -> Bool)? = nil
    ) {
        self.planService = planService
        self.timeZone = timeZone
        self.occurrenceStore = occurrenceStore
        readClock = clock
        self.occurrenceTiming = occurrenceTiming
    }

    /// Keeps a live process aligned to minute-based reminders while it is
    /// backgrounded. The timer owns no persistence and can be stopped without
    /// affecting an authored local plan.
    public func start() {
        guard !historyPaused else { return }
        timer?.invalidate()
        refreshIgnoringErrors()
        timer = Timer.scheduledTimer(
            withTimeInterval: 1,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIgnoringErrors()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Keeps this coordinator, built from the store's launch plan authority,
    /// on each authority and zone the store installs later (a successful
    /// Reset, or the last occurrence anchored in another zone removed by any
    /// client), so no stale binding or day projection outlives them.
    public func follow(planAuthorityOf store: GentleLoopAppStore) {
        store.onPlanAuthorityRebuilt = { [weak self] service, zone in
            self?.rebind(planService: service, timeZone: zone)
        }
        follow(planAnchors: { [weak store] in try store?.futureWorkdayService?.storedAnchorIdentifiers() },
               planAuthority: { [weak store] in store?.resolvePlanAuthority() })
    }

    /// Each refresh makes the narrow `planAnchors` read; only when those
    /// anchors differ from the last resolved set does `planAuthority` resolve
    /// authority in full (true: a different one arrived through `rebind`;
    /// nil: unreadable, so the next refresh tries again). An unchanged tick
    /// never reads the whole store.
    func follow(planAnchors: @escaping @MainActor () throws -> Set<String>?,
                planAuthority: @escaping @MainActor () -> Bool?) {
        readPlanAnchors = planAnchors
        resolvePlanAuthority = planAuthority
        observedPlanAnchors = nil
    }

    /// Replaces the plan read path and zone. The volatile day projection is
    /// discarded and resolved again from them; nothing authored is written.
    func rebind(planService: PlanCommandService, timeZone: TimeZone) {
        self.planService = planService
        self.timeZone = timeZone
        runtime = nil
        runtimeDate = nil
        lastPersistedOccurrence = nil
        timedPlan = nil
        timedPlanMatches = false
        lastDeliveries = []
        presentation = .none
        transitionStatus = .ineligible
        dailyExecutionSchedule = SelectedDayPlanDailyExecutionSchedule()
        // A rebind from inside `refresh` is projected by that same refresh.
        if timer != nil, !isFollowingPlanAuthority { refreshIgnoringErrors() }
    }

    func suspendForHistory() -> Bool {
        let wasRunning = timer != nil
        historyPaused = true
        stop()
        return wasRunning
    }

    func resumeAfterHistory(occurrenceStore: (any SelectedDayPlanReminderOccurrenceStoring)? = nil,
                            wasRunning: Bool) {
        if let occurrenceStore {
            self.occurrenceStore = occurrenceStore
        }
        historyPaused = false
        if wasRunning { start() }
    }

    /// Reconciles only the local Gregorian calendar day represented by `now`.
    /// Callers use a repeating local wake/timer for live delivery; a date
    /// boundary is intentionally inert and simply clears this day projection.
    public func refresh(at suppliedNow: Date? = nil) throws {
        guard !historyPaused else { return }
        let now = suppliedNow ?? readClock()
        followPlanAuthority()
        let date = LocalPlanCommandEnvironment.currentLocalDate(
            now: now,
            timeZone: timeZone
        )
        let minute = minuteOfDay(for: now)
        let plan = try planService.load(for: date)
        guard try hasPersistedTiming(plan) else {
            runtime = nil
            runtimeDate = nil
            lastDeliveries = []
            presentation = .none
            transitionStatus = .ineligible
            dailyExecutionSchedule = SelectedDayPlanDailyExecutionSchedule()
            return
        }

        if runtimeDate == date,
           var retained = runtime?.rebased(to: plan)
        {
            if retained.transitionStatus == .startedNext {
                runtime = try runtimeForCurrentTransition(in: plan, at: minute)
                guard var runtime else {
                    lastDeliveries = []
                    presentation = .none
                    transitionStatus = .ineligible
                    dailyExecutionSchedule = SelectedDayPlanDailyExecutionSchedule()
                    return
                }
                lastDeliveries = runtime.advance(to: minute)
                self.runtime = runtime
                try persist(runtime)
                synchronizePresentation(from: runtime)
                return
            }
            lastDeliveries = retained.advance(to: minute)
            runtime = retained
            try persist(retained)
            synchronizePresentation(from: retained)
            return
        }

        runtime = try recoveredRuntime(in: plan, at: minute)
            ?? runtimeForCurrentTransition(in: plan, at: minute)
        runtimeDate = date
        guard var runtime else {
            lastDeliveries = []
            presentation = .none
            transitionStatus = .ineligible
            dailyExecutionSchedule = SelectedDayPlanDailyExecutionSchedule()
            return
        }
        lastDeliveries = runtime.advance(to: minute)
        self.runtime = runtime
        try persist(runtime)
        synchronizePresentation(from: runtime)
    }

    public func respond(
        _ action: SelectedDayPlanTransitionAction,
        matching transitionIdentifier: String? = nil
    ) {
        guard !historyPaused, var runtime else { return }
        guard transitionIdentifier == nil
            || transitionIdentifier == self.transitionIdentifier
        else { return }
        runtime.respond(action)
        self.runtime = runtime
        lastDeliveries = []
        synchronizePresentation(from: runtime)
        try? persist(runtime)
    }

    /// Another client may remove the last occurrence anchored in another
    /// zone on any date, leaving this coordinator's own day untouched. The
    /// narrow anchor read notices it; a `rebind` it causes is projected by
    /// the refresh that follows, not by a nested one.
    private func followPlanAuthority() {
        guard let readPlanAnchors, let resolvePlanAuthority,
              let anchors = try? readPlanAnchors(), anchors != observedPlanAnchors else { return }
        isFollowingPlanAuthority = true
        defer { isFollowingPlanAuthority = false }
        if resolvePlanAuthority() != nil { observedPlanAnchors = anchors }
    }

    /// Cached per authored revision; lock metadata alone cannot move times.
    private func hasPersistedTiming(_ plan: SelectedDayPlan) throws -> Bool {
        guard let occurrenceTiming else { return true }
        if let timedPlan, timedPlan.date == plan.date,
           timedPlan.revision == plan.revision, timedPlan.blocks == plan.blocks {
            return timedPlanMatches
        }
        let matches = try occurrenceTiming(plan, timeZone)
        timedPlan = plan
        timedPlanMatches = matches
        return matches
    }

    private func synchronizePresentation(
        from runtime: SelectedDayPlanReminderRuntime
    ) {
        presentation = runtime.presentation
        transitionStatus = runtime.transitionStatus
        dailyExecutionSchedule = runtime.dailyExecutionSchedule
    }

    private func refreshIgnoringErrors() {
        do {
            try refresh()
        } catch {
            // A missing/corrupt runtime plan must never result in an inferred
            // action or an authored-plan write. The next successful refresh
            // may safely resume the current-day projection.
            presentation = .none
            transitionStatus = .ineligible
            dailyExecutionSchedule = SelectedDayPlanDailyExecutionSchedule()
            lastDeliveries = []
        }
    }

    private func runtimeForCurrentTransition(
        in plan: SelectedDayPlan,
        at minute: Int
    ) throws -> SelectedDayPlanReminderRuntime? {
        let candidates = plan.blocks
            .filter { $0.startMinute <= minute && minute <= $0.endMinute }
            .sorted { $0.startMinute > $1.startMinute }
        for source in candidates {
            let candidate = try SelectedDayPlanReminderRuntime(
                plan: plan,
                currentBlockID: source.id
            )
            guard let next = candidate.nextBlock,
                  (next.startMinute - 5...next.startMinute).contains(minute)
            else {
                continue
            }
            // Resolved evidence also matters inside the original delivery
            // window: relaunching must not replay an answered transition.
            if let occurrence = try occurrenceStore?.load(for: plan.date).first(where: {
                $0.sourceBlockID == source.id && $0.nextBlockID == next.id
            }), let recovered = try? SelectedDayPlanReminderRuntime(plan: plan, occurrence: occurrence) {
                return recovered
            }
            return candidate
        }
        return nil
    }

    private func recoveredRuntime(
        in plan: SelectedDayPlan,
        at minute: Int
    ) throws -> SelectedDayPlanReminderRuntime? {
        guard let occurrenceStore else { return nil }
        let occurrences = try occurrenceStore.load(for: plan.date)
        for occurrence in occurrences.reversed() {
            guard occurrence.phase != .resolved else { continue }
            let runtime = try? SelectedDayPlanReminderRuntime(
                plan: plan,
                occurrence: occurrence
            )
            guard let runtime else { continue }
            // A recovered occurrence is the sole legal route after the
            // scheduled minute; it proves this process is not fabricating a
            // historical reminder.
            if minute >= runtime.nextBlock!.startMinute - 5 {
                return runtime
            }
        }
        return nil
    }

    private func persist(_ runtime: SelectedDayPlanReminderRuntime) throws {
        guard let occurrenceStore, let occurrence = runtime.occurrence else {
            return
        }
        let durableOccurrence = normalizedForPersistence(occurrence)
        guard durableOccurrence != lastPersistedOccurrence else { return }
        try occurrenceStore.save(durableOccurrence)
        lastPersistedOccurrence = durableOccurrence
    }

    private func normalizedForPersistence(
        _ occurrence: SelectedDayPlanReminderOccurrence
    ) -> SelectedDayPlanReminderOccurrence {
        // Current minute drives the live execution projection. Recovery only
        // needs the transition phase; writing a new document each timer tick
        // would add no recovery value and would block the main actor on I/O.
        SelectedDayPlanReminderOccurrence(
            date: occurrence.date,
            planRevision: occurrence.planRevision,
            sourceBlockID: occurrence.sourceBlockID,
            nextBlockID: occurrence.nextBlockID,
            currentBlockID: occurrence.currentBlockID,
            phase: occurrence.phase,
            transitionStatus: occurrence.transitionStatus,
            latestMinute: nil,
            reminderGraceMinutes: occurrence.reminderGraceMinutes
        )
    }

    private func minuteOfDay(for now: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute], from: now)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }
}
