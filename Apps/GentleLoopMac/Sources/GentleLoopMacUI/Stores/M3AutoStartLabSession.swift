#if DEBUG
import Foundation
import Observation

import GentleLoopCore

struct M3AutoStartLabCountdown: Equatable {
    let occurrence: M3PlannedOccurrence
    let secondsRemaining: Int

    static func state(
        for occurrence: M3PlannedOccurrence,
        after previousEnd: Date?,
        at now: Date
    ) -> Self? {
        guard occurrence.startsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrence.endsAt.timeIntervalSinceReferenceDate.isFinite,
              occurrence.startsAt < occurrence.endsAt,
              now.timeIntervalSinceReferenceDate.isFinite,
              now < occurrence.startsAt
        else {
            return nil
        }

        let countdownStart = max(
            occurrence.startsAt.addingTimeInterval(-5),
            previousEnd ?? .distantPast
        )
        guard countdownStart < occurrence.startsAt, now >= countdownStart else {
            return nil
        }

        let remaining = Int(ceil(occurrence.startsAt.timeIntervalSince(now)))
        guard (1...5).contains(remaining) else { return nil }
        return Self(occurrence: occurrence, secondsRemaining: remaining)
    }
}

enum M3AutoStartLabFixture {
    case a09
    case a10(M3TransitionLabConfiguration)

    var initialTime: Date {
        switch self {
        case .a09: M3AutoStartLabScenario.initialTime
        case .a10: M3TransitionLabScenario.initialTime
        }
    }

    var isTransitionLab: Bool {
        if case .a10 = self { return true }
        return false
    }

    var storeName: String {
        isTransitionLab ? "a10.sqlite" : "a09.sqlite"
    }

    var rootPrefix: String {
        isTransitionLab ? "gentle-loop-a10" : "gentle-loop-a09"
    }

    var admission: M3RuntimeScenarioAdmissionProvider {
        switch self {
        case .a09: M3AutoStartLabScenario.admission
        case let .a10(configuration): M3TransitionLabScenario.admission(for: configuration)
        }
    }

    func makeSnapshot(identity: UUID) throws -> M3DataSnapshot {
        switch self {
        case .a09: try M3AutoStartLabScenario.makeSnapshot(identity: identity)
        case let .a10(configuration):
            try M3TransitionLabScenario.makeSnapshot(identity: identity, configuration: configuration)
        }
    }
}

@MainActor @Observable
final class M3AutoStartLabSession {
    private enum BoundaryKey: Hashable {
        case start(UUID)
        case endToIdle(UUID)
        case initializeIdle(Date)
        case trackingEnd(Date)
    }

    private enum ScheduledBoundary: Equatable {
        case start(M3PlannedOccurrence)
        case endToIdle(M3PlannedOccurrence)
        case transition(Date)

        var date: Date {
            switch self {
            case let .start(occurrence): occurrence.startsAt
            case let .endToIdle(occurrence): occurrence.endsAt
            case let .transition(date): date
            }
        }
    }

    private let fixture: M3AutoStartLabFixture
    private let repository: any M3DataRepository
    private let runtimeActionService: M3RuntimeActionService
    private let awayCoordinator: M3AwayCoordinator
    private let deadlineScheduler: any M3DeadlineScheduling
    private let labScheduler: TemporalLabManualDeadlineScheduler
    private let removeOwnedStore: (() -> Void)?
    private var cachedActions: [BoundaryKey: M3RuntimeAction] = [:]
    private var scheduledBoundary: ScheduledBoundary?
    private var scheduledToken: UUID?
    private var isClosed = false

    let identity: UUID
    let storePath: String
    let clock: TemporalLabClock
    private(set) var snapshot: M3DataSnapshot
    private(set) var autoStartEnabled = false
    private(set) var transitionStrategy: M3TransitionLabStrategy = .askFirst
    private(set) var askFirstTopology: M3AskFirstTopology = .asymmetric
    private(set) var lastStartedOccurrenceID: UUID?
    private(set) var lastStartedAt: Date?
    private(set) var sameTypeConfirmationMessage: String?
    private(set) var sameTypeConfirmationAt: Date?
    private(set) var errorMessage: String?

    init(
        identity: UUID,
        storeURL: URL,
        snapshot: M3DataSnapshot,
        repository: any M3DataRepository,
        clock: TemporalLabClock,
        scheduler: TemporalLabManualDeadlineScheduler = TemporalLabManualDeadlineScheduler(),
        fixture: M3AutoStartLabFixture = .a09,
        removeOwnedStore: (() -> Void)? = nil
    ) throws {
        self.identity = identity
        self.fixture = fixture
        storePath = storeURL.path
        self.snapshot = snapshot
        self.repository = repository
        self.clock = clock
        deadlineScheduler = scheduler
        labScheduler = scheduler
        self.removeOwnedStore = removeOwnedStore
        let runtimeActionService = M3RuntimeActionService(
            repository: repository,
            admission: fixture.admission
        )
        self.runtimeActionService = runtimeActionService
        awayCoordinator = try M3AwayCoordinator(
            repository: repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: repository),
            readClock: { clock.read() },
            applyRuntime: { try runtimeActionService.apply($0) }
        )
    }

    static func openIsolated() throws -> M3AutoStartLabSession {
        try openIsolated(fixture: .a09)
    }

    static func openTransitionScenario(
        configuration: M3TransitionLabConfiguration
    ) throws -> M3AutoStartLabSession {
        try openIsolated(fixture: .a10(configuration))
    }

    private static func openIsolated(
        fixture: M3AutoStartLabFixture
    ) throws -> M3AutoStartLabSession {
        let root = URL(fileURLWithPath: "/private/tmp/\(fixture.rootPrefix)-\(UUID().uuidString)",
                       isDirectory: true)
        guard !FileManager.default.fileExists(atPath: root.path) else {
            throw TemporalLabStorageError.unsafeRoot
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        let identity = UUID()
        let storeURL = root.appending(path: fixture.storeName)
        var openedRepository: CoreDataM3DataRepository?
        do {
            let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
            openedRepository = repository
            let snapshot = try fixture.makeSnapshot(identity: identity)
            try repository.install(snapshot)
            let clockSource = M3AutoStartLabClockSource(at: fixture.initialTime)
            let clock = TemporalLabClock(source: clockSource.read)
            clock.jump(to: fixture.initialTime)
            let session = try M3AutoStartLabSession(
                identity: identity,
                storeURL: storeURL,
                snapshot: snapshot,
                repository: repository,
                clock: clock,
                fixture: fixture,
                removeOwnedStore: {
                    try? repository.shutdown()
                    try? FileManager.default.removeItem(at: root)
                }
            )
            if fixture.isTransitionLab {
                session.refreshScheduledBoundary()
            }
            return session
        } catch {
            try? openedRepository?.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    var now: Date { clock.read().wallTime }

    var deadlineSchedulerIsArmed: Bool { scheduledBoundary != nil }
    var activeDeadlineToken: UUID? { scheduledToken }

    var currentActual: M3ActualInterval? {
        snapshot.actualIntervals.first(where: { $0.endedAt == nil })
    }

    var availability: M3DeadlineSessionAvailability {
        if !awayCoordinator.activeReasons.isEmpty || currentActual?.kind == .away {
            return .away
        }
        if currentActual?.kind == .unavailable { return .unavailable }
        if currentActual?.kind == .unknown { return .unknown }
        return .activeUnlocked
    }

    var availabilityLabel: String {
        switch availability {
        case .activeUnlocked: "Available in Lab"
        case .away: "Away"
        case .unavailable: "Unavailable"
        case .unknown: "Unknown"
        }
    }

    var suppressionMessage: String? {
        switch availability {
        case .activeUnlocked: nil
        case .away: "Auto Start countdown and starts are suppressed while Away."
        case .unavailable: "Auto Start countdown and starts are suppressed while Unavailable."
        case .unknown: "Auto Start countdown and starts are suppressed while lifecycle state is Unknown."
        }
    }

    var isTransitionLab: Bool { fixture.isTransitionLab }

    private var autoStartApplies: Bool {
        isTransitionLab ? transitionStrategy == .autoStart : autoStartEnabled
    }

    private var shouldProcessBoundaries: Bool {
        isTransitionLab || autoStartApplies
    }

    var nextScheduledBlock: M3PlannedOccurrence? {
        orderedOccurrences.first(where: { $0.startsAt > now })
    }

    var nextScheduledBlockTitle: String? {
        nextScheduledBlock.map(title(for:))
    }

    var countdown: M3AutoStartLabCountdown? {
        guard autoStartApplies, availability == .activeUnlocked,
              let occurrence = nextScheduledBlock,
              scheduledBoundary?.date == occurrence.startsAt
        else {
            return nil
        }
        let previousEnd = orderedOccurrences.last(where: {
            $0.dateKey == occurrence.dateKey && $0.startsAt < occurrence.startsAt
        })?.endsAt
        return M3AutoStartLabCountdown.state(
            for: occurrence,
            after: previousEnd,
            at: now
        )
    }

    var canAdvanceToNextCountdown: Bool {
        guard autoStartApplies, availability == .activeUnlocked,
              countdown == nil,
              let occurrence = nextScheduledBlock,
              let date = countdownStart(for: occurrence)
        else {
            return false
        }
        return date > now
    }

    var nextHeadsUpAt: Date? {
        guard isTransitionLab, let occurrence = nextScheduledBlock else { return nil }
        let previousEnd = orderedOccurrences.last(where: {
            $0.dateKey == occurrence.dateKey && $0.startsAt < occurrence.startsAt
        })?.endsAt
        let date = max(
            occurrence.startsAt.addingTimeInterval(-5 * 60),
            previousEnd ?? .distantPast
        )
        return date < occurrence.startsAt ? date : nil
    }

    var headsUpIsVisible: Bool {
        guard let date = nextHeadsUpAt,
              let occurrence = nextScheduledBlock else { return false }
        return now >= date && now < occurrence.startsAt
    }

    var canAdvanceToNextHeadsUp: Bool {
        guard isTransitionLab, let date = nextHeadsUpAt else { return false }
        return date > now
    }

    var currentPending: M3PendingPayload? {
        guard isTransitionLab else { return nil }
        return try? M3PendingPayload.current(in: snapshot.actionEvents)
    }

    var pendingToken: M3AskFirstPendingToken? {
        guard let pending = currentPending,
              pending.status == .awaitingDecision else { return nil }
        return M3AskFirstPendingToken(pending)
    }

    var pendingActionWindowIsOpen: Bool {
        guard let pending = currentPending,
              pending.status == .awaitingDecision,
              let details = pending.askFirst else { return false }
        return details.occurrenceStartsAt <= now && now < details.occurrenceEndsAt
    }

    var pendingActionControlsVisible: Bool {
        guard pendingActionWindowIsOpen,
              currentPending?.askFirst?.promptState == .visible else { return false }
        return availability == .activeUnlocked
    }

    var pendingStartRequiresClockAdvance: Bool {
        guard pendingActionControlsVisible, let currentActual else { return false }
        return now <= currentActual.startedAt
    }

    var canStartPendingAction: Bool {
        pendingActionControlsVisible && !pendingStartRequiresClockAdvance
    }

    var askFirstOutcomes: [M3AskFirstOutcomeEvent] {
        (try? M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).map(\.1)) ?? []
    }

    var strategyIsLocked: Bool {
        if isTransitionLab {
            let firstStart = orderedOccurrences.first?.startsAt ?? .distantPast
            return !snapshot.actualIntervals.isEmpty
                || currentPending != nil
                || !askFirstOutcomes.isEmpty
                || now >= firstStart
        }
        return autoStartEnabled
            || !snapshot.actualIntervals.isEmpty
            || now >= M3AutoStartLabScenario.initialTime.addingTimeInterval(5)
    }

    var canSimulateAway: Bool {
        availability == .activeUnlocked && currentActual != nil
    }

    var canReturnFromAway: Bool { availability == .away }

    var canMarkUnavailable: Bool {
        availability == .activeUnlocked
            && (currentActual?.kind == .focus || currentActual?.kind == .rest || currentActual?.kind == .idle)
    }

    var startedConfirmation: String? {
        guard let occurrenceID = lastStartedOccurrenceID,
              let startedAt = lastStartedAt,
              now >= startedAt,
              now.timeIntervalSince(startedAt) < 3,
              let occurrence = snapshot.plannedOccurrences.first(where: {
                  $0.occurrenceID == occurrenceID
              })
        else {
            return nil
        }
        return "\(occurrence.kind.rawValue.capitalized) started · \(title(for: occurrence))"
    }

    var sameTypeConfirmation: String? {
        guard let message = sameTypeConfirmationMessage,
              let at = sameTypeConfirmationAt,
              now >= at,
              now.timeIntervalSince(at) < 3 else { return nil }
        return message
    }

    var executionHistory: [M3ActualInterval] {
        snapshot.actualIntervals.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.executionID.uuidString < $1.executionID.uuidString
        }
    }

    func setAutoStartEnabled(_ enabled: Bool) {
        guard !isClosed, !isTransitionLab, !strategyIsLocked else { return }
        autoStartEnabled = enabled
        errorMessage = nil
        refreshScheduledBoundary()
    }

    func setTransitionStrategy(_ strategy: M3TransitionLabStrategy) {
        guard !isClosed, isTransitionLab, !strategyIsLocked else { return }
        transitionStrategy = strategy
        errorMessage = nil
        refreshScheduledBoundary()
    }

    func setAskFirstTopology(_ topology: M3AskFirstTopology) {
        guard !isClosed, isTransitionLab, !strategyIsLocked else { return }
        askFirstTopology = topology
        errorMessage = nil
    }

    func stepClock(seconds: TimeInterval) throws {
        guard !isClosed,
              seconds.isFinite, seconds > 0
        else {
            return
        }
        let startingAt = now
        let target = startingAt.addingTimeInterval(seconds)
        var processed = 0
        while let deadline = labScheduler.scheduledAt,
              deadline > now,
              deadline <= target,
              processed < 32 {
            clock.jump(to: deadline)
            guard labScheduler.fireIfDue(at: deadline) else { break }
            processed += 1
        }
        clock.jump(to: target)
        refreshScheduledBoundary()
    }

    func advanceToNextBoundary() throws {
        guard let boundary = scheduledBoundary, boundary.date > now else { return }
        try stepClock(seconds: boundary.date.timeIntervalSince(now))
    }

    func advanceToNextCountdown() throws {
        guard canAdvanceToNextCountdown,
              let occurrence = nextScheduledBlock,
              let date = countdownStart(for: occurrence), date > now
        else {
            return
        }
        try stepClock(seconds: date.timeIntervalSince(now))
    }

    func advanceToNextHeadsUp() throws {
        guard canAdvanceToNextHeadsUp,
              let date = nextHeadsUpAt, date > now else { return }
        try stepClock(seconds: date.timeIntervalSince(now))
    }

    func jumpClock(to date: Date) throws {
        guard !isClosed, date.timeIntervalSinceReferenceDate.isFinite else { return }
        labScheduler.cancel()
        scheduledToken = nil
        scheduledBoundary = nil
        clock.jump(to: date)
        if !isTransitionLab {
            try initializeIdleAfterMissedOccurrenceIfNeeded()
        }
        refreshScheduledBoundary()
    }

    func startPending(_ token: M3AskFirstPendingToken) throws {
        guard canStartPendingAction else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        try applyPendingAction(token) { service, pending, reading in
            try service.startPending(expected: pending, at: reading)
        }
    }

    func skipPending(_ token: M3AskFirstPendingToken) throws {
        try applyPendingAction(token) { service, pending, reading in
            try service.skipPending(expected: pending, at: reading)
        }
    }

    func hidePending(_ token: M3AskFirstPendingToken) throws {
        try applyPendingAction(token) { service, pending, reading in
            try service.hidePending(expected: pending, at: reading)
        }
    }

    func simulateAway(isActive: Bool) throws {
        guard !isClosed else { return }
        let reason = M3AwayReason.locked
        let change: SystemAwayBoundary.Change = isActive
            ? .reasonsChanged(added: [reason], removed: [])
            : .reasonsChanged(added: [], removed: [reason])
        let boundary = awayCoordinator.makeLabBoundary(
            change: change,
            reading: clock.read()
        )
        _ = try awayCoordinator.receive(boundary)
        try refreshSnapshot()
        refreshScheduledBoundary()
    }

    func markUnavailable() throws {
        guard !isClosed, canMarkUnavailable else { return }
        let action = try runtimeActionService.prepare(
            .recordLifecycle(target: .unavailable),
            operationID: UUID(),
            at: now,
            executionID: UUID()
        )
        _ = try awayCoordinator.applyRuntimeAction(action)
        try refreshSnapshot()
        refreshScheduledBoundary()
    }

    func replayLastAutoStartTransition() throws {
        guard let action = cachedActions.values
            .filter({ $0.request?.contextKind == .syncTrackedState })
            .max(by: { $0.transition.at < $1.transition.at })
        else {
            return
        }
        _ = try awayCoordinator.applyRuntimeAction(action)
        try refreshSnapshot()
    }

    func fireStaleDeadline(token: UUID) {
        labScheduler.fireStale(token: token)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        deadlineScheduler.cancel()
        scheduledBoundary = nil
        scheduledToken = nil
        removeOwnedStore?()
    }

    private var orderedOccurrences: [M3PlannedOccurrence] {
        snapshot.plannedOccurrences.sorted {
            if $0.dateKey != $1.dateKey { return $0.dateKey < $1.dateKey }
            if $0.startsAt != $1.startsAt { return $0.startsAt < $1.startsAt }
            return $0.occurrenceID.uuidString < $1.occurrenceID.uuidString
        }
    }

    func title(for occurrence: M3PlannedOccurrence) -> String {
        guard let document = snapshot.planDocuments.first(where: {
                  $0.dateKey == occurrence.dateKey
              }),
              let plan = try? JSONDecoder().decode(SelectedDayPlan.self, from: document.payload),
              let block = plan.blocks.first(where: { $0.id == occurrence.occurrenceID })
        else {
            return occurrence.kind.rawValue.capitalized
        }
        return block.note.isEmpty ? occurrence.kind.rawValue.capitalized : block.note
    }

    private func countdownStart(for occurrence: M3PlannedOccurrence) -> Date? {
        let previousEnd = orderedOccurrences.last(where: {
            $0.dateKey == occurrence.dateKey && $0.startsAt < occurrence.startsAt
        })?.endsAt
        let date = max(occurrence.startsAt.addingTimeInterval(-5), previousEnd ?? .distantPast)
        return date < occurrence.startsAt ? date : nil
    }

    private func applyPendingAction(
        _ token: M3AskFirstPendingToken,
        _ action: (M3AskFirstRuntimeService, M3AskFirstPendingToken, ClockReading) throws -> M3AskFirstStep
    ) throws {
        guard !isClosed, isTransitionLab, availability == .activeUnlocked else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        _ = try action(
            M3AskFirstRuntimeService(repository: repository, admission: fixture.admission),
            token,
            clock.read()
        )
        try refreshSnapshot()
        refreshScheduledBoundary()
    }

    private func refreshScheduledBoundary() {
        deadlineScheduler.cancel()
        scheduledToken = nil
        scheduledBoundary = nil
        guard !isClosed, shouldProcessBoundaries, availability == .activeUnlocked,
              let boundary = nextBoundary(), boundary.date > now
        else {
            return
        }

        let token = UUID()
        scheduledBoundary = boundary
        scheduledToken = token
        deadlineScheduler.schedule(at: boundary.date, token: token) { [weak self] firedToken in
            self?.deadlineDidFire(token: firedToken, expected: boundary)
        }
    }

    private func nextBoundary() -> ScheduledBoundary? {
        if isTransitionLab {
            return nextTransitionBoundary()
        }

        let open = currentActual
        if let open {
            guard open.kind == .focus || open.kind == .rest || open.kind == .idle else {
                return nil
            }
            if open.kind == .idle {
                let dateKey = open.workdaySnapshot?.localDayKey ?? M3AutoStartLabScenario.dateKey
                guard dateKey == M3AutoStartLabScenario.dateKey,
                      let next = orderedOccurrences.first(where: {
                          $0.dateKey == dateKey && $0.startsAt > now
                      }) else { return nil }
                return .start(next)
            }
            guard let occurrenceID = open.plannedOccurrenceID,
                  let occurrence = orderedOccurrences.first(where: {
                      $0.occurrenceID == occurrenceID
                  }),
                  now < occurrence.endsAt
            else {
                return nil
            }
            if let next = firstOccurrence(after: occurrence), next.startsAt == occurrence.endsAt {
                return .start(next)
            }
            return .endToIdle(occurrence)
        }

        guard snapshot.actualIntervals.isEmpty,
              let first = orderedOccurrences.first,
              now < first.startsAt
        else {
            return nil
        }
        return .start(first)
    }

    private func nextTransitionBoundary() -> ScheduledBoundary? {
        guard availability == .activeUnlocked else { return nil }
        if snapshot.actualIntervals.isEmpty {
            guard let first = orderedOccurrences.first, first.startsAt > now else { return nil }
            return .transition(first.startsAt)
        }
        let next = (orderedOccurrences.flatMap { [$0.startsAt, $0.endsAt] } + [
            M3TransitionLabScenario.workdayEnd,
        ])
            .filter { $0 > now }
            .min()
        return next.map(ScheduledBoundary.transition)
    }

    private func initializeIdleAfterMissedOccurrenceIfNeeded() throws {
        guard autoStartEnabled,
              availability == .activeUnlocked,
              snapshot.actualIntervals.isEmpty,
              let first = orderedOccurrences.first,
              first.endsAt <= now,
              orderedOccurrences.contains(where: {
                  $0.dateKey == first.dateKey && $0.startsAt > now
              })
        else {
            return
        }

        let key = BoundaryKey.initializeIdle(now)
        let action: M3RuntimeAction
        if let cached = cachedActions[key] {
            action = cached
        } else {
            let permit = try M3RuntimeLabIdleInitializationPermit.issueForA09(
                snapshot: snapshot,
                at: now
            )
            action = try runtimeActionService.prepareLabIdleInitialization(
                permit: permit,
                operationID: UUID(),
                at: now,
                executionID: UUID()
            )
            cachedActions[key] = action
        }
        _ = try awayCoordinator.applyRuntimeAction(action)
        try refreshSnapshot()
    }

    private func firstOccurrence(after occurrence: M3PlannedOccurrence) -> M3PlannedOccurrence? {
        orderedOccurrences.first(where: {
            $0.dateKey == occurrence.dateKey && $0.startsAt >= occurrence.endsAt
        })
    }

    private func deadlineDidFire(token: UUID, expected boundary: ScheduledBoundary) {
        guard !isClosed,
              scheduledToken == token,
              scheduledBoundary == boundary
        else {
            return
        }
        scheduledToken = nil
        scheduledBoundary = nil

        guard clock.read().wallTime == boundary.date,
              shouldProcessBoundaries,
              availability == .activeUnlocked
        else {
            refreshScheduledBoundary()
            return
        }

        do {
            switch boundary {
            case let .start(occurrence):
                try start(occurrence, at: boundary.date)
            case let .endToIdle(occurrence):
                try endAtBlockBoundary(occurrence, at: boundary.date)
            case let .transition(date):
                try transitionDidReach(date)
            }
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
        refreshScheduledBoundary()
    }

    private func transitionDidReach(_ date: Date) throws {
        guard isTransitionLab else { return }
        switch transitionStrategy {
        case .askFirst:
            let step = try M3AskFirstRuntimeService(
                repository: repository,
                admission: fixture.admission
            ).advance(
                at: clock.read(),
                topology: askFirstTopology,
                retryDelay: .off
            )
            if case .lightConfirmation = step,
               let occurrence = orderedOccurrences.first(where: { $0.startsAt == date }) {
                sameTypeConfirmationMessage = "Same-type transition confirmed · \(title(for: occurrence))"
                sameTypeConfirmationAt = date
            } else {
                sameTypeConfirmationMessage = nil
                sameTypeConfirmationAt = nil
            }
            try refreshSnapshot()
        case .autoStart:
            if date == M3TransitionLabScenario.workdayEnd {
                try leaveTracking(at: date)
            } else if let occurrence = orderedOccurrences.first(where: { $0.startsAt == date }) {
                try start(occurrence, at: date)
            } else if let occurrence = orderedOccurrences.first(where: { $0.endsAt == date }) {
                if let next = firstOccurrence(after: occurrence), next.startsAt == date {
                    try start(next, at: date)
                } else {
                    try endAtBlockBoundary(occurrence, at: date)
                }
            }
        }
    }

    private func start(_ occurrence: M3PlannedOccurrence, at date: Date) throws {
        guard date == occurrence.startsAt,
              date < occurrence.endsAt,
              availability == .activeUnlocked
        else {
            return
        }
        let key = BoundaryKey.start(occurrence.occurrenceID)
        let action: M3RuntimeAction
        if let cached = cachedActions[key] {
            action = cached
        } else {
            let target: M3RuntimeTrackedTarget = occurrence.kind == .focus ? .focus : .rest
            action = try runtimeActionService.prepare(
                .syncTrackedState(target: target, plannedOccurrenceID: occurrence.occurrenceID),
                operationID: UUID(),
                at: date,
                executionID: UUID()
            )
            cachedActions[key] = action
        }
        _ = try awayCoordinator.applyRuntimeAction(action)
        try refreshSnapshot()
        lastStartedOccurrenceID = occurrence.occurrenceID
        lastStartedAt = date
    }

    private func endAtBlockBoundary(_ occurrence: M3PlannedOccurrence, at date: Date) throws {
        guard date == occurrence.endsAt,
              currentActual?.plannedOccurrenceID == occurrence.occurrenceID,
              availability == .activeUnlocked
        else {
            return
        }
        let key = BoundaryKey.endToIdle(occurrence.occurrenceID)
        let action: M3RuntimeAction
        if let cached = cachedActions[key] {
            action = cached
        } else {
            action = try runtimeActionService.prepare(
                .syncTrackedState(target: .idle, plannedOccurrenceID: nil),
                operationID: UUID(),
                at: date,
                executionID: UUID()
            )
            cachedActions[key] = action
        }
        _ = try awayCoordinator.applyRuntimeAction(action)
        try refreshSnapshot()
    }

    private func leaveTracking(at date: Date) throws {
        guard availability == .activeUnlocked else { return }
        let key = BoundaryKey.trackingEnd(date)
        let action: M3RuntimeAction
        if let cached = cachedActions[key] {
            action = cached
        } else {
            action = try runtimeActionService.prepare(
                .leaveTracking,
                operationID: UUID(),
                at: date
            )
            cachedActions[key] = action
        }
        _ = try awayCoordinator.applyRuntimeAction(action)
        try refreshSnapshot()
    }

    private func refreshSnapshot() throws {
        snapshot = try repository.loadSnapshot()
    }
}

@MainActor
private final class M3AutoStartLabClockSource {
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
