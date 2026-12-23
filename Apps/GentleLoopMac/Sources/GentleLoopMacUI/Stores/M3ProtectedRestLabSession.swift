#if DEBUG
import Foundation
import Observation

import GentleLoopCore

@MainActor @Observable
final class M3ProtectedRestLabSession {
    let identity: UUID
    let storePath: String
    let clock: TemporalLabClock
    let origin: M3ProtectedRestLabOrigin
    let resolution: M3ProtectedRestLabResolution
    let strategy: M3ProtectedRestStrategy

    private let rootURL: URL
    private(set) var repository: CoreDataM3DataRepository
    private(set) var snapshot: M3DataSnapshot
    private var protectedService: M3ProtectedRestRuntimeService
    private var askService: M3AskFirstRuntimeService
    private var awayCoordinator: M3AwayCoordinator
    private var isClosed = false
    private var lastInjectedSignal: M3ProtectedRestSignal = .unavailable

    private(set) var errorMessage: String?
    private(set) var lastActionMessage: String?

    private init(
        identity: UUID,
        rootURL: URL,
        storeURL: URL,
        origin: M3ProtectedRestLabOrigin,
        resolution: M3ProtectedRestLabResolution,
        strategy: M3ProtectedRestStrategy,
        snapshot: M3DataSnapshot,
        repository: CoreDataM3DataRepository,
        clock: TemporalLabClock
    ) throws {
        self.identity = identity
        self.rootURL = rootURL
        storePath = storeURL.path
        self.origin = origin
        self.resolution = resolution
        self.strategy = strategy
        self.snapshot = snapshot
        self.repository = repository
        self.clock = clock
        let protectedService = M3ProtectedRestRuntimeService(
            repository: repository,
            strategy: strategy,
            topology: .asymmetric,
            retryDelay: .fiveMinutes
        )
        self.protectedService = protectedService
        askService = M3AskFirstRuntimeService(
            repository: repository,
            admission: M3ProtectedRestLabScenario.admission
        )
        let actions = M3RuntimeActionService(
            repository: repository,
            admission: M3ProtectedRestLabScenario.admission
        )
        awayCoordinator = try M3AwayCoordinator(
            repository: repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: repository),
            readClock: { clock.read() },
            applyRuntime: { try actions.apply($0) }
        )
    }

    static func openIsolated(
        origin: M3ProtectedRestLabOrigin = .focus,
        resolution: M3ProtectedRestLabResolution = .nextFocus,
        strategy: M3ProtectedRestStrategy = .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes)
    ) throws -> M3ProtectedRestLabSession {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-a15-" + UUID().uuidString,
            isDirectory: true
        )
        guard !FileManager.default.fileExists(atPath: root.path) else {
            throw TemporalLabStorageError.unsafeRoot
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let identity = UUID()
        let storeURL = root.appending(path: "a15.sqlite")
        var openedRepository: CoreDataM3DataRepository?
        do {
            let snapshot = try M3ProtectedRestLabScenario.makeSnapshot(
                identity: identity,
                origin: origin,
                resolution: resolution
            )
            // Admission runs before the isolated database is installed.
            _ = try M3ProtectedRestLabScenario.admit(snapshot)
            let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
            openedRepository = repository
            try repository.install(snapshot)
            let source = M3ProtectedRestLabClockSource(at: M3ProtectedRestLabScenario.start)
            let clock = TemporalLabClock(source: source.read)
            clock.jump(to: M3ProtectedRestLabScenario.start)
            return try M3ProtectedRestLabSession(
                identity: identity,
                rootURL: root,
                storeURL: storeURL,
                origin: origin,
                resolution: resolution,
                strategy: strategy,
                snapshot: snapshot,
                repository: repository,
                clock: clock
            )
        } catch {
            try? openedRepository?.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    var now: Date { clock.read().wallTime }
    var reading: ClockReading { clock.read() }
    var protectedState: M3ProtectedRestState? {
        try? M3ProtectedRestState.current(in: snapshot.actionEvents)
    }
    var pending: M3PendingPayload? {
        try? M3PendingPayload.current(in: snapshot.actionEvents)
    }
    var protectedOutcomes: [M3ProtectedRestOutcomeEvent] {
        (try? M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents).map(\.1)) ?? []
    }
    var currentActual: M3ActualInterval? {
        snapshot.actualIntervals.first(where: { $0.endedAt == nil })
    }
    var executionHistory: [M3ActualInterval] {
        snapshot.actualIntervals.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.executionID.uuidString < $1.executionID.uuidString
        }
    }
    var clearCandidate: M3ProtectedRestClearCandidate? { protectedService.clearCandidate }
    var currentPendingToken: M3AskFirstPendingToken? {
        guard let pending, pending.status == .awaitingDecision, pending.askFirst != nil else { return nil }
        return M3AskFirstPendingToken(pending)
    }
    var isProtectedDelayActive: Bool { protectedState?.ownsDelay == true }
    var isAway: Bool {
        !awayCoordinator.activeReasons.isEmpty || currentActual?.kind == .away
    }
    var hasNextFocus: Bool {
        snapshot.plannedOccurrences.contains(where: {
            $0.kind == .focus && $0.startsAt >= (protectedState?.occurrenceEndsAt ?? now)
        })
    }
    var usesAskFirst: Bool {
        if case .askFirst = strategy { return true }
        return false
    }
    var strategyLabel: String {
        switch strategy {
        case .autoStart: "Auto Start"
        case let .askFirst(topology, retryDelay):
            "Ask First · " + topology.rawValue + " · retry " + String(retryDelay.rawValue) + "s"
        }
    }
    var protectedStateDescription: String {
        guard let state = protectedState else { return "None" }
        return state.phase.rawValue
            + " · generation …" + state.generationID.uuidString.suffix(6)
            + " · revision " + String(state.revision)
            + " · T " + Self.timestamp(state.occurrenceStartsAt)
            + " · E " + Self.timestamp(state.occurrenceEndsAt)
    }
    var pendingDescription: String {
        guard let pending else { return "None" }
        let prompt = pending.askFirst?.promptState.rawValue ?? "legacy"
        return pending.status.rawValue
            + " · revision " + String(pending.revision)
            + " · " + prompt
            + " · generation …" + pending.generationID.uuidString.suffix(6)
    }
    var currentActualDescription: String {
        guard let actual = currentActual else { return "None" }
        return actual.kind.rawValue
            + " · execution …" + actual.executionID.uuidString.suffix(6)
            + " · planned " + (actual.plannedOccurrenceID?.uuidString.suffix(6) ?? "none")
    }
    var outcomeDescription: String {
        guard let outcome = protectedOutcomes.last else { return "None" }
        return outcome.kind.rawValue
            + " · " + Self.timestamp(outcome.resolvedAt)
            + " · generation …" + outcome.generationID.uuidString.suffix(6)
    }
    var askOutcomeDescription: String {
        guard let outcome = try? M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).last?.1 else {
            return "None"
        }
        return outcome.kind.rawValue
            + " · " + Self.timestamp(outcome.resolvedAt)
            + " · generation …" + outcome.generationID.uuidString.suffix(6)
    }
    var clearCandidateDescription: String {
        guard let candidate = clearCandidate else { return "None" }
        let elapsed = max(0, reading.continuousTime.seconds - candidate.startedAtContinuousSeconds)
        return String(format: "%.3f / 5.000 continuous seconds", elapsed)
    }
    var canRestNow: Bool {
        guard let state = protectedState,
              state.isUnresolved,
              !isAway,
              state.occurrenceStartsAt <= now,
              now < state.occurrenceEndsAt,
              let actual = currentActual else { return false }
        return actual.executionID == state.originExecutionID && actual.kind == state.originKind
    }
    var canStartReleasedAskRest: Bool {
        protectedState?.phase == .releasedToAsk
            && pending?.status == .awaitingDecision
            && !isAway
    }

    func actualHistoryRow(_ interval: M3ActualInterval) -> String {
        let end = interval.endedAt.map(Self.timestamp) ?? "open"
        return interval.kind.rawValue
            + " · " + Self.timestamp(interval.startedAt) + "–" + end
            + " · execution …" + interval.executionID.uuidString.suffix(6)
    }

    func offerAskFirstAtBoundary() throws {
        guard !isClosed,
              case .askFirst = strategy,
              now == M3ProtectedRestLabScenario.start else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let result = try askService.advance(
            at: reading,
            topology: .asymmetric,
            retryDelay: .fiveMinutes
        )
        lastActionMessage = "Ask First boundary processed: " + String(describing: result)
        try refreshSnapshot()
    }

    func signalProtectedApp() throws {
        try observe(.protected(bundleIdentifier: M3ProtectedRestLabScenario.protectedBundleIdentifier))
    }

    func signalGentleLoop() throws {
        try observe(.gentleLoop)
    }

    func signalOtherNonProtectedApp() throws {
        try observe(.otherNonProtected(bundleIdentifier: M3ProtectedRestLabScenario.otherBundleIdentifier))
    }

    func signalUnknown() throws {
        try observe(.unknown)
    }

    func signalUnavailable() throws {
        try observe(.unavailable)
    }

    private func observe(_ signal: M3ProtectedRestSignal) throws {
        let result = try protectedService.observe(signal, at: reading)
        lastInjectedSignal = signal
        lastActionMessage = Self.describe(result)
        try refreshSnapshot()
    }

    func removeSelectedProtection() throws {
        let result = try protectedService.removeSelectedProtection(
            currentForeground: lastInjectedSignal,
            at: reading
        )
        lastActionMessage = "Protection removed: " + Self.describe(result)
        try refreshSnapshot()
    }

    func checkStableClear() throws {
        let result = try protectedService.checkStableClear(at: reading)
        lastActionMessage = Self.describe(result)
        if case .releasedToAsk = result {
            _ = try askService.advance(
                at: reading,
                topology: .asymmetric,
                retryDelay: .fiveMinutes
            )
        }
        try refreshSnapshot()
    }

    @discardableResult
    func deliverStableClearCallback(candidateToken: UUID) throws -> M3ProtectedRestRuntimeResult {
        let result = try protectedService.checkStableClear(
            candidateToken: candidateToken,
            at: reading
        )
        if case .releasedToAsk = result {
            _ = try askService.advance(
                at: reading,
                topology: .asymmetric,
                retryDelay: .fiveMinutes
            )
        }
        try refreshSnapshot()
        return result
    }

    func restNow() throws {
        guard let state = protectedState else { throw M3DataRepositoryError.staleProtectedRestTransition }
        let receipt = try protectedService.restNow(
            generationID: state.generationID,
            protectedRevision: state.revision,
            at: reading
        )
        lastActionMessage = "Rest Now committed · outcome "
            + (receipt.outcomeEventID?.uuidString ?? "none")
        try refreshSnapshot()
    }

    func startReleasedAskRest() throws {
        guard protectedState?.phase == .releasedToAsk,
              let token = currentPendingToken else {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }
        _ = try askService.startPending(expected: token, at: reading)
        lastActionMessage = "Ask First Rest started as the released Pending decision."
        try refreshSnapshot()
    }

    func advanceClock(seconds: TimeInterval) throws {
        guard !isClosed, seconds.isFinite, seconds > 0 else { return }
        let target = now.addingTimeInterval(seconds)
        var iterations = 0
        while now < target, iterations < 64 {
            iterations += 1
            let next = nextAutomaticDeadline(before: target) ?? target
            let delta = next.timeIntervalSince(now)
            guard delta > 0 else { break }
            clock.step(seconds: delta)
            try processCurrentReading()
            if next == target { break }
        }
        if now < target {
            clock.step(seconds: target.timeIntervalSince(now))
            try processCurrentReading()
        }
        guard iterations < 64 else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
    }

    func advanceToNextResolution() throws {
        guard let state = protectedState, state.isUnresolved else { return }
        let target: Date
        if state.originKind == .idle {
            target = state.occurrenceEndsAt
        } else if let nextFocus = snapshot.plannedOccurrences
            .filter({
                $0.kind == .focus
                    && $0.startsAt >= state.occurrenceEndsAt
                    && $0.startsAt < state.workday.endsAt
            })
            .min(by: { $0.startsAt < $1.startsAt }) {
            target = nextFocus.startsAt
        } else {
            target = state.workday.endsAt
        }
        guard target > now else { return }
        try advanceClock(seconds: target.timeIntervalSince(now))
    }

    func jumpClock(to date: Date) throws {
        guard !isClosed, date.timeIntervalSinceReferenceDate.isFinite else { return }
        clock.jump(to: date)
        try processCurrentReading()
    }

    func simulateAway(isActive: Bool) throws {
        try simulateAway(isActive: isActive, at: reading)
    }

    /// Tests can inject Away at a shared timestamp without first firing a
    /// scheduled Protected Rest callback from that same instant.
    func simulateAway(isActive: Bool, at eventReading: ClockReading) throws {
        guard !isClosed else { return }
        if eventReading.wallTime != now {
            clock.jump(to: eventReading.wallTime)
        }
        let change: SystemAwayBoundary.Change = isActive
            ? .reasonsChanged(added: [.locked], removed: [])
            : .reasonsChanged(added: [], removed: [.locked])
        let boundary = awayCoordinator.makeLabBoundary(change: change, reading: eventReading)
        _ = try awayCoordinator.receive(boundary)
        protectedService.resetVolatileState()
        lastActionMessage = isActive
            ? "Away committed before same-time scheduled decisions."
            : "Returned from Away."
        try refreshSnapshot()
    }

    func reopenRepository() throws {
        guard !isClosed else { return }
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(
            storeURL: URL(fileURLWithPath: storePath)
        )
        snapshot = try repository.loadSnapshot()
        lastInjectedSignal = .unavailable
        protectedService = M3ProtectedRestRuntimeService(
            repository: repository,
            strategy: strategy,
            topology: .asymmetric,
            retryDelay: .fiveMinutes
        )
        askService = M3AskFirstRuntimeService(
            repository: repository,
            admission: M3ProtectedRestLabScenario.admission
        )
        let actions = M3RuntimeActionService(
            repository: repository,
            admission: M3ProtectedRestLabScenario.admission
        )
        awayCoordinator = try M3AwayCoordinator(
            repository: repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: repository),
            readClock: { self.clock.read() },
            applyRuntime: { try actions.apply($0) }
        )
        lastActionMessage = "Repository reopened; the five-second candidate was reset."
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func processCurrentReading() throws {
        let reading = clock.read()
        _ = try awayCoordinator.advanceWorkday(to: reading)
        let protectedResult = try protectedService.finalizeScheduledBoundary(at: reading)
        if case .suppressed = protectedResult {
            lastActionMessage = Self.describe(protectedResult)
        }
        let clearResult = try protectedService.checkStableClear(at: reading)
        if case .releasedToAsk = clearResult {
            lastActionMessage = Self.describe(clearResult)
        }
        if try M3ProtectedRestState.current(in: repository.loadSnapshot().actionEvents)?.phase == .releasedToAsk {
            let result = try askService.advance(
                at: reading,
                topology: .asymmetric,
                retryDelay: .fiveMinutes
            )
            if result != .unchanged {
                lastActionMessage = "Ask First owns the released decision: " + String(describing: result)
            }
        }
        let lockResult = try protectedService.lockAutomaticPathIfNeeded(at: reading)
        if case .locked = lockResult {
            lastActionMessage = Self.describe(lockResult)
        }
        try refreshSnapshot()
    }

    private func nextAutomaticDeadline(before target: Date) -> Date? {
        let reading = clock.read()
        var candidates: [Date] = []
        if let candidate = clearCandidate,
           candidate.continuousScopeID == reading.continuousTime.scopeID {
            let elapsed = reading.continuousTime.seconds - candidate.startedAtContinuousSeconds
            let delay = max(0, 5 - elapsed)
            if delay > 0 {
                candidates.append(reading.wallTime.addingTimeInterval(delay))
            } else {
                candidates.append(reading.wallTime)
            }
        }
        if let state = protectedState, state.ownsDelay {
            if state.occurrenceEndsAt > reading.wallTime {
                candidates.append(state.occurrenceEndsAt)
                let lockAt = state.occurrenceEndsAt.addingTimeInterval(-180 + 0.001)
                if lockAt > reading.wallTime { candidates.append(lockAt) }
            }
            if state.originKind == .focus,
               let nextFocus = snapshot.plannedOccurrences
                .filter({
                    $0.kind == .focus
                        && $0.startsAt >= state.occurrenceEndsAt
                        && $0.startsAt < state.workday.endsAt
                        && $0.startsAt > reading.wallTime
                })
                .min(by: { $0.startsAt < $1.startsAt }) {
                candidates.append(nextFocus.startsAt)
            }
            if state.workday.endsAt > reading.wallTime {
                candidates.append(state.workday.endsAt)
            }
        }
        return candidates
            .filter { $0 > reading.wallTime && $0 <= target }
            .min()
    }

    private func refreshSnapshot() throws {
        snapshot = try repository.loadSnapshot()
    }

    private static func describe(_ result: M3ProtectedRestRuntimeResult) -> String {
        switch result {
        case .signal(.latch): "Protected app latched."
        case .signal(.neutralGentleLoop): "Gentle Loop signal was neutral."
        case .signal(.candidateStarted): "Five-second clear candidate started."
        case .signal(.candidateContinues): "Clear candidate continued."
        case .signal(.candidateCancelled): "Clear candidate cancelled."
        case .signal(.ignored): "Signal was ignored."
        case .signal: "Signal reduced."
        case .delayed: "Protected delay committed."
        case .waitingForClear: "Waiting for five continuous seconds."
        case .locked: "Automatic path locked; Rest Now remains available."
        case .releasedToAsk: "Protected delay released to a real Ask First decision."
        case .started: "Rest started in one Protected Rest transaction."
        case .suppressed: "Protected Rest suppressed at its final boundary."
        case .unchanged: "No durable change."
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

@MainActor
private final class M3ProtectedRestLabClockSource {
    private let reading: ClockReading

    init(at date: Date) {
        reading = ClockReading(
            wallTime: date,
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        )
    }

    func read() -> ClockReading { reading }
}
#endif
