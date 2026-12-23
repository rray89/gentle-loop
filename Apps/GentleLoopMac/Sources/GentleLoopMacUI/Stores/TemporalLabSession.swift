#if DEBUG
import Foundation
import Observation

import GentleLoopCore

@MainActor @Observable
public final class TemporalLabSession {
    public let clock: TemporalLabClock
    public let identity: UUID
    public let storePath: String
    public private(set) var snapshot: M3DataSnapshot
    public private(set) var scenarios: [TemporalLabScenario]
    private(set) var runtimeInspector: M3RuntimeInspector?
    /// Only whole-store replacement changes this identity. Ordinary plan saves
    /// keep the production calendar/editor identity and its scroll position.
    private(set) var repositoryGeneration = UUID()
    private let repository: any M3DataRepository
    private let runtimeActionService: M3RuntimeActionService
    private(set) var awayCoordinator: M3AwayCoordinator
    private let storage: TemporalLabStorage
    private let scheduleClock = LabScheduleClockSample()
    private(set) var askFirstTopology: M3AskFirstTopology = .asymmetric
    private(set) var askFirstRetryDelay: M3AskFirstRetryDelay = .fiveMinutes
    private(set) var askFirstLightConfirmation: String?
    private var askFirstLightConfirmationAt: Date?

    var isAskFirstScenario: Bool { M3AskFirstLabScenario.owns(snapshot) }

    public static func open() throws -> TemporalLabSession {
        let storage = try TemporalLabStorage(root: TemporalLabStorage.defaultRoot())
        let repository = try CoreDataM3DataRepository.open(storeURL: storage.repositoryURL)
        let systemClock = SystemClockSource()
        return try TemporalLabSession(storage: storage, repository: repository,
                                      clock: TemporalLabClock(source: systemClock.read))
    }

    /// Internal injection is deliberately Debug-only. The public UI entry point
    /// can only open the fixed Lab root; it never receives a production store.
    init(storage: TemporalLabStorage, repository: any M3DataRepository,
         clock: TemporalLabClock) throws {
        self.storage = storage
        self.repository = repository
        let runtimeActionService = M3RuntimeActionService(
            repository: repository,
            admission: M3RuntimeActionService.a03Admission
        )
        self.runtimeActionService = runtimeActionService
        self.awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        self.clock = clock
        storePath = storage.repositoryURL.path
        let snapshot = try repository.loadSnapshot()
        let archive: TemporalLabArchive
        if let saved = try storage.loadArchive() {
            archive = saved
        } else {
            guard snapshot == Self.empty else {
                throw TemporalLabStorageError.unsupportedArchive
            }
            archive = TemporalLabArchive(identity: UUID())
            try storage.saveArchive(archive)
        }
        guard snapshot.deviceIdentities.allSatisfy({ $0.deviceID == archive.identity }),
              snapshot.runtime == nil || snapshot.runtime?.deviceID == archive.identity else {
            throw TemporalLabStorageError.unsupportedArchive
        }
        identity = archive.identity
        scenarios = archive.scenarios
        self.snapshot = snapshot
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
    }

    public func saveScenario(named rawName: String) throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80 else {
            throw TemporalLabStorageError.invalidScenarioName
        }
        let scenario = TemporalLabScenario(
            id: UUID(), name: name, clock: clock.capture(),
            snapshot: TemporalLabSnapshot(try repository.loadSnapshot())
        )
        // New names never silently overwrite an existing saved experiment.
        let updated = scenarios + [scenario]
        try storage.saveArchive(TemporalLabArchive(identity: identity, scenarios: updated))
        scenarios = updated
    }

    public func loadScenario(id: UUID) throws {
        guard let scenario = scenarios.first(where: { $0.id == id }) else {
            throw TemporalLabStorageError.missingScenario
        }
        let restored = scenario.snapshot.value
        guard scenario.clock.date.timeIntervalSinceReferenceDate.isFinite,
              scenario.clock.elapsed.isFinite, scenario.clock.elapsed >= 0,
              restored.deviceIdentities.allSatisfy({ $0.deviceID == identity }),
              restored.runtime == nil || restored.runtime?.deviceID == identity else {
            throw TemporalLabStorageError.unsupportedArchive
        }
        try storage.validateFiles()
        try repository.install(restored)
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        snapshot = restored
        clock.restore(scenario.clock)
        askFirstTopology = .asymmetric
        askFirstRetryDelay = .fiveMinutes
        askFirstLightConfirmation = nil
        askFirstLightConfirmationAt = nil
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        repositoryGeneration = UUID()
        if isAskFirstScenario {
            if let pending = try M3PendingPayload.current(in: restored.actionEvents),
               let details = pending.askFirst {
                askFirstTopology = details.topology
                askFirstRetryDelay = details.retryDelay
            }
            if awayCoordinator.activeReasons.isEmpty {
                _ = try advanceAskFirstAtCurrentTime()
            }
        }
    }

    public func returnToRealTime() { clock.returnToRealTime() }

    func returnToRealTimeAndReconcile() throws {
        clock.returnToRealTime()
        try reconcileCurrentLabMode()
    }

    func changeAwayReason(_ reason: M3AwayReason, isActive: Bool) throws {
        let change: SystemAwayBoundary.Change = isActive
            ? .reasonsChanged(added: [reason], removed: [])
            : .reasonsChanged(added: [], removed: [reason])
        let boundary = awayCoordinator.makeLabBoundary(change: change, reading: clock.read())
        try receiveAwayBoundary(boundary)
    }

    func receiveAwayBoundary(_ boundary: SystemAwayBoundary) throws {
        _ = try awayCoordinator.receive(boundary)
        try refreshStoredSnapshot()
    }

    func reconcileAwayWorkdayEdges() throws {
        _ = try awayCoordinator.advanceWorkday(to: clock.read())
        try refreshStoredSnapshot()
    }

    func stepClock(seconds: TimeInterval) throws {
        clock.step(seconds: seconds)
        try reconcileCurrentLabMode()
    }

    func jumpClock(to date: Date) throws {
        clock.jump(to: date)
        try reconcileCurrentLabMode()
    }

    func jumpClock(toMinutePrecision date: Date) throws {
        clock.jump(toMinutePrecision: date)
        try reconcileCurrentLabMode()
    }

    /// Called only after the UI's explicit confirmation. Clear contents using
    /// the repository seam, never recursively delete any directory.
    public func clearLabData() throws {
        try storage.validateFiles()
        let previous = try repository.loadSnapshot()
        try repository.install(Self.empty)
        do {
            try storage.saveArchive(TemporalLabArchive(identity: identity))
        } catch {
            try repository.install(previous)
            throw error
        }
        snapshot = Self.empty
        askFirstTopology = .asymmetric
        askFirstRetryDelay = .fiveMinutes
        askFirstLightConfirmation = nil
        askFirstLightConfirmationAt = nil
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        scenarios = []
        clock.returnToRealTime()
        repositoryGeneration = UUID()
    }

    public var nextBoundary: Date? {
        let now = clock.read().wallTime
        return snapshot.plannedOccurrences.flatMap { [$0.startsAt, $0.endsAt] }
            .filter { $0 > now }.min()
    }

    public func jumpToNextBoundary() {
        if let nextBoundary { clock.jump(to: nextBoundary) }
    }

    func jumpToNextBoundaryAndReconcile() throws {
        if let nextBoundary { clock.jump(to: nextBoundary) }
        try reconcileCurrentLabMode()
    }

    private func reconcileCurrentLabMode() throws {
        if isAskFirstScenario && awayCoordinator.activeReasons.isEmpty {
            _ = try advanceAskFirstAtCurrentTime()
        } else {
            try reconcileAwayWorkdayEdges()
        }
    }

    /// Only an authored, fixed sample. Advancing the clock does not invent
    /// execution/policy transitions; A03 will attach the production runtime.
    public func loadFoundationSample() throws {
        let sample = try TemporalLabFoundationSample.make(identity: identity)
        try storage.validateFiles()
        try repository.install(sample)
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        snapshot = sample
        clock.jump(to: TemporalLabFoundationSample.start.addingTimeInterval(10 * 60))
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        repositoryGeneration = UUID()
    }

    /// Load an explicitly fresh native-runtime fixture. This is separate from
    /// migration and never clears a compatibility session payload in place.
    public func loadRuntimeExecutionSample() throws {
        let sample = try M3RuntimeActionService.makeFreshLabSnapshot(identity: identity)
        try storage.validateFiles()
        try repository.install(sample)
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        snapshot = sample
        clock.jump(to: TemporalLabFoundationSample.start)
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        repositoryGeneration = UUID()
    }

    func loadAwayLifecycleSample(focusWithPending: Bool) throws {
        let sample = try M3RuntimeActionService.makeAwayLifecycleLabSnapshot(
            identity: identity, focusWithPending: focusWithPending
        )
        try storage.validateFiles()
        try repository.install(sample)
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        snapshot = sample
        let base = TemporalLabFoundationSample.start
        clock.jump(to: focusWithPending ? base.addingTimeInterval(20 * 60) : base)
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        repositoryGeneration = UUID()
    }

    func loadAskFirstScenario() throws {
        let sample = try M3AskFirstLabScenario.make(identity: identity)
        try storage.validateFiles()
        try repository.install(sample)
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        snapshot = sample
        askFirstTopology = .asymmetric
        askFirstRetryDelay = .fiveMinutes
        askFirstLightConfirmation = nil
        askFirstLightConfirmationAt = nil
        clock.jump(to: M3AskFirstLabScenario.start)
        _ = try advanceAskFirstAtCurrentTime()
        repositoryGeneration = UUID()
    }

    func configureAskFirst(topology: M3AskFirstTopology, retryDelay: M3AskFirstRetryDelay) {
        askFirstTopology = topology
        askFirstRetryDelay = retryDelay
    }

    @discardableResult
    func advanceAskFirstAtCurrentTime() throws -> M3AskFirstStep {
        guard isAskFirstScenario else { throw M3RuntimeActionServiceError.unsupportedScenario }
        guard awayCoordinator.activeReasons.isEmpty else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        let step = try M3AskFirstRuntimeService(repository: repository).advance(
            at: clock.read(), topology: askFirstTopology, retryDelay: askFirstRetryDelay
        )
        if case .lightConfirmation = step {
            askFirstLightConfirmation = "Same-type transition confirmed. A new bound execution started at the current Lab time."
            askFirstLightConfirmationAt = clock.read().wallTime
        } else if askFirstLightConfirmationAt != clock.read().wallTime {
            askFirstLightConfirmation = nil
            askFirstLightConfirmationAt = nil
        }
        try refreshStoredSnapshot()
        return step
    }

    @discardableResult
    func startAskFirstPending(_ token: M3AskFirstPendingToken) throws -> M3AskFirstStep {
        try applyAskFirstUserAction(token) { service, token, reading in
            try service.startPending(expected: token, at: reading)
        }
    }

    @discardableResult
    func skipAskFirstPending(_ token: M3AskFirstPendingToken) throws -> M3AskFirstStep {
        try applyAskFirstUserAction(token) { service, token, reading in
            try service.skipPending(expected: token, at: reading)
        }
    }

    @discardableResult
    func hideAskFirstPending(_ token: M3AskFirstPendingToken) throws -> M3AskFirstStep {
        try applyAskFirstUserAction(token) { service, token, reading in
            try service.hidePending(expected: token, at: reading)
        }
    }

    private func applyAskFirstUserAction(
        _ token: M3AskFirstPendingToken,
        _ action: (M3AskFirstRuntimeService, M3AskFirstPendingToken, ClockReading) throws -> M3AskFirstStep
    ) throws -> M3AskFirstStep {
        guard isAskFirstScenario, awayCoordinator.activeReasons.isEmpty else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        let result = try action(M3AskFirstRuntimeService(repository: repository), token, clock.read())
        try refreshStoredSnapshot()
        return result
    }

    /// A separate contract fixture with an explicit persisted Idle interval.
    /// The accepted first-slice fixture remains available above with no Actual
    /// row at the tracking start.
    func loadRuntimeContractSample() throws {
        let sample = try M3RuntimeActionService.makeContractLabSnapshot(identity: identity)
        try storage.validateFiles()
        try repository.install(sample)
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        snapshot = sample
        clock.jump(to: TemporalLabFoundationSample.start.addingTimeInterval(1))
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        repositoryGeneration = UUID()
    }

    public func loadScheduleInspectorSample() throws {
        try storage.validateFiles()
        try repository.install(TemporalLabScheduleInspectorSample.make(identity: identity, persistedCalendar: true))
        awayCoordinator = try Self.makeAwayCoordinator(
            repository: repository, clock: clock, runtimeActionService: runtimeActionService
        )
        clock.jump(to: TemporalLabScheduleInspectorSample.now)
        snapshot = try repository.loadSnapshot()
        runtimeInspector = try? runtimeActionService.inspect(at: clock.read().wallTime)
        repositoryGeneration = UUID()
    }

    func makeScheduleInspectorService() throws -> PlanCommandService {
        guard let repository = repository as? CoreDataM3DataRepository else {
            throw M3DataRepositoryError.storeUnavailable
        }
        _ = scheduleInspectorNow()
        let clock = scheduleClock
        return PlanCommandService(
            store: M3SelectedDayPlanStore(repository: repository, timeZone: TemporalLabScheduleInspectorSample.zone,
                                          observationClock: { clock.read() }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: M3GentleLoopConfigurationStore(repository: repository)),
            editPolicy: .unstarted(now: { clock.read() }, timeZoneIdentifier: "GMT")
        )
    }

    func makeFutureWorkdayService() throws -> FutureWorkdayService {
        guard let repository = repository as? CoreDataM3DataRepository else { throw M3DataRepositoryError.storeUnavailable }
        let clock = scheduleClock
        return FutureWorkdayService(repository: repository, clock: { clock.read() }, timeZone: TemporalLabScheduleInspectorSample.zone)
    }

    func scheduleInspectorNow() -> Date {
        let now = clock.read().wallTime
        scheduleClock.update(now)
        return now
    }

    func refreshStoredSnapshot() throws {
        snapshot = try repository.loadSnapshot()
        do {
            runtimeInspector = try runtimeActionService.inspect(at: clock.read().wallTime)
        } catch M3RuntimeActionServiceError.unsupportedScenario {
            // The Lab also hosts non-A03 production fixtures such as the A06
            // schedule inspector. Those snapshots have no native runtime
            // inspector, while admitted A03 projection failures must remain
            // visible to the caller.
            runtimeInspector = nil
        }
    }

    var canRunNativeRuntimeActions: Bool {
        awayCoordinator.activeReasons.isEmpty && runtimeActionService.canRun(snapshot: snapshot)
    }

    private static func makeAwayCoordinator(
        repository: any M3DataRepository,
        clock: TemporalLabClock,
        runtimeActionService: M3RuntimeActionService
    ) throws -> M3AwayCoordinator {
        try M3AwayCoordinator(
            repository: repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: repository),
            readClock: { clock.read() },
            applyRuntime: { try runtimeActionService.apply($0) }
        )
    }

    func prepareRuntimeAction(
        _ request: M3RuntimeRequest,
        operationID: UUID = UUID()
    ) throws -> M3RuntimeAction {
        try runtimeActionService.prepare(
            request,
            operationID: operationID,
            at: clock.read().wallTime
        )
    }

    func manualPlannedOccurrenceID(for target: M3ActualKind) -> UUID? {
        let planKind: M3PlanKind
        switch target {
        case .focus:
            planKind = .focus
        case .rest:
            planKind = .rest
        case .idle, .away, .unavailable, .unknown:
            return nil
        }
        let now = clock.read().wallTime
        return snapshot.plannedOccurrences.first {
            $0.kind == planKind
                && M3RuntimeTransitionContext.occurrenceIsEligible(
                    $0,
                    at: now,
                    allowingEarlyManualBinding: true
                )
        }?.occurrenceID
    }

    func prepareRuntimeAction(
        target: M3ActualKind,
        plannedOccurrenceID: UUID? = nil
    ) throws -> M3RuntimeAction {
        switch target {
        case .focus:
            return try prepareRuntimeAction(.manualSwitch(
                target: .focus,
                plannedOccurrenceID: plannedOccurrenceID
            ))
        case .rest:
            return try prepareRuntimeAction(.manualSwitch(
                target: .rest,
                plannedOccurrenceID: plannedOccurrenceID
            ))
        case .idle:
            return try prepareRuntimeAction(.syncTrackedState(
                target: .idle,
                plannedOccurrenceID: nil
            ))
        case .away, .unavailable, .unknown:
            throw M3RuntimeActionServiceError.invalidAction
        }
    }

    @discardableResult
    func applyRuntimeAction(_ action: M3RuntimeAction) throws -> M3ActualTransitionResult {
        let result = try awayCoordinator.applyRuntimeAction(action)
        snapshot = try repository.loadSnapshot()
        runtimeInspector = try runtimeActionService.inspect(at: clock.read().wallTime)
        return result
    }

    public func plannedTimeline(at date: Date) -> TodayTimeline? {
        let plans = snapshot.plannedOccurrences
        guard let first = plans.map(\.startsAt).min(),
              let last = plans.map(\.endsAt).max() else { return nil }
        let boundary = min(max(date, first), last)
        let segments = plans.map { plan in
            // Preserve the authored occurrence; elapsed totals clip at the boundary.
            TimelineSegment(
                id: plan.occurrenceID.uuidString, lane: .planned,
                category: plan.kind == .focus ? .plannedFocus : .plannedRest,
                start: plan.startsAt, end: plan.endsAt,
                disposition: plan.startsAt <= date ? .elapsed : .scheduled
            )
        }
        return try? TodayTimeline(axisStart: first, axisEnd: last,
                                  observationBoundary: boundary, segments: segments)
    }

    private static var empty: M3DataSnapshot {
        M3DataSnapshot(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: [])
    }
}
/// Core Data validates on its private queue while the caller is blocked. A
/// sampled Lab time crosses that boundary without accessing MainActor state.
private final class LabScheduleClockSample: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date.distantPast
    func update(_ date: Date) { lock.withLock { self.date = date } }
    func read() -> Date { lock.withLock { date } }
}
#endif
