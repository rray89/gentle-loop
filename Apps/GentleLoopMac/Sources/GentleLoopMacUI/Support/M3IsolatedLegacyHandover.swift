import Darwin
import Foundation
import GentleLoopCore

enum M3IsolatedHandoverError: Error, Equatable, LocalizedError {
    case alreadyOpen, legacySessionInFlight, unsupportedLegacyState, calendarChanged, invalidPredecessor

    var errorDescription: String? {
        switch self {
        case .alreadyOpen: "Scheduled breaks are already open for this calendar."
        case .legacySessionInFlight: "A Focus, Rest or reminder is still in progress. Try again after it ends."
        case .unsupportedLegacyState: "This calendar's current setup is not supported by scheduled breaks yet. Check that setup is complete, automation is running, no Protected Apps are selected and a workday time zone is set."
        case .calendarChanged: "The schedule changed while scheduled breaks were running. Stop today's scheduled breaks, then start them again to follow the changed schedule."
        case .invalidPredecessor: "The previous scheduled-breaks day could not be verified."
        }
    }
}

/// What a scheduled-breaks run executes from its calendar: the plan without its
/// started-block locks, and the configuration, which holds the workdays. The
/// planner's session writes and its lock latching leave it unchanged; a plan,
/// workday or settings edit changes it.
struct M3ExecutionProjection: Equatable, Codable, Sendable {
    let configurationDigest: String
    let planDigest: String

    init(configurationDigest: String, planDigest: String) {
        self.configurationDigest = configurationDigest
        self.planDigest = planDigest
    }

    /// The configuration is compared in the canonical wire a run's seed
    /// records, without the Settings start policy and Protected Apps, which a
    /// run never executes from its seed (the policy is applied to each run
    /// separately). Builds that required both absent record the same digest.
    init(_ snapshot: M3DataSnapshot) throws {
        guard let runtime = snapshot.runtime else { throw M3IsolatedHandoverError.unsupportedLegacyState }
        configurationDigest = M3NativeWire.digest(
            try M3LegacyCalendarBaseline.executionConfiguration(runtime.configuration))
        planDigest = try M3NativeReceiptAuthority.planDigest(snapshot, keepingLocks: false)
    }

    /// The projection a started run recorded in its origin.
    init(_ origin: M3NativeSessionOrigin) {
        self.init(configurationDigest: origin.configurationDigest, planDigest: origin.planDigest)
    }
}

/// The original SQLite store remains the sole ordinary calendar and history authority.
/// Nothing in this value is written back to that store.
struct M3LegacyCalendarBaseline {
    let seed: M3DataSnapshot
    let projection: M3ExecutionProjection
    let day: String
    let anchor: TimeZone
    let historyClearedBefore: Date?

    /// `delegated`: the planner app itself executes this calendar while it
    /// stays open, so its own running session, manual Focus or Rest, legacy
    /// reminder records, Settings start policy and Protected Apps are not
    /// part of what a run executes and do not refuse the start.
    init(snapshot: M3DataSnapshot, at reading: ClockReading, delegated: Bool = false) throws {
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        guard M3NativeWire.valid(reading), let runtime = snapshot.runtime, let bytes = runtime.session,
              runtime.sessionRevision > 0, !M3NativeWire.contains(snapshot),
              snapshot.quarantine.isEmpty, snapshot.actionEvents.isEmpty, snapshot.actionReceipts.isEmpty,
              snapshot.lifecycleIntervals.isEmpty else { throw M3IsolatedHandoverError.unsupportedLegacyState }
        let session = try M3NativeWire.decode(SessionSnapshot.self, bytes)
        guard FileSessionSnapshotStore.hasCurrentSchemaKeys(in: bytes) else {
            throw M3IsolatedHandoverError.unsupportedLegacyState
        }
        try FileSessionSnapshotStore.validate(session)
        if delegated {
            try self.init(delegatedSnapshot: snapshot, runtime: runtime, at: reading)
        } else {
            try self.init(legacySnapshot: snapshot, runtime: runtime, session: session, at: reading)
        }
    }

    private init(legacySnapshot snapshot: M3DataSnapshot, runtime: M3RuntimeState, session: SessionSnapshot,
                 at reading: ClockReading) throws {
        let state = session.state
        guard session.processLifecycle == .orderlyShutdown, state.activeIntent == nil,
              runtime.activeExecutionID == nil, state.pendingRoutineRest == nil, state.activeRoutineRest == nil,
              state.pendingScheduleOccurrence == nil, state.activeScheduleOccurrence == nil,
              snapshot.actualIntervals.allSatisfy({ $0.endedAt.map { $0 <= reading.wallTime } == true }) else {
            throw M3IsolatedHandoverError.legacySessionInFlight
        }
        guard state.automation == .running, state.protectionSuppression == nil,
              M3NativeWire.valid(session.lastDurableObservation), session.greatestTrustedWallTime <= reading.wallTime,
              state.historyDeletionAt.map({ $0 <= reading.wallTime }) ?? true,
              snapshot.retentionState.map({ $0.historyClearedBefore <= reading.wallTime }) ?? true,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }),
              snapshot.deviceIdentities.allSatisfy({ $0.createdAt <= reading.wallTime }) else {
            throw M3IsolatedHandoverError.unsupportedLegacyState
        }
        if let bytes = runtime.onboarding {
            let onboarding = try M3NativeWire.decode(OnboardingProgress.self, bytes)
            try onboarding.validate()
            guard onboarding.isCompleted else { throw M3IsolatedHandoverError.unsupportedLegacyState }
        }
        for document in snapshot.reminderDocuments {
            let reminders = try M3NativeWire.decode([SelectedDayPlanReminderOccurrence].self, document.payload)
            guard reminders.allSatisfy({ $0.phase == .resolved }) else {
                throw M3IsolatedHandoverError.legacySessionInFlight
            }
        }
        for document in snapshot.planProposals {
            _ = try PlanProposalService.inspectStoredEnvelope(from: document.payload, expectedID: document.proposalID)
        }
        let config = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        guard config.executionPolicy == nil, config.protectedApplications.isEmpty,
              let identifier = config.workdayCalendar?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: identifier) else {
            throw M3IsolatedHandoverError.unsupportedLegacyState
        }
        seed = Self.planningSeed(snapshot, runtime: runtime)
        try M3NativeReceiptAuthority.requireSupported(seed)
        _ = try M3NativeCoverage.capture(seed, at: reading.wallTime)
        projection = try M3ExecutionProjection(snapshot)
        day = WorkdayCalendar.date(at: reading.wallTime, in: zone).storageKey
        anchor = zone
        historyClearedBefore = snapshot.retentionState?.historyClearedBefore
    }

    private init(delegatedSnapshot snapshot: M3DataSnapshot, runtime: M3RuntimeState, at reading: ClockReading) throws {
        guard snapshot.retentionState.map({ $0.historyClearedBefore <= reading.wallTime }) ?? true,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }),
              snapshot.deviceIdentities.allSatisfy({ $0.createdAt <= reading.wallTime }) else {
            throw M3IsolatedHandoverError.unsupportedLegacyState
        }
        guard let bytes = runtime.onboarding,
              try M3NativeWire.decode(OnboardingProgress.self, bytes).isCompleted else {
            throw M3IsolatedHandoverError.unsupportedLegacyState
        }
        for document in snapshot.planProposals {
            _ = try PlanProposalService.inspectStoredEnvelope(from: document.payload, expectedID: document.proposalID)
        }
        let config = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        guard let identifier = config.workdayCalendar?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: identifier) else {
            throw M3IsolatedHandoverError.unsupportedLegacyState
        }
        seed = Self.planningSeed(snapshot, runtime: runtime)
        let execution = try Self.executionSeed(seed, recordedDigest: nil)
        try M3NativeReceiptAuthority.requireSupported(execution)
        _ = try M3NativeCoverage.capture(execution, at: reading.wallTime)
        projection = try M3ExecutionProjection(snapshot)
        day = WorkdayCalendar.date(at: reading.wallTime, in: zone).storageKey
        anchor = zone
        historyClearedBefore = snapshot.retentionState?.historyClearedBefore
    }

    /// The canonical configuration a run executes: the Settings start policy
    /// and Protected Apps are removed. Each run receives the start policy
    /// through its own policy change, and Protected Apps never gate a run.
    static func executionConfiguration(_ encoded: Data) throws -> Data {
        var configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, encoded)
        configuration.executionPolicy = nil
        configuration.protectedApplications = []
        return try M3NativeWire.encode(configuration)
    }

    static func planningSeed(_ snapshot: M3DataSnapshot, runtime: M3RuntimeState) -> M3DataSnapshot {
        .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: [],
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration,
                session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: [], planDocuments: snapshot.planDocuments, deviceIdentities: snapshot.deviceIdentities)
    }

    /// The existing link commits to the exact original seed. New seeds use
    /// the configuration wire the V1 global-policy writer accepts. Require
    /// complete structural equivalence in both directions before changing encoding.
    static func executionSeed(_ seed: M3DataSnapshot, recordedDigest: String?) throws -> M3DataSnapshot {
        if let recordedDigest, try M3NativeWire.digest(seed) == recordedDigest { return seed }
        guard let runtime = seed.runtime else { throw M3IsolatedHandoverError.unsupportedLegacyState }
        let configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        let canonical = try M3NativeWire.encode(configuration)
        try M3RetentionPayloadInspection.strictFields(canonical, encoded: runtime.configuration)
        return M3NativeReceiptAuthority.changing(seed, configuration: try executionConfiguration(canonical))
    }
}

final class M3IsolatedCalendarPin: @unchecked Sendable {
    let reservation: UUID
    let source: CoreDataM3DataRepository
    let successorURL: URL
    /// The execution projection of the calendar this run follows.
    let projection: M3ExecutionProjection
    private let seedDigest: String
    private let day: String
    private let anchor: TimeZone
    private let notBefore: Date
    private let state = NSLock()
    private var closingDepth = 0
    private var observedStale = false
    /// The planner app executes this calendar itself: a changed calendar is
    /// recorded as stale and the run keeps executing the plan it was seeded
    /// with until its owner closes it at a safe point.
    private let admitsChangedCalendar: Bool

    fileprivate init(reservation: UUID, source: CoreDataM3DataRepository, successorURL: URL,
                     baseline: M3LegacyCalendarBaseline, seedDigest: String, reading: ClockReading,
                     admitsChangedCalendar: Bool = false) {
        self.admitsChangedCalendar = admitsChangedCalendar
        self.reservation = reservation
        self.source = source
        self.successorURL = successorURL
        projection = baseline.projection
        self.seedDigest = seedDigest
        day = baseline.day
        anchor = baseline.anchor
        notBefore = reading.wallTime
    }

    // Recheck under the successor's mutation lock. A plan edit to an unstarted
    // destination cannot become the first authoritative origin for this link.
    func requireOrigin(_ snapshot: M3DataSnapshot, reading: ClockReading) throws {
        guard reading.wallTime >= notBefore,
              WorkdayCalendar.date(at: reading.wallTime, in: anchor).storageKey == day,
              try M3NativeWire.digest(snapshot) == seedDigest else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
    }

    /// Runs `body` while the calendar is frozen and still projects what this
    /// run executes. Planner session writes and lock latching do not change the
    /// projection. A changed projection marks the run stale and refuses with
    /// `calendarChanged`, except while the run records its clean exit: closing
    /// a stale run is how it hands the day to its next run.
    func withCurrentSource<T>(_ body: () throws -> T) throws -> T {
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        return try admission.withFrozenCalendar(sample: { try M3ExecutionProjection(source.loadSnapshot()) }) { current in
            if current != projection {
                let closing = state.withLock { observedStale = true; return closingDepth > 0 }
                guard closing || admitsChangedCalendar else { throw M3IsolatedHandoverError.calendarChanged }
            }
            return try body()
        }
    }

    /// Admits a changed calendar for the duration of `body`, which records
    /// this run's clean exit.
    func closing<T>(_ body: () throws -> T) rethrows -> T {
        state.withLock { closingDepth += 1 }
        defer { state.withLock { closingDepth -= 1 } }
        return try body()
    }

    /// Whether any command of this run has found its calendar changed.
    var staleObserved: Bool { state.withLock { observedStale } }

    /// Samples the calendar now: true when its execution projection is no
    /// longer the one this run follows.
    func sampleStale() throws -> Bool {
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        let stale = try admission.withFrozenCalendar(sample: { try M3ExecutionProjection(source.loadSnapshot()) }) {
            $0 != projection
        }
        if stale { state.withLock { observedStale = true } }
        return stale
    }
}

/// A day of scheduled breaks is executed by one or more runs. Each run is a
/// per-day successor store seeded from the calendar, with a link that records
/// where it came from. The day's first run keeps the original names
/// (`native-day-<day>`, `native-link-<day>.json`); each later run of the same
/// day adds `.g<N>` and names the run before it. The latest run of a day is its
/// highest-numbered one.
@MainActor
final class M3IsolatedLegacyHandover {
    struct Link: Equatable, Codable {
        let version: Int
        let day: String
        /// Version 2: the run's number within its day, from 0.
        var generation: Int? = nil
        /// Version 2: the destination of the day's previous run; none for the first.
        var predecessor: M3NativeRootIdentity? = nil
        let source: M3NativeRootIdentity
        let destination: M3NativeRootIdentity
        /// Version 1 only: the digest of the whole calendar the run was seeded from.
        var sourceDigest: String? = nil
        /// Version 2: the execution projection of the calendar the run was seeded from.
        var projection: M3ExecutionProjection? = nil
        let seedDigest: String

        /// Version 1 links name only a day's first run.
        fileprivate func names(_ run: RunName) -> Bool {
            guard day == run.key else { return false }
            switch version {
            case 1:
                return generation == nil && predecessor == nil && projection == nil && sourceDigest != nil
                    && run.generation == 0
            case 2:
                return generation == run.generation && sourceDigest == nil && projection != nil
                    && (run.generation == 0) == (predecessor == nil)
            default:
                return false
            }
        }
    }

    /// A run's name within the calendar folder: its day, followed by `.g<N>`
    /// for every run after the day's first.
    struct RunName: Equatable, Comparable {
        let key: String
        let generation: Int

        init(key: String, generation: Int) {
            self.key = key
            self.generation = generation
        }

        init?(suffix: String) {
            let parts = suffix.components(separatedBy: ".g")
            guard (1...2).contains(parts.count),
                  SelectedDayPlanDate(iso8601Date: parts[0])?.storageKey == parts[0] else { return nil }
            if parts.count == 2 {
                guard let number = Int(parts[1]), number >= 1, String(number) == parts[1] else { return nil }
                generation = number
            } else {
                generation = 0
            }
            key = parts[0]
        }

        var suffix: String { generation == 0 ? key : key + ".g\(generation)" }
        var linkName: String { suffix + ".json" }
        func dayURL(in parent: URL) -> URL { parent.appending(path: "native-day-" + suffix, directoryHint: .isDirectory) }
        func linkURL(in parent: URL) -> URL { parent.appending(path: "native-link-" + linkName) }

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.key, lhs.generation) < (rhs.key, rhs.generation) }
    }

    let owner: M3NativeSessionOwner
    let repository: CoreDataM3DataRepository
    let day: String
    /// This run's number within its day.
    let generation: Int
    private let executor: M3ProductionExecutorAdmission
    private let pin: M3IsolatedCalendarPin

    private init(executor: M3ProductionExecutorAdmission, pin: M3IsolatedCalendarPin,
                 repository: CoreDataM3DataRepository, run: RunName, readClock: @escaping @MainActor () -> ClockReading) throws {
        self.executor = executor
        self.pin = pin
        self.repository = repository
        day = run.key
        generation = run.generation
        owner = try .init(calendarBinding: executor.bindCalendarSuccessor(pin, repository: repository),
                          repository: repository, readClock: readClock)
    }

    /// Whether a command of this run found the calendar's execution projection
    /// changed. Every later command except the clean exit refuses.
    var staleObserved: Bool { pin.staleObserved }

    /// Samples the calendar now: true when it no longer projects what this run
    /// executes. A stale run can still record its clean exit; the next `open`
    /// then starts the day's next run from the changed calendar.
    func executionIsStale() throws -> Bool { try pin.sampleStale() }

    /// Opens today's run. The latest run of today is resumed while the calendar
    /// still projects what it executes. Otherwise, once it has closed (a clean
    /// exit, its tracking ended, or it was stopped), the day's next run starts,
    /// seeded from the current calendar; a run that never started is likewise
    /// superseded. A run left running on a calendar that has since changed can
    /// never resume or record an exit, so it is stopped as Stop Today would.
    ///
    /// `delegated`: the open planner app executes the calendar itself. Its
    /// running session does not refuse the start, and a later calendar change
    /// is only recorded as stale (`executionIsStale`), so the run continues
    /// until the planner closes it at a safe point and opens the next run.
    ///
    /// `startingNewRun`: today's latest run is not resumed even if the calendar
    /// is unchanged; the day's next run starts.
    static func open(executor: M3ProductionExecutorAdmission, source: CoreDataM3DataRepository,
                     at reading: ClockReading, readClock: @escaping @MainActor () -> ClockReading,
                     delegated: Bool = false, startingNewRun: Bool = false) throws -> M3IsolatedLegacyHandover {
        let reservation = try executor.reserveIsolatedCalendar(source: source)
        do {
            guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
            return try admission.withFrozenCalendar(sample: {
                try M3LegacyCalendarBaseline(snapshot: source.loadSnapshot(), at: reading, delegated: delegated)
            }) { baseline in
                let parent = executor.calendarDirectory
                let sourceBinding = try executor.isolatedCalendarScope(for: source)
                // Finish a Clear History that ended before its scheduled-breaks days were retired.
                // Files of days already out of the calendar do not hold up the
                // start; Clear History keeps reporting them until they are gone.
                do {
                    _ = try retireHistory(in: parent, source: admission.stamp, executorScope: sourceBinding,
                                          cutoff: baseline.historyClearedBefore)
                } catch is RetiredHistoryResidue {}
                var run = RunName(key: baseline.day, generation: 0)
                var predecessor: M3NativeRootIdentity?
                var resumed = false
                if let prior = try readLatest(in: parent, source: admission.stamp, executorScope: sourceBinding) {
                    guard prior.day.storageKey <= baseline.day,
                          prior.day.storageKey == baseline.day || prior.status.isClosed
                    else { throw M3IsolatedHandoverError.invalidPredecessor }
                    if prior.day.storageKey == baseline.day {
                        let unchanged = prior.projection == baseline.projection && !startingNewRun
                        switch prior.status {
                        case .running where !unchanged:
                            try recordAbandonment(RunName(key: baseline.day, generation: prior.generation),
                                                  in: parent, at: reading.wallTime)
                        case .running, .unstarted, .cleanExit, .trackingEnded:
                            resumed = unchanged
                        case .abandoned:
                            break
                        }
                        if resumed {
                            run = RunName(key: baseline.day, generation: prior.generation)
                        } else {
                            guard let destination = prior.destination else { throw M3IsolatedHandoverError.invalidPredecessor }
                            run = RunName(key: baseline.day, generation: prior.generation + 1)
                            predecessor = destination
                        }
                    }
                }
                let destination = run.dayURL(in: parent)
                let linkURL = run.linkURL(in: parent)
                let recorded = resumed ? try readLink(linkURL) : nil
                let seed = try M3LegacyCalendarBaseline.executionSeed(baseline.seed, recordedDigest: nil)
                let seedDigest = try recorded?.seedDigest ?? M3NativeWire.digest(seed)
                let pin = M3IsolatedCalendarPin(reservation: reservation, source: source,
                    successorURL: destination, baseline: baseline, seedDigest: seedDigest, reading: reading,
                    admitsChangedCalendar: delegated)
                guard let next = try StorageRootAdmission.join(at: destination, role: .application) else {
                    throw M3IsolatedHandoverError.invalidPredecessor
                }
                var opened: CoreDataM3DataRepository?
                do {
                    // A resumed run reopens its own store; a new run's store is new.
                    guard next.isCreating == (recorded == nil),
                          recorded.map({ $0.destination == .init(next.stamp) }) ?? true else {
                        throw M3IsolatedHandoverError.invalidPredecessor
                    }
                    let repo = try CoreDataM3DataRepository.open(
                        storeURL: destination.appending(path: M3DataBootstrap.storeFilename), admission: next)
                    opened = repo
                    if next.isCreating {
                        let link = Link(version: 2, day: run.key, generation: run.generation, predecessor: predecessor,
                            source: .init(admission.stamp), destination: .init(next.stamp),
                            projection: baseline.projection, seedDigest: seedDigest)
                        try repo.install(seed)
                        try M3NativeWire.encode(link).write(to: linkURL, options: .withoutOverwriting)
                        try next.finishCreation(rootID: next.stamp.rootID, epoch: next.stamp.epoch)
                    } else {
                        let existing = try repo.loadSnapshot()
                        try CoreDataM3DataRepository.validateHistorySnapshot(existing)
                        if let audit = try M3NativeReceiptAuthority.audit(existing) {
                            guard audit.origin.root == .init(next.stamp), audit.origin.domain == "isolated",
                                  audit.origin.deviceID == seed.runtime?.deviceID,
                                  M3ExecutionProjection(audit.origin) == baseline.projection
                            else { throw M3IsolatedHandoverError.invalidPredecessor }
                        } else {
                            guard try M3NativeWire.digest(existing) == seedDigest,
                                  try M3ExecutionProjection(existing) == baseline.projection
                            else { throw M3IsolatedHandoverError.invalidPredecessor }
                        }
                    }
                    return try Self(executor: executor, pin: pin, repository: repo, run: run, readClock: readClock)
                } catch {
                    try? opened?.shutdown()
                    try? next.close()
                    throw error
                }
            }
        } catch {
            executor.releaseCalendar(reservation)
            throw error
        }
    }

    private static func readLink(_ url: URL) throws -> Link { try readRecord(url) }

    /// The person stopped this running day after it paused and could not close.
    /// Its records are kept as they are; the day is closed for what follows it.
    struct Abandonment: Equatable, Codable {
        let version: Int
        let day: String
        let destination: M3NativeRootIdentity
        let abandonedAt: Date
    }

    private static func abandonmentURL(_ run: RunName, in parent: URL) -> URL {
        parent.appending(path: "native-abandoned-" + run.suffix + ".json")
    }

    private static func readRecord<T: Codable>(_ url: URL) throws -> T {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw M3IsolatedHandoverError.invalidPredecessor }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, (1...4096).contains(info.st_size),
              let bytes = try handle.read(upToCount: 4097), bytes.count == info.st_size else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
        return try M3NativeWire.decode(T.self, bytes)
    }

    struct PriorDay {
        enum Status {
            case unstarted, running, cleanExit, trackingEnded, abandoned
            /// A day the next workday may follow.
            var isClosed: Bool { self == .cleanExit || self == .trackingEnded || self == .abandoned }
        }
        let day: SelectedDayPlanDate
        let status: Status
        let snapshot: M3DataSnapshot
        var anchor: TimeZone? = nil
        /// The run's number within its day. A day's latest run is its highest.
        var generation = 0
        /// The run's own store.
        var destination: M3NativeRootIdentity? = nil
        /// The execution projection of the calendar the run follows.
        var projection: M3ExecutionProjection? = nil
    }

    /// Applies the calendar's persisted history cutoff to its scheduled-breaks
    /// days before the previous day is read, finishing any interrupted removal.
    static func applyHistoryRetention(executor: M3ProductionExecutorAdmission,
                                      source: CoreDataM3DataRepository) throws {
        let reservation = try executor.reserveIsolatedCalendar(source: source)
        defer { executor.releaseCalendar(reservation) }
        let scope = try executor.isolatedCalendarScope(for: source)
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        try admission.withFrozenCalendar(sample: { try source.loadSnapshot().retentionState?.historyClearedBefore }) { cutoff in
            do {
                _ = try retireHistory(in: executor.calendarDirectory, source: admission.stamp, executorScope: scope, cutoff: cutoff)
            } catch is RetiredHistoryResidue {}
        }
    }

    /// Cold discovery only inspects an existing pair. An incomplete pair or a
    /// mismatched authority is an error and cannot be interpreted as first use.
    /// Returns the latest run of the latest day (before `day`, when given).
    static func latest(executor: M3ProductionExecutorAdmission, source: CoreDataM3DataRepository,
                       before day: SelectedDayPlanDate? = nil) throws -> PriorDay? {
        let scope = try executor.isolatedCalendarScope(for: source)
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        return try admission.withFrozenCalendar(sample: { () }) { _ in
            try readLatest(in: executor.calendarDirectory, source: admission.stamp, executorScope: scope, before: day)
        }
    }

    /// Called under the isolated scope's exclusive planning gate before reopening its planner.
    /// Returns true for an unused calendar or after archiving its sole, verified, receipt-free seed.
    /// A started day keeps execution authority. An incomplete or mismatched pair fails closed.
    static func prepareFirstPlanningRecovery(executor: M3ProductionExecutorAdmission,
                                             source: CoreDataM3DataRepository) throws -> Bool {
        let reservation = try executor.reserveIsolatedCalendar(source: source)
        defer { executor.releaseCalendar(reservation) }
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        let scope = try executor.isolatedCalendarScope(for: source)
        let parent = executor.calendarDirectory
        return try admission.withFrozenCalendar(sample: { try source.loadSnapshot() }) { original in
            guard !M3NativeWire.contains(original) else { throw M3IsolatedHandoverError.invalidPredecessor }
            let (runs, links) = try runNames(in: parent)
            guard runs.count == 1, let run = runs.first, run.generation == 0 else {
                // The ordinary pair checks also refuse a dangling link or an incomplete later day.
                guard try readLatest(in: parent, source: admission.stamp, executorScope: scope) == nil else { return false }
                try syncDirectory(parent)
                return true
            }
            let root = run.dayURL(in: parent)
            let linkURL = run.linkURL(in: parent)
            let stagedURL = root.appending(path: "retiring-planning-seed.json")
            let staged: Bool
            if links == [run.linkName] {
                guard try readLatest(in: parent, source: admission.stamp, executorScope: scope)?.status == .unstarted
                else { return false }
                staged = false
            } else {
                guard links.isEmpty else { throw M3IsolatedHandoverError.invalidPredecessor }
                staged = true
            }
            let activeLink = staged ? stagedURL : linkURL
            var rootInfo = stat()
            guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR,
                  rootInfo.st_uid == geteuid(), let next = try StorageRootAdmission.join(at: root, role: .application) else {
                throw M3IsolatedHandoverError.invalidPredecessor
            }
            defer { try? next.close() }
            let link = try readLink(activeLink)
            guard !next.isCreating, link.names(run), link.source == .init(admission.stamp),
                  link.destination == .init(next.stamp), let runtime = original.runtime else {
                throw M3IsolatedHandoverError.invalidPredecessor
            }
            // A version 1 seed is checked against the whole calendar; a version 2
            // seed against the calendar's execution projection.
            let expected: M3DataSnapshot?
            if link.version == 1 {
                guard try M3NativeWire.digest(original) == link.sourceDigest else { throw M3IsolatedHandoverError.invalidPredecessor }
                let seed = M3LegacyCalendarBaseline.planningSeed(original, runtime: runtime)
                expected = try M3LegacyCalendarBaseline.executionSeed(seed, recordedDigest: link.seedDigest)
            } else {
                guard try M3ExecutionProjection(original) == link.projection else { throw M3IsolatedHandoverError.invalidPredecessor }
                expected = nil
            }
            // Source gate, then destination gate, then the drained destination attachment lock.
            // Recheck the actual database under these locks before changing either canonical name.
            return try next.withFrozenCalendar(requireDetached: true, sample: {
                try CoreDataM3DataRepository.recordedCalendarSnapshot(admission: next)
            }) { snapshot in
                guard expected.map({ snapshot == $0 }) ?? true, try M3NativeWire.digest(snapshot) == link.seedDigest,
                      try link.projection.map({ try M3ExecutionProjection(snapshot) == $0 }) ?? true,
                      try readLink(activeLink) == link else { throw M3IsolatedHandoverError.invalidPredecessor }
                let archive = parent.appending(path: "retired-planning-seed-" + link.destination.rootID.uuidString)
                if !staged {
                    try moveWithoutReplacing(linkURL, to: stagedURL)
                }
                // Durably stage the link first. At this intermediate state the canonical day
                // is still joinable, so a restart can repeat every identity and content check.
                try syncDirectory(root)
                try syncDirectory(parent)
                try moveWithoutReplacing(root, to: archive)
                try syncDirectory(parent)
                return true
            }
        }
    }

    private static func moveWithoutReplacing(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
    }

    private static func syncDirectory(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw M3IsolatedHandoverError.invalidPredecessor }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw M3IsolatedHandoverError.invalidPredecessor }
    }

    /// Every run in the calendar folder, oldest first, and the names of the
    /// links present. Each day directory must name a date, or a date and a run.
    private static func runNames(in parent: URL) throws -> (runs: [RunName], links: Set<String>) {
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        let suffixes = names.filter { $0.hasPrefix("native-day-") }.map { String($0.dropFirst("native-day-".count)) }
        let runs = try suffixes.map { suffix -> RunName in
            guard let run = RunName(suffix: suffix) else { throw M3IsolatedHandoverError.invalidPredecessor }
            return run
        }.sorted()
        let links = Set(names.filter { $0.hasPrefix("native-link-") }.map { String($0.dropFirst("native-link-".count)) })
        return (runs, links)
    }

    private static func readLatest(in parent: URL, source: StorageRootStamp, executorScope: String,
                                   before limit: SelectedDayPlanDate? = nil) throws -> PriorDay? {
        let (runs, links) = try runNames(in: parent)
        guard links == Set(runs.map(\.linkName)) else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
        guard let last = runs.last(where: { run in limit.map { run.key < $0.storageKey } ?? true }) else { return nil }
        return try readDay(last, in: parent, source: source, executorScope: executorScope)
    }

    /// A day belongs to the calendar it was linked from. Clear History advances
    /// the calendar's generation in place, so a later generation of the same
    /// root and epoch is still that calendar.
    private static func linked(_ recorded: M3NativeRootIdentity, to source: StorageRootStamp) -> Bool {
        recorded.rootID == source.rootID && recorded.epoch == source.epoch && recorded.generation <= source.generation
    }

    private static func readDay(_ run: RunName, in parent: URL, source: StorageRootStamp,
                                executorScope: String) throws -> PriorDay {
        guard let day = SelectedDayPlanDate(iso8601Date: run.key) else { throw M3IsolatedHandoverError.invalidPredecessor }
        let root = run.dayURL(in: parent)
        let link = try readLink(run.linkURL(in: parent))
        guard link.names(run), linked(link.source, to: source) else { throw M3IsolatedHandoverError.invalidPredecessor }
        if run.generation > 0 {
            // A later run follows the day's run before it, while that run is still kept.
            let previous = RunName(key: run.key, generation: run.generation - 1).linkURL(in: parent)
            var info = stat()
            if lstat(previous.path, &info) == 0 {
                guard try readLink(previous).destination == link.predecessor else { throw M3IsolatedHandoverError.invalidPredecessor }
            } else if errno != ENOENT {
                throw M3IsolatedHandoverError.invalidPredecessor
            }
        }
        guard let admission = try StorageRootAdmission.join(at: root, role: .command) else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
        defer { try? admission.close() }
        guard link.destination == .init(admission.stamp) else { throw M3IsolatedHandoverError.invalidPredecessor }
        let prior = try CoreDataM3DataRepository.recordedCalendarSnapshot(admission: admission)
        guard let audit = try M3NativeReceiptAuthority.audit(prior) else {
            let projection = try M3ExecutionProjection(prior)
            guard try M3NativeWire.digest(prior) == link.seedDigest, link.projection.map({ $0 == projection }) ?? true else {
                throw M3IsolatedHandoverError.invalidPredecessor
            }
            let anchor = try prior.runtime.flatMap {
                try M3NativeWire.decode(GentleLoopConfiguration.self, $0.configuration).workdayCalendar?.anchorTimeZoneIdentifier
            }.flatMap(TimeZone.init(identifier:))
            return .init(day: day, status: .unstarted, snapshot: prior, anchor: anchor, generation: run.generation,
                         destination: link.destination, projection: projection)
        }
        let projection = M3ExecutionProjection(audit.origin)
        guard audit.origin.root == link.destination, audit.origin.domain == "isolated",
              M3ExecutorLaunchScope.sameCalendarExecutor(audit.origin.executorScope, executorScope),
              link.projection.map({ $0 == projection }) ?? true,
              let zone = TimeZone(identifier: audit.origin.coverage.anchor),
              WorkdayCalendar.date(at: audit.origin.coverage.startsAt, in: zone) == day else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
        let status: PriorDay.Status
        if audit.latest.marker.state == .cleanExit {
            guard prior.actualIntervals.allSatisfy({ $0.endedAt != nil }), prior.lifecycleIntervals.allSatisfy({ $0.endedAt != nil }),
                  try M3NativeAskEpisode.pending(prior)?.status != .awaitingDecision else {
                throw M3IsolatedHandoverError.invalidPredecessor
            }
            status = .cleanExit
        } else if (try? M3FollowingWorkdayTerminal.read(prior)) != nil {
            status = .trackingEnded
        } else if try abandoned(run, destination: link.destination, in: parent) {
            status = .abandoned
        } else {
            status = .running
        }
        return .init(day: day, status: status, snapshot: prior, anchor: zone, generation: run.generation,
                     destination: link.destination, projection: projection)
    }

    private static func abandoned(_ run: RunName, destination: M3NativeRootIdentity, in parent: URL) throws -> Bool {
        let url = abandonmentURL(run, in: parent)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            guard errno == ENOENT else { throw M3IsolatedHandoverError.invalidPredecessor }
            return false
        }
        let record: Abandonment = try readRecord(url)
        guard record.version == 1, record.day == run.key, record.destination == destination else {
            throw M3IsolatedHandoverError.invalidPredecessor
        }
        return true
    }

    /// Records that the person stopped the calendar's latest run, which is
    /// running but cannot record a clean exit. Called after the run is detached.
    /// `generation`, when given, must be the latest run's.
    static func abandon(executor: M3ProductionExecutorAdmission, source: CoreDataM3DataRepository,
                        day key: String, generation: Int? = nil, at now: Date) throws {
        let reservation = try executor.reserveIsolatedCalendar(source: source)
        defer { executor.releaseCalendar(reservation) }
        let scope = try executor.isolatedCalendarScope(for: source)
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        try admission.withFrozenCalendar(sample: { () }) { _ in
            let parent = executor.calendarDirectory
            let (runs, links) = try runNames(in: parent)
            guard links == Set(runs.map(\.linkName)), let last = runs.last, last.key == key,
                  generation.map({ $0 == last.generation }) ?? true,
                  try readDay(last, in: parent, source: admission.stamp, executorScope: scope).status == .running
            else { throw M3IsolatedHandoverError.invalidPredecessor }
            try recordAbandonment(last, in: parent, at: now)
        }
    }

    /// Writes the stop record of a run already verified as running.
    private static func recordAbandonment(_ run: RunName, in parent: URL, at now: Date) throws {
        let link = try readLink(run.linkURL(in: parent))
        let record = Abandonment(version: 1, day: run.key, destination: link.destination, abandonedAt: now)
        try M3NativeWire.encode(record).write(to: abandonmentURL(run, in: parent), options: .withoutOverwriting)
        try syncDirectory(parent)
    }

    private static let retiringHistoryLink = "retiring-history-link.json"
    private static let retiredHistoryPrefix = "retired-history-"

    /// Applies the calendar's history retention cutoff to its scheduled-breaks
    /// days. Oldest first, a closed run on a date before the cutoff whose
    /// records all ended by it is removed with its link; the first run that does
    /// not qualify, and every later run, is kept unchanged. A run followed by a
    /// later run of its day is closed, including one that never started.
    /// Callers hold the calendar's planning gate or its executor reservation.
    /// Returns the number of runs removed.
    static func retireHistory(in parent: URL, source: StorageRootStamp, executorScope: String,
                              cutoff: Date?) throws -> Int {
        var info = stat()
        guard lstat(parent.path, &info) == 0 else {
            guard errno == ENOENT else { throw M3IsolatedHandoverError.invalidPredecessor }
            return 0
        }
        try finishRetirements(in: parent)
        try discardUnfinishedCreation(in: parent)
        guard let cutoff else {
            try sweepRetired(in: parent)
            return 0
        }
        let (runs, links) = try runNames(in: parent)
        guard links == Set(runs.map(\.linkName)) else { throw M3IsolatedHandoverError.invalidPredecessor }
        var retired = 0
        for (index, run) in runs.enumerated() {
            let prior = try readDay(run, in: parent, source: source, executorScope: executorScope)
            let superseded = index + 1 < runs.count && runs[index + 1].key == run.key
            let closed = prior.status.isClosed || (superseded && prior.status == .unstarted)
            // A stopped day may hold intervals that never ended; they are as old as their start.
            let open = prior.status == .abandoned
            guard closed, let zone = prior.anchor,
                  WorkdayCalendar.date(at: cutoff, in: zone).storageKey > run.key,
                  prior.snapshot.actualIntervals.allSatisfy({ ($0.endedAt ?? (open ? $0.startedAt : .distantFuture)) <= cutoff }),
                  prior.snapshot.lifecycleIntervals.allSatisfy({ ($0.endedAt ?? (open ? $0.startedAt : .distantFuture)) <= cutoff })
            else { break }
            try retire(run.suffix, in: parent)
            retired += 1
        }
        try sweepRetired(in: parent)
        return retired
    }

    /// Reset removes all history: every scheduled-breaks day is retired,
    /// whatever its state. The executor must hold no run of this calendar.
    /// Returns how many days were retired.
    @discardableResult
    static func retireAllHistory(in parent: URL) throws -> Int {
        var info = stat()
        guard lstat(parent.path, &info) == 0 else {
            guard errno == ENOENT else { throw M3IsolatedHandoverError.invalidPredecessor }
            return 0
        }
        try finishRetirements(in: parent)
        let (runs, links) = try runNames(in: parent)
        var retired = 0
        for run in runs {
            if links.contains(run.linkName) { try retire(run.suffix, in: parent) }
            else { try removeRetiring(run.suffix, in: parent) }
            retired += 1
        }
        // A link left without its day would make the emptied calendar invalid.
        for link in links.subtracting(runs.map(\.linkName)) {
            try FileManager.default.removeItem(at: parent.appending(path: "native-link-" + link))
        }
        try syncDirectory(parent)
        try sweepRetired(in: parent)
        return retired
    }

    /// A retired day was renamed out of the calendar but some of its files are
    /// still on disk. Retirement is not complete until a later attempt removes them.
    struct RetiredHistoryResidue: Error, Equatable {}

    #if DEBUG
    /// Fails this many of the run's next store detaches, before anything is detached.
    var shutdownFailuresForTesting = 0
    /// One run of a day by its number, as `latest` reads the newest one.
    static func runForTesting(executor: M3ProductionExecutorAdmission, source: CoreDataM3DataRepository,
                              day key: String, generation: Int) throws -> PriorDay {
        let scope = try executor.isolatedCalendarScope(for: source)
        guard let admission = source.rootAdmission else { throw M3NativeSessionError.invalidAuthority }
        return try admission.withFrozenCalendar(sample: { () }) { _ in
            try readDay(RunName(key: key, generation: generation), in: executor.calendarDirectory,
                        source: admission.stamp, executorScope: scope)
        }
    }
    /// Fails removal of retired days' files, as a busy or unwritable disk would.
    static var retiredRemovalFailureForTesting: (@MainActor (URL) throws -> Void)?
    /// Fails the final flush of the calendar directory after retired days'
    /// files are removed, as a disk that cannot flush would.
    static var retiredSyncFailureForTesting: (@MainActor (URL) throws -> Void)?
    /// Fails the device flush that follows a successful flush of the calendar
    /// directory, as a drive that cannot empty its write cache would.
    static var retiredDeviceFlushFailureForTesting: (@MainActor (URL) throws -> Void)?
    #endif

    /// Removes `url`; an item that is already gone counts as removed.
    private static func removeRetired(_ url: URL) throws {
        #if DEBUG
        try retiredRemovalFailureForTesting?(url)
        #endif
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {}
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {}
        var info = stat()
        guard lstat(url.path, &info) != 0, errno == ENOENT else { throw RetiredHistoryResidue() }
    }

    /// Removes every renamed day and every stop record whose run is gone, then
    /// flushes the calendar directory through to the drive's permanent storage
    /// so the removals survive a crash or power loss. The flush runs even when nothing is left to remove, so a later
    /// attempt also confirms an earlier removal that was never flushed.
    /// Throws `RetiredHistoryResidue` if any of them is still on disk or the
    /// removals could not be flushed.
    private static func sweepRetired(in parent: URL) throws {
        var residue = false
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        // A stop record whose run was already removed. Its name carries the
        // run's suffix: the day, then `.g<N>` for a later run of that day.
        for name in names where name.hasPrefix("native-abandoned-") && name.hasSuffix(".json") {
            let suffix = String(name.dropFirst("native-abandoned-".count).dropLast(".json".count))
            var info = stat()
            if lstat(parent.appending(path: "native-day-" + suffix).path, &info) != 0, errno == ENOENT {
                do { try removeRetired(parent.appending(path: name)) } catch { residue = true }
            }
        }
        for name in names where name.hasPrefix(retiredHistoryPrefix) {
            do { try removeRetired(parent.appending(path: name, directoryHint: .isDirectory)) } catch { residue = true }
        }
        if residue { throw RetiredHistoryResidue() }
        do { try flushRetiredRemovals(in: parent) } catch { throw RetiredHistoryResidue() }
    }

    /// Makes the retired days' removals durable before Clear History reports
    /// them gone. `fsync` only hands the directory update to the drive, which
    /// may still hold it in its write cache; `F_FULLFSYNC` asks the drive to
    /// write its cache to permanent storage, so a power loss cannot bring the
    /// removed days, or the renames before them, back.
    private static func flushRetiredRemovals(in parent: URL) throws {
        let fd = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw M3IsolatedHandoverError.invalidPredecessor }
        defer { Darwin.close(fd) }
        #if DEBUG
        try retiredSyncFailureForTesting?(parent)
        #endif
        guard fsync(fd) == 0 else { throw M3IsolatedHandoverError.invalidPredecessor }
        #if DEBUG
        try retiredDeviceFlushFailureForTesting?(parent)
        #endif
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw M3IsolatedHandoverError.invalidPredecessor }
    }

    /// The link moves inside its run first, so an interrupted removal leaves a
    /// run that is recognisably retiring rather than an unpaired run. `suffix`
    /// is the run's name after `native-day-`.
    private static func retire(_ suffix: String, in parent: URL) throws {
        let root = parent.appending(path: "native-day-" + suffix, directoryHint: .isDirectory)
        try moveWithoutReplacing(parent.appending(path: "native-link-" + suffix + ".json"),
                                 to: root.appending(path: retiringHistoryLink))
        try syncDirectory(root)
        try syncDirectory(parent)
        try removeRetiring(suffix, in: parent)
    }

    private static func removeRetiring(_ suffix: String, in parent: URL) throws {
        let root = parent.appending(path: "native-day-" + suffix, directoryHint: .isDirectory)
        let archive = parent.appending(path: retiredHistoryPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try moveWithoutReplacing(root, to: archive)
        try syncDirectory(parent)
        // The run is out of the calendar now; its files are removed by the
        // sweep that ends every retirement, which reports any that remain.
    }

    private static func finishRetirements(in parent: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        for name in names where name.hasPrefix("native-day-") {
            let suffix = String(name.dropFirst("native-day-".count))
            let root = parent.appending(path: name, directoryHint: .isDirectory)
            var info = stat()
            guard lstat(parent.appending(path: "native-link-" + suffix + ".json").path, &info) != 0, errno == ENOENT,
                  lstat(root.appending(path: retiringHistoryLink).path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { continue }
            try removeRetiring(suffix, in: parent)
        }
    }

    /// `open` was killed while it created the latest run: its folder exists but
    /// its creation never finished, so no session ever began in it and it holds
    /// no records. It leaves the calendar, and the next `open` creates the run
    /// again. Any other incomplete pair is left for the ordinary checks to refuse.
    private static func discardUnfinishedCreation(in parent: URL) throws {
        guard let run = try runNames(in: parent).runs.last else { return }
        func missing(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) != 0 && errno == ENOENT
        }
        let root = run.dayURL(in: parent)
        let unlinked = missing(run.linkURL(in: parent))
        // The store is created before the link, so with neither there is nothing to keep.
        guard unlinked && missing(root.appending(path: M3DataBootstrap.storeFilename)) || creationIsUnfinished(root) else { return }
        if unlinked { try removeRetiring(run.suffix, in: parent) } else { try retire(run.suffix, in: parent) }
    }

    /// Only an application join tells an unfinished creation from another
    /// pending operation. It needs the run's owner lock, so it is tried only
    /// after the shared join refused; a run in use is ready and passes that one.
    private static func creationIsUnfinished(_ root: URL) -> Bool {
        do {
            try StorageRootAdmission.join(at: root, role: .command)?.close()
            return false
        } catch StorageRootAdmissionError.pending {
            do { try StorageRootAdmission.join(at: root, role: .application)?.close() }
            catch StorageRootAdmissionError.incompleteFirstSetup { return true }
            catch {}
            return false
        } catch {
            return false
        }
    }

    /// Shutdown detaches the temporary store. Native clean exit or a terminal day
    /// must be evidenced by the host; detach itself creates no evidence.
    func shutdown() throws {
        #if DEBUG
        if shutdownFailuresForTesting > 0 {
            shutdownFailuresForTesting -= 1
            throw M3DataRepositoryError.storeUnavailable
        }
        #endif
        try repository.shutdown()
        try repository.rootAdmission?.close()
        executor.releaseCalendar(pin.reservation)
    }
}
