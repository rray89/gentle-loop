#if DEBUG
import Foundation
import Observation
import GentleLoopCore

/// The Lab is a serialized caller, never a second runtime authority. The
/// repository commits each prepared boundary before a new snapshot is published.
@MainActor @Observable
final class M3DayBoundaryLabSession {
    enum Failure: Error { case closed, invalidClock, staleAction, unsupported, pendingRetry, changedEvidence }

    let scenario: M3DayBoundaryLabScenario
    let authority: M3DayBoundaryLabAuthority
    private(set) var snapshot: M3DataSnapshot
    private(set) var now: Date
    private(set) var selectedDate: SelectedDayPlanDate
    private(set) var timeline: M3TodayTimelineProjection?
    private(set) var goals: M3TodayGoalsProjection?
    private(set) var currentStatus: M3TodayCurrentStatus?
    private(set) var message: String?
    private(set) var errorMessage: String?
    private(set) var isClosed = false
    private(set) var failedCommand: M3DayBoundaryCommand?
    private(set) var lastBoundaryCommand: M3DayBoundaryCommand?
    private(set) var lastBoundaryReceipt: M3DayBoundaryReceipt?
    private(set) var deadlineGeneration: UInt64 = 0
    private(set) var activeDeadlineToken: UUID?
    private(set) var oldDeadlineToken: UUID?
    private(set) var oldPendingToken: M3AskFirstPendingToken?
    private(set) var oldAction: M3TodayCurrentAction?
    private(set) var restPresentationExecutionID: UUID?
    private(set) var invalidatedRestExecutionID: UUID?

    @ObservationIgnored private let scheduler = TemporalLabManualDeadlineScheduler()
    @ObservationIgnored private let scopeID = UUID()
    @ObservationIgnored private var presentationID = UUID()
    @ObservationIgnored private var callbackFailure: Error?
    @ObservationIgnored private var away: M3AwayCoordinator?

    var storeURL: URL { authority.storeURL }
    var midnight: Date { authority.midnight }
    var nextEnd: Date { authority.newEnd! }
    var isAway: Bool { away?.activeReasons.isEmpty == false }
    var currentActual: M3ActualInterval? { snapshot.actualIntervals.first { $0.endedAt == nil } }
    var pending: M3PendingPayload? { try? M3PendingPayload.current(in: snapshot.actionEvents) }
    var waitingForRetry: Bool { failedCommand != nil }
    var selectedDayIsCurrent: Bool {
        WorkdayCalendar.date(at: now, in: authority.zone) == selectedDate
    }

    static func openIsolated(_ scenario: M3DayBoundaryLabScenario = .focusAsk) throws -> M3DayBoundaryLabSession {
        let authority = try M3DayBoundaryLabAuthority(kind: scenario.kind, policy: scenario.policy,
                                                    oldBlocks: scenario.oldBlocks)
        do {
            let session = try Self(scenario: scenario, authority: authority)
            try session.reconcile()
            switch scenario {
            case .focusPending:
                try session.advance(to: authority.start.addingTimeInterval(10 * 60))
            case .temporaryFocus:
                try session.advance(to: authority.start.addingTimeInterval(60))
                let action = try session.actions.prepare(.manualSwitch(target: .focus, plannedOccurrenceID: nil),
                                                         operationID: UUID(), at: session.now)
                _ = try session.actions.apply(action)
                try session.refresh()
            case .extendedRest:
                try session.advance(to: authority.start.addingTimeInterval(60))
                _ = try session.actions.extendRest(by: 5 * 60, operationID: UUID(), at: session.now)
                try session.refresh()
            case .away:
                try session.advance(to: authority.start.addingTimeInterval(60))
                try session.setAway(true)
            default: break
            }
            session.oldDeadlineToken = session.activeDeadlineToken
            if let pending = session.pending, pending.status == .awaitingDecision {
                session.oldPendingToken = .init(pending)
            }
            session.oldAction = session.currentStatus?.presentation(at: session.now).actions.first
            session.message = "Authored two independent days through production commands. The clock is paused."
            return session
        } catch {
            try? authority.close()
            throw error
        }
    }

    private init(scenario: M3DayBoundaryLabScenario, authority: M3DayBoundaryLabAuthority) throws {
        self.scenario = scenario
        self.authority = authority
        snapshot = try authority.repository.loadSnapshot()
        now = authority.start
        selectedDate = authority.day
    }

    func selectDay(_ date: SelectedDayPlanDate) throws {
        guard date == authority.day || date == authority.nextDay else { throw Failure.unsupported }
        selectedDate = date
        try project()
    }

    func advance(to date: Date) throws {
        guard !isClosed else { throw Failure.closed }
        guard !waitingForRetry else { throw Failure.pendingRetry }
        guard date.timeIntervalSinceReferenceDate.isFinite, date > now, date <= nextEnd else {
            throw Failure.invalidClock
        }
        now = date
        callbackFailure = nil
        if !scheduler.fireIfDue(at: now) { try reconcile() }
        if let callbackFailure { throw callbackFailure }
    }

    func advance(seconds: TimeInterval) throws { try advance(to: now.addingTimeInterval(seconds)) }

    /// The exact immutable batch survives before-commit failure and lost ACK.
    func retryBoundary() throws {
        guard !isClosed, let command = failedCommand else { throw Failure.unsupported }
        try commitBoundary(command)
    }

    func replayBoundary() throws {
        guard !isClosed, !waitingForRetry, let command = lastBoundaryCommand,
              let receipt = lastBoundaryReceipt else { throw Failure.unsupported }
        let before = try authority.repository.loadSnapshot()
        let replay = try M3DayBoundaryService(repository: authority.repository).apply(command)
        guard replay == receipt, try authority.repository.loadSnapshot() == before else { throw Failure.changedEvidence }
        message = "Verified replay: the receipt and complete persisted snapshot are unchanged."
    }

    func failNextBoundary(afterCommit: Bool = false) throws {
        guard !isClosed, !waitingForRetry, now < midnight else { throw Failure.unsupported }
        authority.repository.failNextDayBoundaryForTesting(afterCommit: afterCommit)
        message = afterCommit ? "Next boundary will commit and lose its acknowledgement. Retry will use the same batch."
            : "Next boundary will fail before commit. Retry will use the same batch."
    }

    /// This fires the captured scheduler closure, including its normal token /
    /// generation / Workday guards. It does not pretend to be a system callback.
    func fireOldDeadline() throws {
        guard !isClosed, !waitingForRetry, now >= midnight, let oldDeadlineToken else { throw Failure.unsupported }
        let before = try authority.repository.loadSnapshot()
        let generation = deadlineGeneration
        scheduler.fireStale(token: oldDeadlineToken)
        guard try authority.repository.loadSnapshot() == before, deadlineGeneration == generation else {
            throw Failure.changedEvidence
        }
        message = "Verified old deadline callback: its real token/generation guard ignored it."
    }

    func tryOldPendingStart() throws {
        guard !isClosed, !waitingForRetry, now >= midnight, let oldPendingToken else { throw Failure.unsupported }
        let before = try authority.repository.loadSnapshot()
        do {
            _ = try ask.startPending(expected: oldPendingToken, at: reading())
        } catch M3DataRepositoryError.staleAskFirstTransition {
            guard try authority.repository.loadSnapshot() == before else { throw Failure.changedEvidence }
            message = "Verified old Pending Start refusal: the new day's records are unchanged."
            return
        } catch M3RuntimeActionServiceError.invalidAction {
            // After the next tracking end there is no awaiting Pending at all.
            guard try authority.repository.loadSnapshot() == before else { throw Failure.changedEvidence }
            message = "Verified old Pending Start refusal: no current offer was revived."
            return
        }
        throw Failure.changedEvidence
    }

    func tryOldPresentedAction() throws {
        guard !isClosed, !waitingForRetry, now >= midnight, let oldAction else { throw Failure.unsupported }
        let before = try authority.repository.loadSnapshot()
        do { try perform(oldAction) }
        catch Failure.staleAction {
            guard try authority.repository.loadSnapshot() == before else { throw Failure.changedEvidence }
            message = "Verified old T1 action refusal: the presentation token was revoked."
            return
        }
        throw Failure.changedEvidence
    }

    func perform(_ action: M3TodayCurrentAction) throws {
        guard !isClosed, !waitingForRetry, !isAway, let currentStatus,
              action.token == currentStatus.token,
              currentStatus.presentation(at: now).actions.contains(action),
              try authority.repository.loadSnapshot() == snapshot else { throw Failure.staleAction }
        switch action.intent {
        case .startPending, .skipPending, .hidePending:
            guard let pending, pending.status == .awaitingDecision else { throw Failure.staleAction }
            let token = M3AskFirstPendingToken(pending)
            switch action.intent {
            case .startPending: _ = try ask.startPending(expected: token, at: reading())
            case .skipPending: _ = try ask.skipPending(expected: token, at: reading())
            case .hidePending: _ = try ask.hidePending(expected: token, at: reading())
            default: break
            }
        case .focusNow, .restNow, .endTemporary:
            guard pending?.status != .awaitingDecision else { throw Failure.staleAction }
            let request: M3RuntimeRequest = action.intent == .endTemporary ? .endTemporary
                : .manualSwitch(target: action.intent == .focusNow ? .focus : .rest, plannedOccurrenceID: nil)
            _ = try actions.apply(actions.prepare(request, operationID: UUID(), at: now))
        case .onScreenRest, .offScreenRest: throw Failure.unsupported
        }
        try refresh()
    }

    func returnFromAway() throws {
        guard !isClosed, !waitingForRetry, isAway else { throw Failure.unsupported }
        try setAway(false)
    }

    func close() {
        guard !isClosed else { return }
        invalidatePresentation()
        isClosed = true
        away = nil
        currentStatus = nil
        do { try authority.close() }
        catch { errorMessage = "The private store could not detach: \(error)" }
    }

    private var actions: M3RuntimeActionService {
        .init(repository: authority.repository, admission: M3DayBoundaryLabAuthority.admission)
    }
    private var ask: M3AskFirstRuntimeService {
        .init(repository: authority.repository, admission: M3DayBoundaryLabAuthority.admission)
    }
    private func reading() -> ClockReading {
        .init(wallTime: now, continuousTime: .init(scopeID: scopeID, seconds: now.timeIntervalSince(authority.start)))
    }

    private func reconcile() throws {
        do {
            if isAway {
                invalidatePresentation()
                _ = try away?.advanceWorkday(to: reading())
                try refresh()
                return
            }
            let service = M3DayBoundaryService(repository: authority.repository)
            if let command = try service.prepare(at: reading(), globalPolicy: scenario.policy,
                                                 topology: .asymmetric, retryDelay: .oneMinute) {
                try commitBoundary(command)
                return
            }
            // A11's effective deadline owns extended Rest within the old day.
            let extensionEnd = currentActual?.kind == .rest ? try actions.restExtensionDeadline(at: now) : nil
            let hasExtension = try currentActual.map {
                try M3RestExtensionLedger.progress(for: $0.executionID, in: snapshot.actionEvents) != nil
            } ?? false
            if !(hasExtension && extensionEnd.map { now < $0 } == true) {
                _ = try ask.advance(at: reading(), topology: .asymmetric, retryDelay: .oneMinute)
            }
            try refresh()
        } catch {
            invalidatePresentation()
            currentStatus = nil
            errorMessage = "Runtime operation did not complete: \(error)"
            throw error
        }
    }

    private func commitBoundary(_ command: M3DayBoundaryCommand) throws {
        // Old local metadata is revoked before even attempting the transaction,
        // and remains revoked when acknowledgement is uncertain.
        invalidatePresentation()
        currentStatus = nil
        failedCommand = command
        do {
            let receipt = try M3DayBoundaryService(repository: authority.repository).apply(command)
            lastBoundaryCommand = command
            lastBoundaryReceipt = receipt
            failedCommand = nil
            try refresh()
            message = "Boundary committed atomically. Execution and Pending identities below are persisted facts."
        } catch {
            errorMessage = "Boundary acknowledgement unavailable. Retry retained boundary before advancing: \(error)"
            throw error
        }
    }

    private func setAway(_ entering: Bool) throws {
        if away == nil {
            let actions = self.actions
            away = try M3AwayCoordinator(repository: authority.repository,
                planSelector: ConfigurationM3AwayPlanSelector(repository: authority.repository, fallbackTimeZone: authority.zone),
                readClock: { [unowned self] in self.reading() }, applyRuntime: { try actions.apply($0) })
        }
        guard let away else { throw Failure.unsupported }
        invalidatePresentation()
        _ = try away.receive(away.makeLabBoundary(change: .reasonsChanged(
            added: entering ? [.locked] : [], removed: entering ? [] : [.locked]), reading: reading()))
        try refresh()
    }

    private func invalidatePresentation() {
        scheduler.cancel()
        activeDeadlineToken = nil
        deadlineGeneration += 1
        presentationID = UUID()
        if let restPresentationExecutionID { invalidatedRestExecutionID = restPresentationExecutionID }
        restPresentationExecutionID = nil
    }

    private func refresh() throws {
        let latest = try authority.repository.loadSnapshot()
        invalidatePresentation()
        snapshot = latest
        restPresentationExecutionID = currentActual?.kind == .rest ? currentActual?.executionID : nil
        try project()
        scheduleDeadline()
        errorMessage = nil
    }

    private func project() throws {
        let selected = try authority.timelineDay(selectedDate)
        timeline = try M3TodayTimelineProjector.project(snapshot: snapshot, day: selected, observedAt: now)
        goals = try M3TodayGoalsProjector.project(snapshot: snapshot, day: selected, observedAt: now)
        let date = WorkdayCalendar.date(at: now, in: authority.zone)
        let day = try authority.timelineDay(date)
        let deadline: M3TodayCurrentDeadline?
        if let actual = currentActual, actual.kind == .rest,
           let end = try actions.restExtensionDeadline(at: now) {
            deadline = .init(executionID: actual.executionID, endsAt: end)
        } else { deadline = nil }
        currentStatus = try M3TodayCurrentStatusProjector.project(snapshot: snapshot, day: day, observedAt: now,
            presentationID: presentationID, deadline: deadline, restMode: nil,
            canCommit: !isClosed && !waitingForRetry && !isAway
                && (currentActual.map { now > $0.startedAt } ?? true))
    }

    private func scheduleDeadline() {
        guard !isClosed, !waitingForRetry, let workday = currentActual?.workdaySnapshot,
              workday.endsAt > now else { return }
        let generation = deadlineGeneration
        let token = UUID()
        activeDeadlineToken = token
        scheduler.schedule(at: workday.endsAt, token: token) { [weak self] fired in
            guard let self, !self.isClosed, self.activeDeadlineToken == fired,
                  self.deadlineGeneration == generation,
                  self.currentActual?.workdaySnapshot == workday, self.now >= workday.endsAt else { return }
            do { try self.reconcile() }
            catch { self.callbackFailure = error }
        }
    }
}
#endif
