import Foundation
import GentleLoopCore

struct M3NativeAskWake: Equatable, Sendable {
    enum Kind: Int, Equatable, Sendable { case structural, retry, headsUp, countdown }
    let generation: UInt64
    let commitID: UUID
    let at: Date
    let kind: Kind
    let reminder: M3NativeReminderToken?
    var expectedPolicyGeneration: UUID? = nil
}

extension M3NativeAskEpisode {
    /// One structural edge; unresolved Focus has its specified continuation
    /// boundary rather than an arbitrary scheduled-Focus exemption.
    static func structuralEdge(_ snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority, at now: Date) throws -> Date? {
        guard audit.latest.lifecycleState?.mode == .interactive else { return nil }
        if let ext = audit.context.active(snapshot) { return ext.effectiveEndAt }
        let actual = current(snapshot)
        if let actual, let w = actual.workdaySnapshot {
            if let p = try pending(snapshot), p.status == .awaitingDecision, let d = p.askFirst {
                if d.continuingFocusExecutionID != nil {
                    let successor = snapshot.plannedOccurrences.filter {
                        $0.dateKey == w.localDayKey && $0.startsAt >= d.occurrenceEndsAt
                    }.map(\.startsAt).min()
                    return min(successor ?? w.endsAt, w.endsAt)
                }
                return min(d.occurrenceEndsAt, w.endsAt)
            }
            if let d = try skippedContinuation(snapshot) { return min(d.occurrenceEndsAt, w.endsAt) }
            if let id = actual.plannedOccurrenceID,
               let o = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }) {
                return min(o.endsAt, w.endsAt)
            }
            return try executionBoundary(snapshot, context: audit.context)
        }
        if let w = audit.origin.coverage.workday(at: now) { return w.startsAt }
        return audit.origin.coverage.days.compactMap(\.workday).map(\.startsAt).filter { $0 > now }.min()
    }
    static func nextWake(_ snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority,
                         at now: Date, generation: UInt64) throws -> M3NativeAskWake? {
        guard audit.latest.marker.state == .running, audit.latest.lifecycleState?.mode == .interactive,
              now < audit.origin.coverage.endsAt else { return nil }
        if let ext = audit.context.active(snapshot) {
            return .init(generation: generation, commitID: audit.latest.command.frameID,
                at: max(now, ext.effectiveEndAt), kind: .structural, reminder: nil)
        }
        var candidates: [M3NativeAskWake] = []
        if let at = try structuralEdge(snapshot, audit: audit, at: now) {
            candidates.append(.init(generation: generation, commitID: audit.latest.command.frameID,
                at: at, kind: .structural, reminder: nil))
        }
        if let p = try pending(snapshot), p.status == .awaitingDecision, let d = p.askFirst,
           d.finalRetryAt == nil, now < d.occurrenceEndsAt {
            let at = d.initialBoundary.addingTimeInterval(5 * 60)
            if at < d.occurrenceEndsAt {
                candidates.append(.init(generation: generation, commitID: audit.latest.command.frameID,
                    at: at, kind: .retry, reminder: nil))
            }
        }
        if let token = try reminder(snapshot, audit: audit, at: now, generation: generation) {
            candidates.append(.init(generation: generation, commitID: audit.latest.command.frameID,
                at: token.headsUpAt, kind: .headsUp, reminder: token))
        }
        return candidates.min {
            if $0.at != $1.at { return $0.at < $1.at }
            return $0.kind.rawValue < $1.kind.rawValue
        }
    }
}

/// A private, non-display service producer. No production initializer, source
/// factory, notification adapter or ordinary App registration exists.
@MainActor final class M3NativeAskProducer {
    enum State: Equatable { case ready, noninteractive, needsCoverage, blocked, stopped }
    private let repository: CoreDataM3DataRepository
    private let owner: M3NativeSessionOwner
    private let automatic: Bool
    private var hasGlobalPolicy: Bool { (try? M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.context.globalPolicy != nil }
    private let attachmentID: UUID
    private let readClock: @MainActor () -> ClockReading
    private let scheduler: any RuntimeWakeScheduling
    private let recorder: @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult
    private var wake: (any RuntimeWakeCancellation)?
    private var generation: UInt64 = 0
    private var processing = false
    private var stopped = false
    private var queuedLifecycle = false
    private var queuedResults: [M3NativeDeliveryResult] = []
    private var breakWindows: (any BreakPresentationCoordinating)?
    private var openingBreakID: UUID?
    private var visibleBreakID: UUID?
    /// A Rest the session resumed On-screen, handed to the screen at the end
    /// of the pass.
    private var onScreenBreakID: UUID?
    /// A Rest shown ahead of its record. The publication of the command that
    /// opens it confirms it; anything else takes the screen back.
    private var earlyBreakID: UUID?
    /// A Rest dismissed at its end ahead of the record. If the pass that
    /// follows leaves that Rest in progress, its screen is put back.
    private var earlyDismissedBreakID: UUID?
    /// A Rest dismissed for a close its run's owner is about to make; see
    /// `dismissBreakBeforeClose`.
    private var closingBreakID: UUID?
    /// Only a scheduled pass (`process`) may show a Rest ahead of its record:
    /// its publications reach `rememberWindowEffect`, and its end always
    /// takes back a Rest that no publication confirmed, whatever the pass
    /// ended on. A person's click has no such end, so it shows its Rest
    /// after the record.
    private var acceptsWindowEffects = false
    /// The planned instant of the wake being handled, for the timing log.
    private var boundary: Date?
    /// A decided command's write, then its publication, are still to come.
    private var awaitingPersist = false
    private var awaitingCommit = false
    private var passNoted = false
    /// One run-loop turn between dismissing a Rest's cover and recording the
    /// Rest's end, so the window server drops the cover and focus returns
    /// before the pass keeps the main thread.
    private var presentationTurn: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(16)) }
    var didReconcile: (@MainActor () -> Void)?

    func attachBreakWindows(_ windows: any BreakPresentationCoordinating) {
        dismissBreakWindow()
        breakWindows = windows
    }

    private func note(_ stage: ScheduledBoundaryTiming.Stage, _ details: [String?] = []) {
        passNoted = true
        ScheduledBoundaryTiming.note(stage, planned: boundary, details.compactMap { $0 })
    }

    private func dismissBreakWindow() {
        openingBreakID = nil
        onScreenBreakID = nil
        // A Rest still ahead of its record is being taken back, not ended.
        let withdrawn = earlyBreakID != nil && earlyBreakID == visibleBreakID
        earlyBreakID = nil
        if let visibleBreakID, breakWindows?.presentedPhaseID == visibleBreakID {
            breakWindows?.dismiss(restoreFocus: true)
            note(withdrawn ? .screenWithdrawn : .screenDismissed, [ScheduledBoundaryTiming.id("execution", visibleBreakID)])
        }
        visibleBreakID = nil
    }

    /// The kernel has decided a command and is about to record it. A
    /// scheduled Rest it opens is shown now, ahead of the write, so the screen
    /// does not wait for the record. The record is the same either way: its
    /// instant is the command's reading, taken just before this call.
    ///
    /// The screen then follows the record. The publication the write returns
    /// confirms the Rest and the pass fills in its controls. If the write
    /// fails, or its publication does not open this Rest, the screen is taken
    /// back at once and the producer's ordinary state applies: a failed write
    /// blocks it, which the status reports with Retry. The screen never stays
    /// up for a Rest that was not recorded. Retry is the existing recovery,
    /// unchanged: a replayed command records the Rest at its original instant
    /// and, as before, does not ask for the screen.
    private func willCommit(_ preview: M3NativeSessionOwner.CommitPreview) {
        guard !stopped, preview.before?.executionID != preview.after?.executionID else { return }
        awaitingCommit = true
        awaitingPersist = true
        note(.decided, ["from=\(preview.before?.kind.rawValue ?? "none")", "to=\(preview.after?.kind.rawValue ?? "none")",
                        ScheduledBoundaryTiming.id("execution", preview.after?.executionID),
                        ScheduledBoundaryTiming.id("occurrence", preview.after?.plannedOccurrenceID),
                        "record=\(ScheduledBoundaryTiming.clockTime(preview.reading.wallTime))"])
        // Only a producer that was running normally shows ahead of the record:
        // a blocked or noninteractive one waits for the record, as before.
        guard acceptsWindowEffects, state == .ready, preview.recoveryRestExecutionID == nil,
              let windows = breakWindows as? any ScheduledRestEarlyPresenting,
              let rest = preview.after, rest.kind == .rest, rest.endedAt == nil,
              let occurrence = preview.occurrence, let workday = rest.workdaySnapshot,
              visibleBreakID != rest.executionID else { return }
        if visibleBreakID != nil { dismissBreakWindow() }
        windows.presentEarly(phaseID: rest.executionID, endsAt: min(occurrence.endsAt, workday.endsAt))
        guard breakWindows?.presentedPhaseID == rest.executionID else { return }
        visibleBreakID = rest.executionID
        earlyBreakID = rest.executionID
        note(.screenShown, [ScheduledBoundaryTiming.id("execution", rest.executionID), "ahead-of-record=true"])
    }

    /// The decided command's write returned. The owner still has to read the
    /// snapshot back, audit it and publish before the producer hears of it.
    private func didPersist(_ commitID: UUID) {
        guard awaitingPersist else { return }
        awaitingPersist = false
        note(.persisted, [ScheduledBoundaryTiming.id("commit", commitID)])
    }

    /// Takes back a Rest shown ahead of a record that did not follow.
    private func withdrawEarlyBreak() {
        guard let early = earlyBreakID else { return }
        guard visibleBreakID == early else { earlyBreakID = nil; return }
        dismissBreakWindow()
    }

    /// A Rest whose end this wake is leaves the screen first. Presentation
    /// only, from a plain journal read: the wake was derived from the latest
    /// commit, that commit's Rest is the one on screen, and its end is the
    /// wake's instant. The pass that follows records the end at that same
    /// planned instant, whenever it runs.
    private func dismissEndedBreak(at token: M3NativeAskWake) -> Bool {
        guard token == nextWake, token.generation == generation, !stopped, !processing, token.kind == .structural,
              let windows = breakWindows, let id = visibleBreakID, windows.presentedPhaseID == id,
              let snapshot = try? repository.loadSnapshot(), snapshot.runtime?.activeExecutionID == id,
              let audit = try? M3NativeReceiptAuthority.audit(snapshot), audit.latest.command.frameID == token.commitID,
              let end = try? audit.restNumbers(for: id)?.effectiveEndAt, end <= token.at else { return false }
        if let early = windows as? any ScheduledRestEarlyPresenting { early.dismissEarly() }
        else { windows.dismiss(restoreFocus: true) }
        visibleBreakID = nil
        earlyDismissedBreakID = id
        boundary = token.at
        note(.screenDismissed, [ScheduledBoundaryTiming.id("execution", id), "ahead-of-record=true"])
        boundary = nil
        return true
    }

    /// For the run's owner when it is about to close the run at the end of
    /// the Rest on screen (a hand-over, a pause, a moved workday end): the
    /// cover is dismissed and the run loop turns once before the close is
    /// recorded. Until the owner settles the close, passes leave the screen
    /// down: one that runs during the turn does not put it back.
    func dismissBreakBeforeClose() async {
        guard !stopped, !processing, let windows = breakWindows, let id = visibleBreakID,
              windows.presentedPhaseID == id else { return }
        if let early = windows as? any ScheduledRestEarlyPresenting { early.dismissEarly() }
        else { windows.dismiss(restoreFocus: true) }
        visibleBreakID = nil
        closingBreakID = id
        note(.screenDismissed, [ScheduledBoundaryTiming.id("execution", id), "ahead-of-record=true"])
        await presentationTurn()
    }

    /// The owner's close has run, or will not. If this run goes on with that
    /// Rest still in progress, its screen is put back now.
    func closeSettled() {
        guard let id = closingBreakID else { return }
        closingBreakID = nil
        // A handed-off run is never re-qualified for its screen (see `updateBreakWindow`).
        guard !stopped, owner.handoffAt == nil else { return }
        earlyDismissedBreakID = id
        if !processing { updateBreakWindow() }
    }

    private func rememberWindowEffect(_ result: M3NativeSessionOwner.Publication) {
        if awaitingCommit, let receipt = result.receipt {
            awaitingCommit = false
            note(.publicationReady, [ScheduledBoundaryTiming.id("commit", receipt.commitID)])
        }
        guard breakWindows != nil else { return }
        if let early = earlyBreakID {
            if result.newScheduledBreakScreenID == early { earlyBreakID = nil } else { withdrawEarlyBreak() }
        }
        if let onScreen = result.onScreenRestExecutionID {
            dismissBreakWindow()
            onScreenBreakID = onScreen
        } else if let opening = result.newScheduledBreakScreenID {
            openingBreakID = opening
        }
    }

    private func updateBreakWindow() {
        guard let breakWindows else { return }
        let opening = openingBreakID, onScreen = onScreenBreakID, dismissedEarly = earlyDismissedBreakID
        openingBreakID = nil
        onScreenBreakID = nil
        earlyDismissedBreakID = nil
        // A Rest shown ahead of its record and never confirmed by a publication.
        withdrawEarlyBreak()
        guard opening != nil || onScreen != nil || visibleBreakID != nil || dismissedEarly != nil else { return }
        if owner.handoffAt != nil, opening == nil, let visibleBreakID {
            // Handed off: a plain journal read keeps the Rest on screen while
            // it is still the active one. A proof qualification here can read
            // past the handoff and revoke the proof the clean exit there needs.
            guard state == .ready, !stopped, let snapshot = try? repository.loadSnapshot(),
                  snapshot.runtime?.activeExecutionID == visibleBreakID,
                  (try? M3NativeReceiptAuthority.audit(snapshot))?.latest.lifecycleState?.mode == .interactive else {
                dismissBreakWindow()
                return
            }
            breakWindows.reconcile()
            return
        }
        guard state == .ready, !stopped,
              let current = try? owner.currentPublication(),
              current.proof != nil, current.lifecycleState?.mode == .interactive,
              !current.coverageExhausted,
              let active = M3NativeAskEpisode.current(current.snapshot), active.kind == .rest,
              active.executionID == current.snapshot.runtime?.activeExecutionID else {
            dismissBreakWindow()
            return
        }
        if let visibleBreakID, visibleBreakID != active.executionID { dismissBreakWindow() }
        if opening == active.executionID, visibleBreakID != active.executionID {
            breakWindows.present(phaseID: active.executionID)
            visibleBreakID = breakWindows.presentedPhaseID == active.executionID ? active.executionID : nil
            if visibleBreakID != nil { note(.screenShown, [ScheduledBoundaryTiming.id("execution", active.executionID)]) }
        } else if onScreen == active.executionID, visibleBreakID != active.executionID {
            breakWindows.presentOnScreen(phaseID: active.executionID)
            visibleBreakID = breakWindows.presentedPhaseID == active.executionID ? active.executionID : nil
        } else if dismissedEarly == active.executionID, visibleBreakID == nil {
            // Dismissed at its end ahead of the record, but the pass left the
            // Rest in progress: the screen follows the record, in the mode
            // (cover or On-screen) the Rest was in.
            if let early = breakWindows as? any ScheduledRestEarlyPresenting {
                early.restoreEarlyDismissed(phaseID: active.executionID)
            } else {
                breakWindows.present(phaseID: active.executionID)
            }
            visibleBreakID = breakWindows.presentedPhaseID == active.executionID ? active.executionID : nil
            if visibleBreakID != nil { note(.screenRestored, [ScheduledBoundaryTiming.id("execution", active.executionID)]) }
        } else if visibleBreakID == active.executionID {
            breakWindows.reconcile()
        }
    }

    private var terminalObserver: ((Result<M3FollowingWorkdayTerminal, Error>) -> Void)?

    func observeFollowingWorkday(_ handler: @escaping (Result<M3FollowingWorkdayTerminal, Error>) -> Void) {
        terminalObserver = handler
        if state == .needsCoverage { notifyFollowingWorkday() }
    }

    private func notifyFollowingWorkday() {
        guard terminalObserver != nil else { return }
        Task { @MainActor [weak self] in
            guard let self, state == .needsCoverage, !stopped,
                  let callback = terminalObserver else { return }
            terminalObserver = nil
            callback(Result {
                guard owner.unacknowledgedCommand == nil else { throw M3NativeSessionError.invalidAuthority }
                return try M3FollowingWorkdayTerminal.read(repository.loadSnapshot())
            })
        }
    }

    private(set) var state = State.ready {
        didSet {
            if state != .ready { dismissBreakWindow() }
            if state == .needsCoverage, oldValue != state { notifyFollowingWorkday() }
        }
    }
    private(set) var nextWake: M3NativeAskWake?
    private(set) var lastReceipt: M3NativeSessionReceipt?
    private init(repository: CoreDataM3DataRepository, owner: M3NativeSessionOwner,
                 clock: @escaping @MainActor () -> ClockReading, scheduler: any RuntimeWakeScheduling,
                 recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult, automatic: Bool, attachmentID: UUID) {
        self.repository = repository; self.owner = owner; readClock = clock
        self.scheduler = scheduler; self.recorder = recorder
        self.automatic = automatic; self.attachmentID = attachmentID
        if automatic { state = .blocked } // Normal entry is accepted only by canonical reconcile.
        owner.commitPreviewObserver = { [weak self] preview in self?.willCommit(preview) }
        owner.commitPersistedObserver = { [weak self] commitID in self?.didPersist(commitID) }
    }
    /// The scheduled-calendar producer for a successor without a saved global policy.
    static func makeScheduledCalendar(repository: CoreDataM3DataRepository, owner: M3NativeSessionOwner,
        clock: @escaping @MainActor () -> ClockReading, scheduler: any RuntimeWakeScheduling,
        recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult) throws -> M3NativeAskProducer {
        let attachment = try owner.attachProducer(automatic: false)
        do {
            let publication = try owner.currentPublication()
            guard let audit = try M3NativeReceiptAuthority.audit(publication.snapshot), audit.origin.domain == "isolated",
                  publication.proof != nil, publication.lifecycleState?.mode == .interactive else {
                throw M3NativeSessionError.invalidAuthority
            }
            return .init(repository: repository, owner: owner, clock: clock, scheduler: scheduler, recorder: recorder, automatic: false, attachmentID: attachment)
        } catch { owner.detachProducer(attachment); throw error }
    }
    /// The scheduled-calendar producer for a successor with a saved global policy.
    static func makeScheduledCalendarGlobal(repository: CoreDataM3DataRepository, owner: M3NativeSessionOwner,
        clock: @escaping @MainActor () -> ClockReading, scheduler: any RuntimeWakeScheduling,
        recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult) throws -> M3NativeAskProducer {
        let attachment = try owner.attachGlobalProducer()
        return .init(repository: repository, owner: owner, clock: clock, scheduler: scheduler, recorder: recorder, automatic: false, attachmentID: attachment)
    }
    #if DEBUG
    static func makeIsolatedForTesting(repository: CoreDataM3DataRepository, owner: M3NativeSessionOwner,
        clock: @escaping @MainActor () -> ClockReading, scheduler: any RuntimeWakeScheduling,
        recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult) throws -> M3NativeAskProducer {
        try makeScheduledCalendar(repository: repository, owner: owner, clock: clock, scheduler: scheduler, recorder: recorder)
    }
    static func makeAutomaticForTesting(repository: CoreDataM3DataRepository, owner: M3NativeSessionOwner,
        clock: @escaping @MainActor () -> ClockReading, scheduler: any RuntimeWakeScheduling,
        recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult) throws -> M3NativeAskProducer {
        let attachment = try owner.attachProducer(automatic: true)
        do {
            _ = try owner.automaticObservation()
            return .init(repository: repository, owner: owner, clock: clock, scheduler: scheduler, recorder: recorder, automatic: true, attachmentID: attachment)
        } catch { owner.detachProducer(attachment); throw error }
    }
    static func makeGlobalForTesting(repository: CoreDataM3DataRepository, owner: M3NativeSessionOwner,
        clock: @escaping @MainActor () -> ClockReading, scheduler: any RuntimeWakeScheduling,
        recorder: @escaping @MainActor (M3NativeDeliveryClaim) -> M3NativeDeliveryResult) throws -> M3NativeAskProducer {
        try makeScheduledCalendarGlobal(repository: repository, owner: owner, clock: clock, scheduler: scheduler, recorder: recorder)
    }
    #endif
    private func invalidate() {
        generation &+= 1
        let previous = wake; wake = nil; nextWake = nil
        previous?.cancel()
    }
    func stop() { stopped = true; owner.detachProducer(attachmentID); invalidate(); state = .stopped }
    func reconcile() { process() }
    func retry() { process(retry: true) }
    func sourceDidChange() {
        if processing { queuedLifecycle = true; return }
        process(lifecycle: true)
    }
    func countdownValue() throws -> M3NativeAutomaticCountdown? {
        try requireRunning()
        if hasGlobalPolicy {
            let observation = try owner.askObservation(); try requireRunning()
            guard observation.audit.context.globalPolicy?.mode == .automatic,
                  observation.audit.context.active(observation.snapshot) == nil,
                  observation.audit.context.protection?.source?.latch == nil,
                  try M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest, at: observation.reading.wallTime, context: observation.audit.context),
                  let occurrence = M3NativeAutomaticEpisode.nextOccurrence(observation.snapshot, at: observation.reading.wallTime),
                  let workday = observation.audit.origin.coverage.workday(at: occurrence.startsAt) else { return nil }
            try M3NativeDecisionPolicy.requireOccurrence(occurrence, in: observation.snapshot)
            return M3NativeAutomaticCountdown.value(occurrence, previousEnd: M3NativeAutomaticEpisode.previousEnd(observation.snapshot, for: occurrence, context: observation.audit.context), workday: workday, at: observation.reading.wallTime)
        }
        guard automatic else { return nil }
        let observation = try owner.automaticObservation()
        try requireRunning()
        guard observation.audit.context.protection.map({ !$0.waiting && $0.source?.latch == nil }) ?? true,
              observation.audit.context.active(observation.snapshot) == nil, observation.audit.latest.automaticProfile == M3NativeAutomaticEpisode.profile,
              try M3NativeAutomaticEpisode.normalIsCurrent(observation.snapshot, at: observation.reading.wallTime, context: observation.audit.context),
              let o = M3NativeAutomaticEpisode.nextOccurrence(observation.snapshot, at: observation.reading.wallTime),
              let w = observation.audit.origin.coverage.workday(at: o.startsAt) else { return nil }
        try M3NativeAutomaticEpisode.qualifyPrefix(observation.snapshot, prior: observation.audit.latest, at: observation.reading.wallTime, through: o.startsAt)
        return M3NativeAutomaticCountdown.value(o, previousEnd: M3NativeAutomaticEpisode.previousEnd(observation.snapshot, for: o, context: observation.audit.context), workday: w, at: observation.reading.wallTime)
    }
    func restControls() throws -> M3NativeRestControls? {
        try requireRunning()
        guard automatic || hasGlobalPolicy, !processing else { return nil }
        let controls = try owner.restControls()
        try requireRunning()
        return controls
    }
    func askRestControls() throws -> M3NativeAskRestControls? {
        try requireRunning()
        guard !automatic || hasGlobalPolicy, !processing else { return nil }
        let controls = try owner.askRestControls(); try requireRunning(); return controls
    }
    func protectedSettingsVersion() throws -> M3NativeProtectedSettingsVersion {
        try requireRunning(); guard !processing else { throw M3NativeSessionError.unsupportedMutation }
        return try owner.protectedSettingsVersion()
    }
    @discardableResult
    func changeProtectedSettings(_ change: M3NativeProtectedSettingsChange) throws -> M3NativeProtectedSettingsResult {
        try requireRunning(); guard !processing else { throw M3NativeSessionError.unsupportedMutation }
        guard owner.unacknowledgedCommand == nil else {
            invalidate(); state = stopped ? .stopped : .blocked
            throw M3NativeSessionError.expiredCommand
        }
        if let unchanged = try owner.validateProtectedSettings(change) {
            let reading = try checkedReading()
            let audit = try nativeAudit(repository.loadSnapshot())
            if reading.wallTime > audit.origin.coverage.endsAt { exhaustCoverage() }
            return .unchanged(unchanged)
        }
        processing = true; defer { processing = false; if stopped { state = .stopped } }
        invalidate()
        do {
            try requireRunning()
            let result = try owner.changeProtectedSettings(change)
            if case let .changed(publication) = result { try accept(publication) }
            try requireRunning(); processing = false; process()
            return result
        } catch {
            if stopped { state = .stopped }
            else if error as? M3NativeSessionError == .missingCoverage, owner.unacknowledgedCommand == nil { exhaustCoverage() }
            else { state = refusedState(error) }
            throw error
        }
    }
    func executionPolicyVersion() throws -> M3NativeExecutionPolicyVersion {
        try requireRunning(); guard !processing else { throw M3NativeSessionError.unsupportedMutation }
        return try owner.executionPolicyVersion()
    }
    @discardableResult
    func changeExecutionPolicy(_ change: M3NativeExecutionPolicyChange) throws -> M3NativeExecutionPolicyResult {
        try requireRunning(); guard !processing else { throw M3NativeSessionError.unsupportedMutation }
        guard owner.unacknowledgedCommand == nil else { invalidate(); state = .blocked; throw M3NativeSessionError.expiredCommand }
        if let unchanged = try owner.validateExecutionPolicy(change) {
            let reading = try checkedReading(), audit = try nativeAudit(repository.loadSnapshot())
            if reading.wallTime >= audit.origin.coverage.endsAt { exhaustCoverage() }
            return .unchanged(unchanged)
        }
        processing = true; defer { processing = false; if stopped { state = .stopped } }
        invalidate(); queuedResults.removeAll()
        do {
            try requireRunning()
            let value = try owner.changeExecutionPolicy(change)
            if case let .changed(publication) = value {
                try accept(publication)
                let audit = try nativeAudit(publication.snapshot)
                if publication.lifecycleState?.mode != .interactive || audit.context.protection?.waiting == true {
                    state = .noninteractive
                    return value
                }
            }
            try requireRunning(); processing = false; process()
            return value
        } catch {
            if stopped { state = .stopped }
            else if error as? M3NativeSessionError == .missingCoverage, owner.unacknowledgedCommand == nil { exhaustCoverage() }
            else { state = refusedState(error) }
            throw error
        }
    }

    func restAction(_ action: M3NativeAskRestAction) throws {
        guard !automatic || hasGlobalPolicy, !processing, !stopped else { throw M3NativeSessionError.unsupportedMutation }
        processing = true; defer { processing = false; if stopped { state = .stopped } }
        invalidate()
        do {
            try requireRunning(); lastReceipt = try owner.askRestAction(action).receipt; try requireRunning()
        } catch { state = refusedState(error); throw error }
        processing = false; process()
    }
    func extendRest(by seconds: Int, expectedSettingsGeneration: UUID? = nil, expectedPolicyGeneration: UUID? = nil) throws {
        guard automatic || hasGlobalPolicy, !processing, !stopped else { throw M3NativeSessionError.unsupportedMutation }
        processing = true
        defer { processing = false; if stopped { state = .stopped } }
        invalidate()
        do {
            try requireRunning()
            lastReceipt = try owner.automaticExtendRest(by: seconds, expectedSettingsGeneration: expectedSettingsGeneration, expectedPolicyGeneration: expectedPolicyGeneration).receipt
            try requireRunning()
        } catch { state = refusedState(error); throw error }
        processing = false; process()
    }
    func manual(_ intent: M3NativeActualIntent, expectedSettingsGeneration: UUID? = nil, expectedPolicyGeneration: UUID? = nil) throws {
        guard automatic || hasGlobalPolicy, !processing, !stopped else { throw M3NativeSessionError.unsupportedMutation }
        processing = true
        defer { processing = false; if stopped { state = .stopped } }
        invalidate()
        do {
            try requireRunning()
            lastReceipt = try owner.automaticManual(intent, expectedSettingsGeneration: expectedSettingsGeneration, expectedPolicyGeneration: expectedPolicyGeneration).receipt
            try requireRunning()
        } catch {
            // R2-F2-N2: a global terminal refusal leaves no packet; it is the
            // same terminal state, not a block. Legacy lineages are unchanged.
            if !stopped, error as? M3NativeSessionError == .missingCoverage, owner.unacknowledgedCommand == nil, hasGlobalPolicy { exhaustCoverage() }
            else { state = refusedState(error) }
            throw error
        }
        processing = false; process()
    }
    /// `restPresentation` decides how a Rest this click opens is first shown:
    /// `.onScreen` presents it On-screen, as Start then Switch to On-Screen
    /// Rest would leave it. Presentation only: the record is the same.
    func action(_ action: M3NativePendingAction,
                restPresentation: ScheduledRestPresentationMode = .offScreen) throws {
        guard !automatic || hasGlobalPolicy else { throw M3NativeSessionError.unsupportedMutation }
        guard !processing, !stopped else { throw M3NativeSessionError.unsupportedMutation }
        // A click shows its Rest after the record, never ahead of it: only a
        // scheduled pass may show early (see `acceptsWindowEffects`).
        processing = true
        defer { processing = false; if stopped { state = .stopped } }
        invalidate()
        do {
            try requireRunning()
            accepted(try owner.applyPendingAction(action), restPresentation: restPresentation)
            try requireRunning()
        } catch { state = refusedState(error); throw error }
        processing = false; process()
    }
    /// `action` for a person's click on the Ask First prompt: the owner's
    /// durable write runs off the main thread, so the menu bar and every
    /// window stay responsive however long the day's journal is. While it
    /// runs this producer is `processing`: its wakes are cancelled and a
    /// pass, another action or a settings change waits or is refused, as
    /// during the synchronous write. The same refusal state follows a failure.
    func actionOffMain(_ action: M3NativePendingAction,
                       restPresentation: ScheduledRestPresentationMode = .offScreen) async throws {
        guard !automatic || hasGlobalPolicy else { throw M3NativeSessionError.unsupportedMutation }
        guard !processing, !stopped else { throw M3NativeSessionError.unsupportedMutation }
        processing = true
        defer { processing = false; if stopped { state = .stopped } }
        invalidate()
        do {
            try requireRunning()
            let result = try await owner.applyPendingActionOffMain(action)
            // Stopped meanwhile (a shutdown or the run's handoff): the record
            // stands, but this producer opens no window for it.
            try requireRunning()
            accepted(result, restPresentation: restPresentation)
        } catch { state = refusedState(error); throw error }
        processing = false; process()
    }
    private func accepted(_ result: M3NativeSessionOwner.Publication, restPresentation: ScheduledRestPresentationMode) {
        lastReceipt = result.receipt
        rememberWindowEffect(result)
        if restPresentation == .onScreen, let opening = openingBreakID {
            openingBreakID = nil
            onScreenBreakID = opening
        }
    }
    /// The installed wake. When it is the end of the Rest on screen, the
    /// cover is dismissed first and the run loop turns once before the pass
    /// that records the end.
    private func wakeFired(_ token: M3NativeAskWake) async {
        ScheduledBoundaryTiming.note(.fired, planned: token.at, ["kind=\(token.kind)"])
        // The timer and the wall clock can differ by some milliseconds. A wake
        // that came early waits out the rest instead of acting before its instant.
        if token == nextWake, token.generation == generation, !stopped, !processing {
            let now = readClock().wallTime
            if now < token.at { install(token, at: now); return }
        }
        if dismissEndedBreak(at: token) { await presentationTurn() }
        deadlineFired(token)
    }
    func deadlineFired(_ token: M3NativeAskWake) {
        let current = token == nextWake && token.generation == generation && !stopped
        #if DEBUG
        RuntimeWakeTrace.note("producer fired due=\(RuntimeWakeTrace.stamp(token.at)) kind=\(String(describing: token.kind)) at=\(RuntimeWakeTrace.stamp(Date()))")
        #endif
        guard current else {
            #if DEBUG
            RuntimeWakeTrace.note("producer discarded due=\(RuntimeWakeTrace.stamp(token.at)) at=\(RuntimeWakeTrace.stamp(Date()))")
            #endif
            ScheduledBoundaryTiming.note(.discarded, planned: token.at, ["kind=\(token.kind)"])
            return
        }
        boundary = token.at
        defer { boundary = nil }
        process()
        #if DEBUG
        RuntimeWakeTrace.note("producer handled due=\(RuntimeWakeTrace.stamp(token.at)) at=\(RuntimeWakeTrace.stamp(Date()))")
        #endif
    }
    private func process(retry: Bool = false, lifecycle: Bool = false) {
        guard !processing, !stopped else { return }
        processing = true; acceptsWindowEffects = true
        let signpost = boundary == nil ? nil : ScheduledBoundaryTiming.beginPass()
        defer {
            processing = false; acceptsWindowEffects = false
            if stopped { state = .stopped }
            if queuedLifecycle, !stopped { queuedLifecycle = false; process(lifecycle: true) }
            else {
                updateBreakWindow()
                didReconcile?()
            }
            awaitingCommit = false; awaitingPersist = false
            if passNoted || boundary != nil {
                note(.passDone, ["state=\(state)"])
                passNoted = false
            }
            if let signpost { ScheduledBoundaryTiming.endPass(signpost) }
        }
        invalidate()
        do {
            try requireRunning()
            if state == .needsCoverage, owner.unacknowledgedCommand == nil {
                // R2-F2-C3: a delivered lifecycle fact can still carry owed
                // evidence for the ended day (X3's unknown interval up to the
                // tracking end). Record it exactly as an owner delivery would;
                // N1 keeps it from opening a later Workday. Legacy unchanged.
                // R2-F2-C4: only a pending lifecycle fact, and only while the
                // reading is inside the coverage horizon (the derive's own rule,
                // reading <= coverage.endsAt). Past it the command can only be
                // frozen and refused. A frontmost-only change writes nothing; it
                // stays queued and rides with the next lifecycle command, which
                // is also what receiveProtectionSources sends when facts exist.
                if lifecycle, hasGlobalPolicy, try owner.hasPendingLifecycleFacts(),
                   let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()),
                   try checkedReading().wallTime <= audit.origin.coverage.endsAt {
                    // R2-F2-C5 (J1): the owner's own reading can still pass the
                    // horizon; its no-packet refusal is this same terminal
                    // state. Any other failure, or one leaving a packet, blocks.
                    do { try accept(owner.receiveLifecycle()) }
                    catch M3NativeSessionError.missingCoverage where owner.unacknowledgedCommand == nil {}
                }
                exhaustCoverage(); return
            }
            if owner.unacknowledgedCommand != nil {
                guard retry else { state = .blocked; return }
                let publication = try owner.retry()
                try accept(publication)
                if publication.coverageExhausted { return }
            }
            let protected = try M3NativeReceiptAuthority.audit(repository.loadSnapshot())?.context.effectiveProtection != nil
            if lifecycle {
                // R2-F2-C6 (K1, K2): on a global lineage the owner refuses a
                // fresh lifecycle or reconcile command past the horizon on its
                // own reading, before freezing it. With no packet left, that
                // is the terminal state here too, with no wake and no need for
                // a later reconcile. Any other failure, or one leaving a
                // packet, blocks. Legacy lineages are unchanged.
                do { try accept(protected ? owner.receiveProtectionSources() : owner.receiveLifecycle()) }
                catch M3NativeSessionError.missingCoverage where hasGlobalPolicy && owner.unacknowledgedCommand == nil { exhaustCoverage(); return }
            }
            if hasGlobalPolicy { try processGlobal(); return }
            if protected { try processProtected(); return }
            if automatic { try processAutomatic(); return }
            var snapshot = try repository.loadSnapshot()
            guard var audit = try M3NativeReceiptAuthority.audit(snapshot) else { throw M3NativeSessionError.invalidAuthority }
            let reading = try checkedReading()
            guard M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
                  reading.wallTime <= audit.origin.coverage.endsAt,
                  reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
                  reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds else {
                throw M3NativeSessionError.invalidAuthority
            }
            guard audit.latest.lifecycleState?.mode == .interactive else { state = .noninteractive; return }
            if let edge = try M3NativeAskEpisode.structuralEdge(snapshot, audit: audit, at: reading.wallTime), edge <= reading.wallTime {
                try accept(owner.reconcileAskEpisode())
                snapshot = try repository.loadSnapshot(); audit = try nativeAudit(snapshot)
            } else if let p = try M3NativeAskEpisode.pending(snapshot), p.status == .awaitingDecision,
                      let d = p.askFirst, d.finalRetryAt == nil,
                      d.initialBoundary.addingTimeInterval(5 * 60) <= reading.wallTime, reading.wallTime < d.occurrenceEndsAt {
                try accept(owner.reconcileAskEpisode())
                snapshot = try repository.loadSnapshot(); audit = try nativeAudit(snapshot)
            }
            if reading.wallTime >= audit.origin.coverage.endsAt { state = .needsCoverage; return }
            if audit.context.restTrackingEnded(snapshot, at: reading.wallTime, coverage: audit.origin.coverage) { state = .noninteractive; return }
            // Structural work has priority; a new token is derived after it.
            if try M3NativeAskEpisode.normalIsCurrent(snapshot, at: checkedReading().wallTime, context: audit.context),
               let reminder = try M3NativeAskEpisode.reminder(snapshot, audit: audit, at: checkedReading().wallTime, generation: generation),
               reminder.headsUpAt <= (try checkedReading()).wallTime {
                try accept(owner.claimHeadsUp(reminder))
            }
            // Recorder callbacks have finished before any result write. Each
            // result gets fresh source/clock/window qualification of its own.
            guard !stopped else { state = .stopped; return }
            while !queuedResults.isEmpty {
                try requireRunning()
                let result = queuedResults.removeFirst()
                try accept(owner.recordDeliveryResult(result))
            }
            let publication: M3NativeSessionOwner.Publication
            do { publication = try owner.currentPublication() }
            catch {
                // An exact unresolved episode can retain a future source-
                // qualified reconciliation wake while ordinary proof is
                // withheld. This path schedules only; no heads-up or action.
                try requireRunning()
                let observation = try owner.askObservation()
                // Its final read can synchronously stop this service; a stopped
                // producer neither reconciles nor requalifies a schedule from it.
                try requireRunning()
                if let edge = try M3NativeTemporalFrontier.boundary(observation.snapshot, prior: observation.audit.latest,
                    context: observation.audit.context), edge <= observation.reading.wallTime,
                   observation.audit.context.active(observation.snapshot) != nil {
                    let reconciled = try owner.reconcileAskEpisode()
                    try accept(reconciled); try requireRunning()
                    // R2-F2-C7 (L1): a terminal publication returns at once.
                    if reconciled.coverageExhausted { return }
                    let final = try owner.askObservation()
                    if final.reading.wallTime >= final.audit.origin.coverage.endsAt { state = .needsCoverage; return }
                    if let token = try M3NativeAskEpisode.nextWake(final.snapshot, audit: final.audit,
                        at: final.reading.wallTime, generation: generation) { install(token, at: final.reading.wallTime) }
                    state = .ready; return
                }
                guard let schedule = try owner.reconciliationSchedule(generation: generation) else { throw error }
                guard !stopped else { state = .stopped; return }
                install(schedule.wake, at: schedule.reading.wallTime)
                state = stopped ? .stopped : .ready; return
            }
            try requireRunning()
            guard publication.proof != nil else { state = .noninteractive; return }
            audit = try nativeAudit(publication.snapshot)
            let now = try checkedReading().wallTime
            guard !stopped else { state = .stopped; return }
            if let ext = audit.context.active(publication.snapshot), ext.effectiveEndAt <= now {
                let reconciled = try owner.reconcileAskEpisode()
                try accept(reconciled); try requireRunning()
                // R2-F2-C7 (L1): a terminal publication returns at once.
                if reconciled.coverageExhausted { return }
                let final = try owner.askObservation()
                if final.reading.wallTime >= final.audit.origin.coverage.endsAt { state = .needsCoverage; return }
                if let token = try M3NativeAskEpisode.nextWake(final.snapshot, audit: final.audit,
                    at: final.reading.wallTime, generation: generation) { install(token, at: final.reading.wallTime) }
                state = .ready; return
            }
            guard now < audit.origin.coverage.endsAt else { state = .needsCoverage; return }
            if let token = try M3NativeAskEpisode.nextWake(publication.snapshot, audit: audit, at: now, generation: generation) {
                install(token, at: now)
            }
            state = stopped ? .stopped : .ready
        } catch {
            if boundary != nil || awaitingCommit {
                note(.failed, ["error=\((error as? M3NativeSessionError).map { "\($0)" } ?? String(describing: type(of: error)))"])
            }
            invalidate(); state = refusedState(error)
        }
    }
    /// A refusal blocks the producer, except a handoff: the run is being
    /// handed off and simply acts no more, which is not a failure.
    private func refusedState(_ error: Error) -> State {
        if stopped { return .stopped }
        return error as? M3NativeSessionError == .handoffReached ? .ready : .blocked
    }
    private func processGlobal() throws {
        try requireRunning()
        let initialSnapshot = try repository.loadSnapshot(), initial = try nativeAudit(initialSnapshot)
        let current = try checkedReading()
        if current.wallTime > initial.origin.coverage.endsAt { exhaustCoverage(); return }
        guard initial.latest.lifecycleState?.mode == .interactive else {
            // R2-F2-C: an already-ended global lineage is terminal whatever its
            // interactivity. Lifecycle facts were accepted before this point;
            // a non-interactive lineage never reconciled here.
            if initial.context.globalTrackingEnded(initialSnapshot, at: current.wallTime) { exhaustCoverage() } else { state = .noninteractive }
            return
        }
        // R2-F2-C6 (K1): this reading is at most the horizon, but the owner's
        // own reading can pass it; its no-packet refusal is the terminal state.
        do { try accept(owner.reconcileGlobalEpisode()) }
        catch M3NativeSessionError.missingCoverage where owner.unacknowledgedCommand == nil { exhaustCoverage(); return }
        try requireRunning()
        if state == .needsCoverage { return }
        let snapshot = try repository.loadSnapshot(), audit = try nativeAudit(snapshot)
        // R2-F2: saved global tracking end is the same terminal state as a
        // refused save there (needsCoverage, nil proof/wake).
        // R2-F2-C: classified before the protected-source waiting return.
        if audit.context.globalTrackingEnded(snapshot, at: current.wallTime) { exhaustCoverage(); return }
        if audit.context.protection?.waiting == true { state = .noninteractive; return }
        guard var observation = try globalObservation() else { return }
        if try reconcileDueGlobal(&observation) { return }
        try requireRunning()
        if observation.reading.wallTime >= observation.audit.origin.coverage.endsAt { exhaustCoverage(); return }
        if try !M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest, at: observation.reading.wallTime, context: observation.audit.context) {
            guard let schedule = try owner.reconciliationSchedule(generation: generation) else { throw M3NativeSessionError.invalidAuthority }
            try requireRunning(); install(schedule.wake, at: schedule.reading.wallTime); state = .ready; return
        }
        if try M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest, at: observation.reading.wallTime, context: observation.audit.context),
           let reminder = try M3NativeAskEpisode.reminder(observation.snapshot, audit: observation.audit, at: observation.reading.wallTime, generation: generation),
           reminder.headsUpAt <= observation.reading.wallTime {
            // K9: the owner refuses a fresh heads-up whose own reading has left
            // the reminder window (skip it; the pass goes on) or passed the
            // horizon (terminal), both before freezing a command. Any other
            // failure, or one leaving a packet, still blocks.
            let claimed: M3NativeSessionOwner.Publication?
            do { claimed = try owner.claimHeadsUp(reminder) }
            catch M3NativeSessionError.missingCoverage where owner.unacknowledgedCommand == nil { exhaustCoverage(); return }
            catch M3NativeSessionError.expiredCommand where owner.unacknowledgedCommand == nil { claimed = nil }
            if let claimed { try accept(claimed) }
        }
        while !queuedResults.isEmpty { try requireRunning(); try accept(owner.recordDeliveryResult(queuedResults.removeFirst())) }
        guard let next = try globalObservation() else { return }
        observation = next
        if try reconcileDueGlobal(&observation) { return }
        try requireRunning()
        guard observation.reading.wallTime < observation.audit.origin.coverage.endsAt else { exhaustCoverage(); return }
        if observation.audit.context.globalTrackingEnded(observation.snapshot, at: observation.reading.wallTime) { exhaustCoverage(); return }
        if let token = try M3NativeGlobalEpisode.nextWake(observation.snapshot, audit: observation.audit, at: observation.reading.wallTime, generation: generation) {
            install(token, at: observation.reading.wallTime)
        }
        state = stopped ? .stopped : .ready
    }
    /// True when the due reconcile ended in the terminal state (R2-F2-C6).
    private func reconcileDueGlobal(_ observation: inout M3NativeSessionOwner.AutomaticObservation) throws -> Bool {
        // Before a Workday nothing is in progress, so the frontier has no
        // boundary. When this pass itself crossed into the Workday, its start
        // is what is due.
        let now = observation.reading.wallTime
        let crossed = try M3NativeAskEpisode.current(observation.snapshot) == nil
            && !M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest, at: now, context: observation.audit.context)
        let due = try M3NativeTemporalFrontier.boundary(observation.snapshot, prior: observation.audit.latest, context: observation.audit.context)
            ?? (crossed ? observation.audit.origin.coverage.workday(at: now)?.startsAt : nil)
        if let due, due <= now {
            // R2-F2-C6 (K1): the same no-packet refusal on the due reconcile.
            let reconciled: M3NativeSessionOwner.Publication
            do { reconciled = try owner.reconcileGlobalEpisode(); try accept(reconciled) }
            catch M3NativeSessionError.missingCoverage where owner.unacknowledgedCommand == nil { exhaustCoverage(); return true }
            try requireRunning()
            // R2-F2-C7 (L1): a due publication that exhausted coverage is
            // terminal; return before any further observation.
            if reconciled.coverageExhausted { return true }
            guard let next = try globalObservation() else { return true }
            observation = next
        }
        return false
    }
    /// R2-F2-C7 (L1): the owner's forward observation. On a global lineage its
    /// no-packet missingCoverage means only that its own reading passed the
    /// horizon; that is the terminal state (nil means the caller returns).
    /// Every other failure still throws and blocks.
    private func globalObservation() throws -> M3NativeSessionOwner.AutomaticObservation? {
        do { return try owner.askObservation() }
        catch M3NativeSessionError.missingCoverage where owner.unacknowledgedCommand == nil { exhaustCoverage(); return nil }
    }

    private func processProtected() throws {
        try requireRunning()
        let initial = try nativeAudit(repository.loadSnapshot())
        guard initial.latest.lifecycleState?.mode == .interactive else { state = .noninteractive; return }
        try accept(owner.reconcileProtectedRest())
        try requireRunning()
        var observation = try owner.automaticObservation()
        if !automatic, observation.audit.context.restTrackingEnded(observation.snapshot, at: observation.reading.wallTime, coverage: observation.audit.origin.coverage) {
            state = observation.reading.wallTime >= observation.audit.origin.coverage.endsAt ? .needsCoverage : .noninteractive; return
        }
        if observation.audit.context.protection?.episode == nil,
           try M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest,
               at: observation.reading.wallTime, context: observation.audit.context) {
            let reminder = automatic
                ? try M3NativeAutomaticEpisode.reminder(observation.snapshot, audit: observation.audit, at: observation.reading.wallTime, generation: generation)
                : try M3NativeAskEpisode.reminder(observation.snapshot, audit: observation.audit, at: observation.reading.wallTime, generation: generation)
            if let reminder, reminder.headsUpAt <= observation.reading.wallTime {
                try accept(automatic ? owner.claimAutomaticHeadsUp(reminder) : owner.claimHeadsUp(reminder))
            }
        }
        while !queuedResults.isEmpty { try requireRunning(); try accept(owner.recordDeliveryResult(queuedResults.removeFirst())) }
        observation = try owner.automaticObservation()
        try requireRunning()
        if observation.reading.wallTime >= observation.audit.origin.coverage.endsAt {
            if let edge = try M3NativeTemporalFrontier.boundary(observation.snapshot,
                prior: observation.audit.latest, context: observation.audit.context), edge <= observation.reading.wallTime {
                // A final read can reach H after reconciliation. Consume its
                // owed terminal boundary before discarding the only wake.
                let terminal = try owner.reconcileProtectedRest()
                try accept(terminal); try requireRunning()
                let audit = try nativeAudit(terminal.snapshot)
                guard terminal.coverageExhausted, terminal.proof == nil,
                      M3NativeAskEpisode.current(terminal.snapshot) == nil,
                      try M3NativeAskEpisode.pending(terminal.snapshot)?.status != .awaitingDecision,
                      try M3NativeTemporalFrontier.boundary(terminal.snapshot,
                          prior: audit.latest, context: audit.context) == nil else { throw M3NativeSessionError.invalidAuthority }
            }
            state = .needsCoverage; return
        }
        if let token = try M3NativeProtectedRest.nextWake(observation.snapshot, audit: observation.audit,
            at: observation.reading.wallTime, generation: generation) { install(token, at: observation.reading.wallTime) }
        state = stopped ? .stopped : .ready
    }
    func protectedRestNow(_ token: M3NativeProtectedToken) throws {
        guard !processing, !stopped else { throw M3NativeSessionError.unsupportedMutation }
        processing = true; defer { processing = false; if stopped { state = .stopped } }
        invalidate(); try requireRunning()
        do { try accept(owner.protectedRestNow(token)); try requireRunning() }
        catch { state = refusedState(error); throw error }
        processing = false; process()
    }
    private func processAutomatic() throws {
        try requireRunning()
        let before = try repository.loadSnapshot()
        guard let beforeAudit = try M3NativeReceiptAuthority.audit(before) else { throw M3NativeSessionError.invalidAuthority }
        guard beforeAudit.latest.lifecycleState?.mode == .interactive else { state = .noninteractive; return }
        _ = try checkedReading()
        try accept(owner.reconcileAutomaticEpisode())
        try requireRunning()
        var observation = try owner.automaticObservation()
        try reconcileDueAutomatic(&observation)
        try requireRunning()
        if observation.reading.wallTime >= observation.audit.origin.coverage.endsAt { state = .needsCoverage; return }
        if try M3NativeAutomaticEpisode.normalIsCurrent(observation.snapshot, at: checkedReading().wallTime, context: observation.audit.context),
           let reminder = try M3NativeAutomaticEpisode.reminder(observation.snapshot, audit: observation.audit, at: checkedReading().wallTime, generation: generation),
           reminder.headsUpAt <= (try checkedReading()).wallTime {
            try accept(owner.claimAutomaticHeadsUp(reminder))
        }
        while !queuedResults.isEmpty {
            try requireRunning()
            try accept(owner.recordDeliveryResult(queuedResults.removeFirst()))
        }
        _ = try checkedReading()
        observation = try owner.automaticObservation()
        try reconcileDueAutomatic(&observation)
        try requireRunning()
        if observation.reading.wallTime >= observation.audit.origin.coverage.endsAt { state = .needsCoverage; return }
        if let token = try M3NativeAutomaticEpisode.nextWake(observation.snapshot, audit: observation.audit, at: observation.reading.wallTime, generation: generation) {
            install(token, at: observation.reading.wallTime)
        }
        state = stopped ? .stopped : .ready
    }
    private func reconcileDueAutomatic(_ observation: inout M3NativeSessionOwner.AutomaticObservation) throws {
        try requireRunning()
        let now = observation.reading.wallTime
        let edge = try M3NativeAutomaticEpisode.boundary(observation.snapshot, context: observation.audit.context)
        let due = edge.map { $0 <= now } ?? (observation.audit.origin.coverage.workday(at: now) != nil)
        if due {
            try accept(owner.reconcileAutomaticEpisode())
            try requireRunning()
            observation = try owner.automaticObservation()
        }
    }
    private func exhaustCoverage() {
        owner.withholdExecutionForCoverage()
        queuedLifecycle = false; queuedResults.removeAll()
        invalidate(); state = stopped ? .stopped : .needsCoverage
    }
    private func accept(_ publication: M3NativeSessionOwner.Publication) throws {
        lastReceipt = publication.receipt
        rememberWindowEffect(publication)
        try requireRunning()
        if publication.coverageExhausted { exhaustCoverage(); return }
        let events = publication.receipt?.effects.runtimeEvents ?? []
        if automatic || hasGlobalPolicy, let receipt = publication.receipt, events.contains(where: { event in
            event.payload.flatMap { try? M3NativeWire.decode(M3NativeDeliveryClaim.self, $0) }?.channel == .started
        }) {
            _ = try owner.acceptAutomaticACK(receipt, attachmentID: attachmentID) { try record(events) }
        } else { try record(events) }
    }
    private func record(_ events: [M3ActionEvent]) throws {
        for event in events where event.kind == M3NativeDeliveryClaim.eventKind {
            try requireRunning()
            _ = try owner.dispatchForRecording(event.eventID) { claim in
                // Owner qualification can synchronously stop this service on
                // its final read. The immutable claim/ACK remains committed.
                guard !stopped else { return }
                let result = recorder(claim)
                if !stopped, result.claimID == claim.claimID { queuedResults.append(result) }
            }
            try requireRunning()
        }
    }
    private func requireRunning() throws {
        guard !stopped else { throw M3NativeSessionError.unsupportedMutation }
    }
    private func checkedReading() throws -> ClockReading {
        try requireRunning()
        let reading = readClock()
        try requireRunning()
        return reading
    }
    private func nativeAudit(_ snapshot: M3DataSnapshot) throws -> M3NativeReceiptAuthority {
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot) else { throw M3NativeSessionError.invalidAuthority }
        return audit
    }
    /// Wakes due at or after this instant are not scheduled. The planner app
    /// sets it while a changed calendar waits for its safe point, so the run's
    /// own wakes cannot act on the replaced plan at that instant; the run is
    /// closed there instead. Changing it reschedules from the current state.
    private(set) var wakeCutoff: Date?
    /// Hands the run off at `instant`, a Rest's end where a changed plan takes
    /// over: its owner refuses every fresh command but the clean exit whose
    /// own reading has reached it, and its wakes are held from there.
    /// `following` a changed workday's end, the owner's instant moves with
    /// that end either way, as the held wakes do.
    func handOff(at instant: Date, following: Bool = false) {
        owner.handOff(at: instant, following: following)
        holdWakes(from: instant)
    }
    func holdWakes(from cutoff: Date?) {
        guard cutoff != wakeCutoff else { return }
        wakeCutoff = cutoff
        if !processing, !stopped, state == .ready { process() }
    }
    private func install(_ token: M3NativeAskWake, at now: Date) {
        guard !stopped, token.generation == generation else { return }
        if let wakeCutoff, token.at >= wakeCutoff { return }
        #if DEBUG
        RuntimeWakeTrace.note("producer install due=\(RuntimeWakeTrace.stamp(token.at)) observed=\(RuntimeWakeTrace.stamp(now)) kind=\(String(describing: token.kind)) at=\(RuntimeWakeTrace.stamp(Date()))")
        #endif
        nextWake = token
        ScheduledBoundaryTiming.note(.armed, planned: token.at, ["kind=\(token.kind)"])
        let scheduled = scheduler.scheduleBoundary(after: max(0, token.at.timeIntervalSince(now))) { [weak self] in await self?.wakeFired(token) }
        // An injected scheduler can synchronously stop/cancel while returning
        // its handle. It was not owned by stop() yet, so cancel it here.
        guard !stopped, token.generation == generation, nextWake == token else { scheduled.cancel(); return }
        wake = scheduled
    }
    #if DEBUG
    /// Replaces the run-loop turn between a Rest's early dismissal and its record.
    func setPresentationTurnForTesting(_ turn: @escaping @MainActor () async -> Void) { presentationTurn = turn }
    #endif
}
