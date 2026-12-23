import Foundation
import GentleLoopCore

/// One handoff between date-keyed, isolated journals. The previous V1 producer
/// relinquishes its timer before this starts. The activation callback opens
/// the date's unique sidecar and installs the normal single-day producer.
@MainActor final class M3FollowingWorkdayCoordinator {
    struct Entry: Equatable {
        let date: SelectedDayPlanDate
        let workday: M3WorkdaySnapshot
        let policy: SelectedDayPlanStartPolicy
        let reading: ClockReading
    }
    struct RestInProgress: LocalizedError {
        let endsAt: Date
        var errorDescription: String? { "Waiting for the current scheduled break to finish." }
    }

    static func requireOutsideRest(_ snapshot: M3DataSnapshot, at now: Date, skipping skipped: UUID? = nil) throws {
        if let rest = snapshot.plannedOccurrences.first(where: {
            $0.kind == .rest && $0.startsAt <= now && now < $0.endsAt && $0.occurrenceID != skipped
        }) {
            throw RestInProgress(endsAt: rest.endsAt)
        }
    }

    /// Called again on the actual sidecar and the clock sample that V1 will
    /// commit. Opening the sidecar can cross a Rest boundary after selection.
    static func qualify(_ entry: Entry, snapshot: M3DataSnapshot, at reading: ClockReading) throws {
        guard M3NativeWire.valid(reading), reading.wallTime >= entry.reading.wallTime,
              reading.continuousTime.scopeID == entry.reading.continuousTime.scopeID,
              reading.continuousTime.seconds >= entry.reading.continuousTime.seconds,
              let zone = TimeZone(identifier: entry.workday.timeZoneIdentifier),
              WorkdayCalendar.date(at: reading.wallTime, in: zone) == entry.date,
              reading.wallTime < entry.workday.endsAt, let runtime = snapshot.runtime else {
            throw M3NativeSessionError.missingCoverage
        }
        let config = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        guard let window = try config.workWindow(on: entry.date, fallbackTimeZone: zone),
              M3DayBoundaryService.workday(window) == entry.workday else {
            throw M3NativeSessionError.missingCoverage
        }
        try requireStartableOccurrence(in: snapshot, workday: entry.workday, at: reading.wallTime)
    }

    private static func requireStartableOccurrence(in snapshot: M3DataSnapshot,
        workday: M3WorkdaySnapshot, at now: Date) throws {
        let covering = snapshot.plannedOccurrences.filter {
            $0.dateKey == workday.localDayKey && $0.startsAt <= now && now < $0.endsAt
        }
        guard covering.count <= 1 else { throw M3NativeSessionError.invalidAuthority }
        if let occurrence = covering.first {
            guard occurrence.anchorTimeZoneIdentifier == workday.timeZoneIdentifier,
                  occurrence.startsAt >= workday.startsAt, occurrence.endsAt <= workday.endsAt else {
                throw M3NativeSessionError.invalidAuthority
            }
            if occurrence.kind == .rest { throw RestInProgress(endsAt: occurrence.endsAt) }
        }
    }

    enum State: Equatable {
        case idle, waiting(Date), activating, activated(SelectedDayPlanDate), blocked, stopped
    }
    private(set) var state: State = .idle
    private(set) var lastError: Error?
    private let previous: M3FollowingWorkdayTerminal
    private let clock: () -> ClockReading
    private let source: () throws -> M3DataSnapshot
    private let scheduler: any RuntimeWakeScheduling
    private let activate: (Entry) throws -> Void
    private var wake: (any RuntimeWakeCancellation)?
    private var generation: UInt64 = 0
    /// Activations in a row that found the calendar briefly held by a store
    /// call in this process. A few are retried a second later; then it blocks.
    private var busyRetries = 0

    init(previous: M3FollowingWorkdayTerminal, clock: @escaping () -> ClockReading,
         source: @escaping () throws -> M3DataSnapshot, scheduler: any RuntimeWakeScheduling,
         activate: @escaping (Entry) throws -> Void) {
        self.previous = previous
        self.clock = clock
        self.source = source
        self.scheduler = scheduler
        self.activate = activate
    }

    func stop() {
        cancelWake()
        state = .stopped
    }

    /// Also invoked on a calendar edit or system wake. Always re-read, even if
    /// a retained timer fired at the time an older calendar had specified.
    func refresh() {
        switch state {
        case .activating, .activated, .stopped: return
        case .idle, .waiting, .blocked: break
        }
        cancelWake()
        let currentGeneration = generation
        do {
            let snapshot = try source()
            let reading = clock()
            guard currentGeneration == generation else { return }
            guard M3NativeWire.valid(reading), let runtime = snapshot.runtime else {
                throw M3NativeSessionError.invalidAuthority
            }
            let configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
            try configuration.validate()
            guard let anchor = configuration.workdayCalendar?.anchorTimeZoneIdentifier,
                  anchor == previous.workday.timeZoneIdentifier, let zone = TimeZone(identifier: anchor),
                  reading.wallTime >= previous.workday.endsAt else { throw M3NativeSessionError.missingCoverage }

            let now = reading.wallTime
            let today = WorkdayCalendar.date(at: now, in: zone)
            let nextDate = try WorkdayCalendar.day(after: today)
            let nextMidnight = try SelectedDayPlanTime.instant(on: nextDate, minute: 0, in: zone)
            guard today.storageKey > previous.workday.localDayKey,
                  let window = try configuration.workWindow(on: today, fallbackTimeZone: zone),
                  window.startAt >= previous.workday.endsAt, now < window.endAt else {
                guard nextMidnight > now else { throw M3NativeSessionError.missingCoverage }
                schedule(until: nextMidnight, from: now)
                return
            }
            // A fresh V1 begin can observe an ongoing Focus from now. Starting
            // inside Rest would bypass its scheduled transition and Ask decision.
            let workday = M3DayBoundaryService.workday(window)
            try Self.requireStartableOccurrence(in: snapshot, workday: workday, at: now)
            let policy = configuration.executionPolicy?.mode ?? previous.policy
            state = .activating
            try activate(.init(date: today, workday: workday,
                               policy: policy, reading: reading))
            if currentGeneration == generation { lastError = nil; state = .activated(today); busyRetries = 0 }
        } catch StorageRootAdmissionError.busy where busyRetries < ScheduledPlanExecutor.busyStartRetries {
            let now = clock().wallTime
            guard currentGeneration == generation else { return }
            busyRetries += 1
            schedule(until: now.addingTimeInterval(1), from: now)
        } catch let rest as RestInProgress {
            let now = clock().wallTime
            guard currentGeneration == generation else { return }
            schedule(until: max(now, rest.endsAt), from: now)
        } catch {
            if currentGeneration == generation { lastError = error; state = .blocked; busyRetries = 0 }
        }
    }

    private func schedule(until deadline: Date, from now: Date) {
        let scheduledGeneration = generation
        state = .waiting(deadline)
        lastError = nil
        let handle = scheduler.scheduleBoundary(after: deadline.timeIntervalSince(now)) { [weak self] in
            guard let self, generation == scheduledGeneration else { return }
            refresh()
        }
        if generation == scheduledGeneration { wake = handle } else { handle.cancel() }
    }

    private func cancelWake() {
        generation &+= 1
        wake?.cancel()
        wake = nil
    }
}
