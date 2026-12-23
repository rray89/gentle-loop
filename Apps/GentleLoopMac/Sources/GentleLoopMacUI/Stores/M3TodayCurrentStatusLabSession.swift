#if DEBUG
import Foundation
import Observation
import GentleLoopCore

@MainActor @Observable
final class M3TodayCurrentStatusLabSession {
    enum Example: String, CaseIterable, Identifiable {
        case focusPendingRest = "Focus + Pending Rest · A08"
        case idlePendingFocus = "Idle + Pending Focus · A08"
        case idlePendingRest = "Idle + Pending Rest · symmetric A08"
        case focus = "Ordinary Focus · A11"
        case rest = "Ordinary Rest · A08 Start"
        case idle = "Ordinary Idle · A11"
        case temporaryFocus = "Temporary Focus · A11"
        case temporaryRest = "Temporary Rest · A11"
        case restModes = "Rest presentation modes · A12"
        case recoveryReady = "Before recovery · A17"
        case recoveredRest = "Recovered Rest · clean exit · A17"
        case recoveredUnknown = "Recovered Rest · Unknown history · A17"
        case beforeSchedule = "Before today's schedule"
        case afterSchedule = "Settled tracking end · A08"
        case unavailable = "Synthetic Unavailable · read-only"
        case unknown = "Synthetic Unknown · read-only"
        case nonWorkday = "No workday · read-only"
        var id: String { rawValue }
        var isRecovery: Bool { [.recoveryReady, .recoveredRest, .recoveredUnknown].contains(self) }
        var isReadOnly: Bool { isRecovery || [.unavailable, .unknown, .nonWorkday].contains(self) }
    }

    enum Failure: Error, Equatable {
        case closed, busy, stalePresentation, unsupportedAction, invalidClock
    }

    let example: Example
    let storePath: String
    private(set) var snapshot: M3DataSnapshot
    private(set) var now: Date
    private(set) var status: M3TodayCurrentStatus?
    private(set) var errorMessage: String?
    private(set) var isBusy = false
    private(set) var isClosed = false
    private(set) var snapshotReadCount = 0
    private(set) var projectionCount = 0
    private(set) var recoveryReceipt: A17LifecycleRecoveryReceipt?

    @ObservationIgnored private var repository: CoreDataM3DataRepository?
    @ObservationIgnored private var restAdapter: M3RestPresentationLabSession?
    @ObservationIgnored private var away: M3AwayCoordinator?
    @ObservationIgnored private let scopeID = UUID()
    @ObservationIgnored private var presentationID = UUID()
    @ObservationIgnored private var failed = false
    @ObservationIgnored private var recoveredRestMode: M3TodayCurrentRestMode?

    private init(example: Example, storePath: String, snapshot: M3DataSnapshot,
                 now: Date, repository: CoreDataM3DataRepository? = nil,
                 restAdapter: M3RestPresentationLabSession? = nil) {
        self.example = example
        self.storePath = storePath
        self.snapshot = snapshot
        self.now = now
        self.repository = repository
        self.restAdapter = restAdapter
    }

    static func openIsolated(_ example: Example = .focusPendingRest) throws -> Self {
        if example == .restModes {
            let adapter = try M3RestPresentationLabSession.open(.scheduledRest)
            let session = Self(example: example, storePath: adapter.storePath,
                snapshot: adapter.actionSession.snapshot, now: adapter.actionSession.now,
                restAdapter: adapter)
            do { try session.refresh(); return session }
            catch { session.close(); throw error }
        }
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a20-" + UUID().uuidString,
                       isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appending(path: "a20-current.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: url)
        do {
            let seed: M3DataSnapshot
            if example.isRecovery { seed = try M3TodayCurrentStatusLabScenario.recoverySeed() }
            else if example == .unknown || example == .unavailable {
                seed = try M3TodayCurrentStatusLabScenario.syntheticOpen(example == .unknown ? .unknown : .unavailable)
            } else if example == .nonWorkday {
                seed = .init(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: [])
            } else { seed = try M3AskFirstLabScenario.make(identity: UUID()) }
            try repository.install(seed)
            let session = Self(example: example, storePath: url.path, snapshot: seed,
                now: example.isRecovery ? A17LifecycleRecoveryLabScenario.initialTime : M3AskFirstLabScenario.start,
                repository: repository)
            try session.prepareExample()
            try session.refresh()
            return session
        } catch {
            try? repository.shutdown()
            throw error
        }
    }

    var isAway: Bool { away?.activeReasons.isEmpty == false }
    var supportsClockControls: Bool { !isClosed && !example.isReadOnly }
    var supportsAway: Bool { !isClosed && restAdapter == nil && !example.isReadOnly }
    var currentActual: M3ActualInterval? { snapshot.actualIntervals.first { $0.endedAt == nil } }

    /// The production action carries the exact token and label that was rendered.
    /// All routes share this gate, including Escape and repeated activation.
    func perform(_ action: M3TodayCurrentAction) throws {
        try event {
            guard !failed, let status, action.token == status.token,
                  status.presentation(at: now).actions.contains(action) else {
                throw Failure.stalePresentation
            }
            let recorded: M3DataSnapshot
            if let repository { recorded = try repository.loadSnapshot() }
            else {
                let reader = try CoreDataM3DataRepository.open(storeURL: URL(fileURLWithPath: storePath))
                defer { try? reader.shutdown() }
                recorded = try reader.loadSnapshot()
            }
            snapshotReadCount += 1
            guard recorded == snapshot else { throw Failure.stalePresentation }
            if let adapter = restAdapter {
                switch action.intent {
                case .onScreenRest: adapter.showOnScreenRest()
                case .offScreenRest: adapter.showBreakScreen()
                case .focusNow: try adapter.actionSession.startFocusNow()
                case .restNow:
                    try adapter.actionSession.startRestNow()
                    adapter.showBreakScreen()
                case .endTemporary: try adapter.actionSession.endTemporary()
                case .startPending, .skipPending, .hidePending: throw Failure.unsupportedAction
                }
                now = adapter.actionSession.now
                return
            }
            guard !example.isReadOnly, let repository, !isAway else {
                throw Failure.unsupportedAction
            }
            let latest = recorded
            let pending = try M3PendingPayload.current(in: latest.actionEvents)
            switch action.intent {
            case .startPending, .skipPending, .hidePending:
                guard let pending, pending.status == .awaitingDecision,
                      action.token.pending == .init(generationID: pending.generationID,
                        occurrenceID: pending.occurrenceID, revision: pending.revision) else {
                    throw Failure.stalePresentation
                }
                let service = M3AskFirstRuntimeService(repository: repository)
                let token = M3AskFirstPendingToken(pending)
                switch action.intent {
                case .startPending:
                    _ = try service.startPending(expected: token, at: reading())
                    recoveredRestMode = nil
                case .skipPending: _ = try service.skipPending(expected: token, at: reading())
                case .hidePending: _ = try service.hidePending(expected: token, at: reading())
                default: break
                }
            case .focusNow, .restNow, .endTemporary:
                // A11 does not atomically settle A08 Pending. Never combine two
                // transactions or offer generic overrides while Pending owns it.
                guard pending?.status != .awaitingDecision,
                      latest.runtime?.activeExecutionID == action.token.executionID else {
                    throw Failure.stalePresentation
                }
                let request: M3RuntimeRequest
                if action.intent == .endTemporary { request = .endTemporary }
                else {
                    let target: M3RuntimeManualTarget = action.intent == .focusNow ? .focus : .rest
                    request = manualRequest(target, in: latest)
                }
                let service = actions(repository)
                let command = try service.prepare(request, operationID: UUID(), at: now)
                _ = try away?.applyRuntimeAction(command) ?? service.apply(command)
                recoveredRestMode = nil
            case .onScreenRest, .offScreenRest:
                throw Failure.unsupportedAction
            }
        }
    }

    /// An explicit Lab data event. The production view's time sampling never
    /// calls this method, a repository, or a policy service.
    func advance(seconds: TimeInterval) throws { try advance(to: now.addingTimeInterval(seconds)) }

    func advance(to date: Date) throws {
        try event {
            guard supportsClockControls, date.timeIntervalSinceReferenceDate.isFinite, date > now else {
                throw Failure.invalidClock
            }
            if let adapter = restAdapter {
                let prior = adapter.currentExecutionID
                try adapter.actionSession.stepClock(seconds: date.timeIntervalSince(now))
                now = adapter.actionSession.now
                if adapter.currentExecutionID != prior { adapter.showBreakScreen() }
                return
            }
            now = date
            guard let repository else { throw Failure.closed }
            if isAway { _ = try away?.advanceWorkday(to: reading()) }
            else {
                _ = try M3AskFirstRuntimeService(repository: repository).advance(
                    at: reading(), topology: topology, retryDelay: .fiveMinutes)
            }
        }
    }

    func enterAway() throws {
        try changeAway(entering: true)
    }

    func returnFromAway() throws {
        try changeAway(entering: false)
    }

    private func changeAway(entering: Bool) throws {
        try event {
            guard supportsAway, let away, entering != isAway else { throw Failure.unsupportedAction }
            let boundary = away.makeLabBoundary(change: .reasonsChanged(
                added: entering ? [.locked] : [], removed: entering ? [] : [.locked]), reading: reading())
            _ = try away.receive(boundary)
            recoveredRestMode = entering ? nil : .onScreen
        }
    }

    /// Same-store A17 recovery, with the command frozen before detach.
    func reopenAndRecover(at date: Date, cleanExit: Bool) throws {
        try event {
            guard example.isRecovery, recoveryReceipt == nil, let repository,
                  date > now, date.timeIntervalSinceReferenceDate.isFinite else {
                throw Failure.unsupportedAction
            }
            if cleanExit {
                let cleanAt = now.addingTimeInterval(20 * 60)
                guard cleanAt < date else { throw Failure.invalidClock }
                _ = try repository.recordEvidence(A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                    from: repository.loadSnapshot(), at: cleanAt, state: .cleanExit))
            }
            let command = try A17LifecycleRecoveryLabScenario.makeRecoveryCommand(
                from: repository.loadSnapshot(), now: date)
            now = date
            try repository.shutdown()
            self.repository = nil
            guard FileManager.default.fileExists(atPath: storePath) else { throw Failure.closed }
            let reopened = try CoreDataM3DataRepository.open(storeURL: URL(fileURLWithPath: storePath))
            self.repository = reopened
            recoveryReceipt = try reopened.applyRecovery(command)
            recoveredRestMode = .onScreen
        }
    }

    /// Failure injection belongs only to the private A20 fixture store.
    func failNextPendingCommitForTesting() throws {
        guard !isClosed, let repository else { throw Failure.closed }
        repository.failNextAskFirstTransitionForTesting()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        presentationID = UUID()
        failed = true
        status = nil
        try? project()
        away = nil
        restAdapter?.close()
        restAdapter = nil
        do { try repository?.shutdown() }
        catch { errorMessage = "The private A20 store could not detach: \(error)" }
        repository = nil
    }

    private var topology: M3AskFirstTopology { example == .idlePendingRest ? .symmetric : .asymmetric }

    private func actions(_ repository: CoreDataM3DataRepository) -> M3RuntimeActionService {
        M3RuntimeActionService(repository: repository, admission: M3RuntimeActionService.a08Admission)
    }

    private func reading() -> ClockReading {
        .init(wallTime: now, continuousTime: .init(scopeID: scopeID,
            seconds: max(0, now.timeIntervalSince(M3AskFirstLabScenario.start))))
    }

    private func prepareExample() throws {
        guard let repository else { throw Failure.closed }
        if example.isRecovery {
            _ = try repository.recordEvidence(A17LifecycleRecoveryLabScenario.makeEvidenceCommand(
                from: repository.loadSnapshot(), at: now, state: .running))
            if example != .recoveryReady {
                try reopenAndRecover(at: M3AskFirstLabScenario.start.addingTimeInterval(65 * 60),
                                     cleanExit: example == .recoveredRest)
            }
            return
        }
        let service = M3AskFirstRuntimeService(repository: repository)
        let start = M3AskFirstLabScenario.start
        if example == .nonWorkday {
            now = start.addingTimeInterval(-21 * 3600)
            return
        }
        if example == .unknown || example == .unavailable {
            now = start.addingTimeInterval(60)
            return
        }
        if example == .beforeSchedule { now = start.addingTimeInterval(-60); try makeAway(); return }
        _ = try service.advance(at: reading(), topology: topology, retryDelay: .fiveMinutes)
        now = start.addingTimeInterval(1)
        if example == .idlePendingFocus { try makeAway(); return }
        let first = try requirePending(repository)
        if example == .idle {
            _ = try service.skipPending(expected: .init(first), at: reading())
            now = start.addingTimeInterval(2)
            try makeAway()
            return
        }
        _ = try service.startPending(expected: .init(first), at: reading())
        now = start.addingTimeInterval(2)
        switch example {
        case .focus: break
        case .temporaryRest:
            let command = try actions(repository).prepare(
                manualRequest(.rest, in: repository.loadSnapshot()), operationID: UUID(), at: now)
            _ = try actions(repository).apply(command)
            now = now.addingTimeInterval(1)
        case .temporaryFocus:
            // A real A08 Skip at each Rest and explicit advance into the gap
            // produce Idle before the A11 unbound Focus action.
            for minute in [20, 30] {
                now = start.addingTimeInterval(Double(minute) * 60)
                _ = try service.advance(at: reading(), topology: topology, retryDelay: .fiveMinutes)
                if let pending = try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents),
                   pending.status == .awaitingDecision {
                    _ = try service.skipPending(expected: .init(pending), at: reading())
                }
            }
            now = start.addingTimeInterval(45 * 60)
            _ = try service.advance(at: reading(), topology: topology, retryDelay: .fiveMinutes)
            now = now.addingTimeInterval(1)
            let command = try actions(repository).prepare(
                manualRequest(.focus, in: repository.loadSnapshot()), operationID: UUID(), at: now)
            _ = try actions(repository).apply(command)
            now = now.addingTimeInterval(1)
        case .focusPendingRest, .idlePendingRest, .rest, .afterSchedule:
            now = start.addingTimeInterval(20 * 60)
            _ = try service.advance(at: reading(), topology: topology, retryDelay: .fiveMinutes)
            now = now.addingTimeInterval(1)
            if example == .rest {
                _ = try service.startPending(expected: .init(requirePending(repository)), at: reading())
                now = now.addingTimeInterval(1)
            } else if example == .afterSchedule {
                now = M3AskFirstLabScenario.workdayEnd.addingTimeInterval(1)
                _ = try service.advance(at: reading(), topology: topology, retryDelay: .fiveMinutes)
            }
        case .idle, .idlePendingFocus, .restModes, .recoveryReady, .recoveredRest, .recoveredUnknown,
             .beforeSchedule, .unavailable, .unknown, .nonWorkday: break
        }
        try makeAway()
    }

    private func makeAway() throws {
        guard let repository else { throw Failure.closed }
        let runtime = actions(repository)
        away = try M3AwayCoordinator(repository: repository,
            planSelector: ConfigurationM3AwayPlanSelector(repository: repository,
                fallbackTimeZone: M3AskFirstLabScenario.timeZone),
            readClock: { [weak self] in self?.reading() ?? .init(wallTime: .distantPast,
                continuousTime: .init(scopeID: UUID(), seconds: 0)) },
            applyRuntime: { try runtime.apply($0) })
    }

    private func manualRequest(_ target: M3RuntimeManualTarget, in snapshot: M3DataSnapshot) -> M3RuntimeRequest {
        let kind: M3PlanKind = target == .focus ? .focus : .rest
        let id = snapshot.plannedOccurrences.first {
            $0.kind == kind && M3RuntimeTransitionContext.occurrenceIsEligible(
                $0, at: now, allowingEarlyManualBinding: true)
        }?.occurrenceID
        return .manualSwitch(target: target, plannedOccurrenceID: id)
    }

    private func requirePending(_ repository: CoreDataM3DataRepository) throws -> M3PendingPayload {
        guard let pending = try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents),
              pending.status == .awaitingDecision else { throw Failure.unsupportedAction }
        return pending
    }

    private func event(_ body: () throws -> Void) throws {
        guard !isClosed else { throw Failure.closed }
        guard !isBusy else { throw Failure.busy }
        isBusy = true
        defer { isBusy = false }
        do {
            try body()
            failed = false
            errorMessage = nil
            try refresh()
        } catch {
            failed = true
            errorMessage = "A20 operation failed; recorded facts were reloaded and actions are disabled. \(error)"
            presentationID = UUID()
            do { try reloadSnapshot(); try project() }
            catch { status = nil }
            throw error
        }
    }

    private func refresh() throws {
        presentationID = UUID()
        try reloadSnapshot()
        try project()
    }

    private func reloadSnapshot() throws {
        snapshotReadCount += 1
        if let repository { snapshot = try repository.loadSnapshot() }
        else if let adapter = restAdapter {
            if failed {
                // The A12 owner has no public failure-reload API. Read only its
                // own private store through a separate handle, then fail closed.
                let reader = try CoreDataM3DataRepository.open(storeURL: URL(fileURLWithPath: adapter.storePath))
                defer { try? reader.shutdown() }
                snapshot = try reader.loadSnapshot()
            } else { snapshot = adapter.actionSession.snapshot }
        } else { throw Failure.closed }
    }

    private func project() throws {
        let day = try example == .nonWorkday
            ? M3TodayTimelineDay(dateKey: "2026-09-13", timeZoneIdentifier: "GMT", workday: nil)
            : M3TodayCurrentStatusLabScenario.day(in: snapshot)
        let current = currentActual
        let restMode: M3TodayCurrentRestMode? = current?.kind == .rest
            ? restAdapter.map { $0.mode == .offScreen ? .offScreen : .onScreen }
                ?? recoveredRestMode ?? .offScreen
            : nil
        projectionCount += 1
        status = try M3TodayCurrentStatusProjector.project(snapshot: snapshot, day: day,
            observedAt: now, presentationID: presentationID,
            deadline: try deadline(in: snapshot), restMode: restMode,
            canCommit: !isClosed && !failed && !example.isReadOnly && !isAway,
            allowsRestModeChange: restAdapter != nil && !isClosed)
    }

    private func deadline(in snapshot: M3DataSnapshot) throws -> M3TodayCurrentDeadline? {
        guard let current = currentActual, [.focus, .rest].contains(current.kind),
              let workday = current.workdaySnapshot else { return nil }
        if let pending = try M3PendingPayload.current(in: snapshot.actionEvents),
           pending.status == .awaitingDecision,
           pending.askFirst?.continuingFocusExecutionID == current.executionID { return nil }
        if current.kind == .rest {
            let end: Date?
            if let adapter = restAdapter {
                end = adapter.actionSession.extensionDeadline
            } else if example.isRecovery {
                // A17's current-time recovered target is bound to this recorded
                // occurrence; recovery never restores a prior Rest extension.
                end = snapshot.plannedOccurrences.first {
                    $0.occurrenceID == current.plannedOccurrenceID
                }?.endsAt
            } else if let repository {
                end = try actions(repository).restExtensionDeadline(at: now)
            } else { end = nil }
            return end.map { .init(executionID: current.executionID, endsAt: $0) }
        }
        let boundEnd = snapshot.plannedOccurrences.first { $0.occurrenceID == current.plannedOccurrenceID }?.endsAt
        if let boundEnd {
            return boundEnd > now ? .init(executionID: current.executionID, endsAt: boundEnd) : nil
        }
        let nextStart = snapshot.plannedOccurrences.filter { $0.startsAt > current.startedAt }.map(\.startsAt).min()
        return .init(executionID: current.executionID, endsAt: min(nextStart ?? workday.endsAt, workday.endsAt))
    }

    deinit { try? repository?.shutdown() }
}
#endif
