import Foundation
import GentleLoopCore

struct M3NativeDayBoundaryToken: Equatable, Sendable {
    let generation: UInt64
    let authority: M3NativeDayBoundaryAuthority
    let edge: M3NativeDayBoundaryEdge
}

/// A bounded native execution producer. It is intentionally not wired into
/// ordinary bootstrap and never acquires an OS/process admission itself.
@MainActor
final class M3NativeDayBoundaryProducer {
    enum State: Equatable {
        case ready, needsCoverage, deferred(M3NativeDayBoundaryDeferral)
        case blocked(M3NativeDayBoundaryError), stopped
    }
    struct Publication: Equatable {
        let state: State
        let snapshot: M3DataSnapshot?
        let nextDeadline: M3NativeDayBoundaryToken?
        let hasUnacknowledgedOperation: Bool
    }

    private let repository: CoreDataM3DataRepository
    private let readClock: () -> ClockReading
    private let scheduler: any RuntimeWakeScheduling
    private let didChange: (() -> Void)?
    // The legacy cache is never entered for a native lineage. Native commits
    // use the injected session owner's single frozen root command instead.
    private let operationOwner = M3DayBoundaryOperationOwner()
    private let nativeSessionOwner: M3NativeSessionOwner?
    private var context: M3NativeDayBoundaryContext?
    private var wake: (any RuntimeWakeCancellation)?
    private var generation: UInt64 = 0
    private var stopped = false
    private var processing = false
    private var coalescedReconcile = false
    private(set) var publication = Publication(state: .deferred(.contextUnavailable),
        snapshot: nil, nextDeadline: nil, hasUnacknowledgedOperation: false)
    /// Diagnostic operation result only. Publication.snapshot is current authority.
    private(set) var lastCompletedReceipt: M3DayBoundaryReceipt?
    private(set) var lastNativeReceipt: M3NativeSessionReceipt?

    init(repository: CoreDataM3DataRepository, clock: @escaping () -> ClockReading,
         scheduler: any RuntimeWakeScheduling, didChange: (() -> Void)? = nil,
         nativeSessionOwner: M3NativeSessionOwner? = nil) {
        self.repository = repository
        readClock = clock
        self.scheduler = scheduler
        self.didChange = didChange
        self.nativeSessionOwner = nativeSessionOwner
    }

    var unacknowledgedCommand: M3DayBoundaryCommand? { operationOwner.unacknowledgedCommand }

    func reconcile(context next: M3NativeDayBoundaryContext) {
        if context != next { context = next; invalidateWake() }
        reconcile()
    }

    func reconcile() { process() }

    func contextDidChange(_ next: M3NativeDayBoundaryContext?) {
        context = next
        invalidateWake()
        process()
    }

    func clockDidChange() { invalidateWake(); process() }
    func authorityDidChange() { invalidateWake(); process() }
    func retry() { process(allowRetry: true) }

    func stop() {
        stopped = true
        invalidateWake()
        process()
    }

    func deadlineFired(_ token: M3NativeDayBoundaryToken) {
        guard !stopped, publication.nextDeadline == token, token.generation == generation else { return }
        invalidateWake()
        process(expectedAuthority: token.authority)
    }

    private func invalidateWake() {
        generation &+= 1
        wake?.cancel()
        wake = nil
    }

    /// Mutating work is synchronous. Only completion publication can call user
    /// code; reentrant signals coalesce into one non-notifying fresh-read pass.
    private func process(allowRetry: Bool = false, expectedAuthority: M3NativeDayBoundaryAuthority? = nil) {
        guard !processing else { coalescedReconcile = true; return }
        processing = true
        defer { processing = false }
        let before = publication
        run(allowRetry: allowRetry, expectedAuthority: expectedAuthority)
        if publication != before { didChange?() }
        if coalescedReconcile {
            coalescedReconcile = false
            run(allowRetry: false, expectedAuthority: nil)
        }
    }

    private func run(allowRetry: Bool, expectedAuthority: M3NativeDayBoundaryAuthority?) {
        guard !stopped else { finish(.stopped); return }
        guard let context else { finish(.deferred(.contextUnavailable)); return }
        do {
            let reading = readClock()
            let snapshot = try repository.loadSnapshot()
            if M3NativeWire.contains(snapshot) {
                try runNative(snapshot: snapshot, reading: reading, context: context,
                    allowRetry: allowRetry, expectedAuthority: expectedAuthority)
                return
            }
            let observed = try M3NativeDayBoundarySource.observe(snapshot: snapshot, reading: reading,
                storeURL: repository.storeURL, context: context)
            if let reason = observed.deferral {
                // A committed terminal close has no open predecessor on retry.
                // Only its exact retained canonical ACK may cross needsCoverage;
                // every normal/lifecycle/protection gate above still wins.
                guard reason == .needsCoverage, allowRetry,
                      operationOwner.unacknowledgedIntent == .closePredecessorOnly,
                      let pending = operationOwner.unacknowledgedCommand,
                      terminalCommandIsAdmitted(pending, context: context),
                      try hasDurableResult(pending, in: observed.snapshot) else {
                    finish(.deferred(reason), snapshot: observed.snapshot); return
                }
            }
            if let expectedAuthority, expectedAuthority != observed.authority {
                finish(.blocked(.authorityChanged), snapshot: observed.snapshot); return
            }
            if let pending = operationOwner.unacknowledgedCommand {
                guard allowRetry else {
                    finish(.blocked(.stalePendingQualification), snapshot: observed.snapshot); return
                }
                // Even an immutable retry must not newly execute after its
                // authorization/configuration or admitted horizon was revoked.
                guard pending.configuration == observed.authority.configuration,
                      pending.globalPolicy == context.policy.value,
                      pending.topology == context.topology, pending.retryDelay == context.retryDelay,
                      ((operationOwner.unacknowledgedIntent == .full
                        && pending.reading.wallTime >= context.coverage.startsAt
                        && pending.reading.wallTime < context.coverage.endsAt)
                       || (operationOwner.unacknowledgedIntent == .closePredecessorOnly
                           && terminalCommandIsAdmitted(pending, context: context))) else {
                    finish(.blocked(.stalePendingQualification), snapshot: observed.snapshot); return
                }
                // A retained command can mean rollback, not just lost ACK.
                // Only an exact canonical receipt permits historical replay;
                // an uncommitted opening must still be eligible at this reading.
                if try !hasDurableResult(pending, in: observed.snapshot),
                   !uncommittedEntryIsCurrent(pending, at: observed.reading.wallTime) {
                    finish(.blocked(.stalePendingQualification), snapshot: observed.snapshot); return
                }
            }
            var current = observed
            let replaying = operationOwner.hasUnacknowledgedOperation
            if replaying || observed.shouldAdvance {
                current = try advance(observed, context: context)
                if let reason = current.deferral { finish(.deferred(reason), snapshot: current.snapshot); return }
                // The old receipt may predate a now-due Workday edge. Only after
                // its ACK is recovered, prepare one new batch from the newly
                // qualified snapshot. This is bounded current-time reconcile,
                // not a retry loop or replay of missed intermediate days.
                if replaying && current.shouldAdvance {
                    current = try advance(current, context: context)
                    if let reason = current.deferral { finish(.deferred(reason), snapshot: current.snapshot); return }
                }
            }
            schedule(current)
        } catch let error as M3NativeDayBoundaryError {
            finish(.blocked(error))
        } catch let error as M3NativeSessionError {
            finish(.blocked(error == .expiredCommand ? .stalePendingQualification : .repositoryRejected))
        } catch let error as M3DataRepositoryError {
            finish(.blocked(error == .storeUnavailable ? .repositoryUnavailable : .repositoryRejected))
        } catch {
            finish(.blocked(.invalidEvidence))
        }
    }

    private func terminalCommandIsAdmitted(_ command: M3DayBoundaryCommand,
                                          context: M3NativeDayBoundaryContext) -> Bool {
        guard let workday = context.coverage.terminalWorkday,
              command.predecessorWorkday == workday, command.expectedExecutionID != nil,
              command.reading.wallTime >= workday.endsAt, !command.steps.isEmpty else { return false }
        return command.steps.allSatisfy { step in
            switch step {
            case let .actual(child):
                child.operationID == command.identities.closeActual && child.start == nil
            case let .ask(child):
                child.operationID == command.identities.closePending && child.openingActual == nil
                    && [.expireIdle, .closeAtTrackingEnd].contains(child.effect)
            }
        }
    }

    private func hasDurableResult(_ command: M3DayBoundaryCommand, in snapshot: M3DataSnapshot) throws -> Bool {
        let receipts = snapshot.actionReceipts.filter { $0.operationID == command.identities.boundary }
        guard receipts.count <= 1 else { throw M3NativeDayBoundaryError.invalidEvidence }
        guard let receipt = receipts.first else { return false }
        guard receipt.requestData == (try M3DayBoundaryAuthority(command: command).encodedRequest()) else {
            throw M3NativeDayBoundaryError.invalidEvidence
        }
        _ = try M3DayBoundaryAuthority.validatedResult(receipt: receipt, receipts: snapshot.actionReceipts,
            runtimeRevision: snapshot.runtime?.sessionRevision)
        return true
    }

    /// Native service-only integration: no scheduled wake or second retry
    /// cache is installed. The canonical session owner checkpoints every batch.
    private func runNative(snapshot: M3DataSnapshot, reading: ClockReading, context: M3NativeDayBoundaryContext,
                           allowRetry: Bool, expectedAuthority: M3NativeDayBoundaryAuthority?) throws {
        guard let owner = nativeSessionOwner else {
            finish(.deferred(.recoveryRequired), snapshot: snapshot); return
        }
        guard context.mode == .normalRunning, context.policy.value != nil else {
            let observation = try M3NativeDayBoundarySource.observe(snapshot: snapshot, reading: reading,
                storeURL: repository.storeURL, context: context)
            finish(.deferred(observation.deferral ?? .contextUnavailable), snapshot: snapshot); return
        }
        var publication: M3NativeSessionOwner.Publication
        if owner.unacknowledgedCommand != nil {
            guard allowRetry else { finish(.blocked(.stalePendingQualification), snapshot: snapshot); return }
            publication = try owner.retry()
            lastNativeReceipt = publication.receipt
        } else { publication = try owner.currentPublication() }
        let observed = try M3NativeDayBoundarySource.observe(snapshot: publication.snapshot, reading: reading,
            storeURL: repository.storeURL, context: context, runningProof: publication.proof)
        if let reason = observed.deferral { finish(.deferred(reason), snapshot: publication.snapshot); return }
        if let expectedAuthority, expectedAuthority != observed.authority {
            finish(.blocked(.authorityChanged), snapshot: publication.snapshot); return
        }
        if observed.shouldAdvance {
            publication = try owner.advanceAutomaticBoundary()
            lastNativeReceipt = publication.receipt
        }
        finish(publication.coverageExhausted ? .needsCoverage : .ready, snapshot: publication.snapshot)
    }

    private func uncommittedEntryIsCurrent(_ command: M3DayBoundaryCommand, at now: Date) -> Bool {
        guard now >= command.reading.wallTime else { return false }
        for step in command.steps {
            switch step {
            case let .actual(child) where child.start != nil:
                guard let context = child.runtimeContext,
                      context.coverageStartAt <= now, now < context.coverageEndAt else { return false }
                if let occurrence = context.boundOccurrence,
                   !(occurrence.startsAt <= now && now < occurrence.endsAt) { return false }
            case let .ask(child) where child.openingActual != nil:
                guard let workday = child.openingActual?.workdaySnapshot,
                      workday.startsAt <= now, now < workday.endsAt,
                      let details = child.replacementPending.askFirst,
                      details.occurrenceStartsAt <= now, now < details.occurrenceEndsAt else { return false }
            default: break // A close-only batch does not manufacture past entry.
            }
        }
        return true
    }

    private func advance(_ observation: M3NativeDayBoundaryObservation,
                         context: M3NativeDayBoundaryContext) throws -> M3NativeDayBoundaryObservation {
        lastCompletedReceipt = try operationOwner.advance(repository: repository,
            observedSnapshot: observation.snapshot, at: observation.reading,
            globalPolicy: context.policy.value!, topology: context.topology, retryDelay: context.retryDelay,
            intent: observation.intent)
        // A replay result is operation evidence; the read below is authority.
        return try M3NativeDayBoundarySource.observe(snapshot: repository.loadSnapshot(), reading: observation.reading,
            storeURL: repository.storeURL, context: context)
    }

    private func schedule(_ observation: M3NativeDayBoundaryObservation) {
        guard let edge = observation.nextEdge else {
            finish(.needsCoverage, snapshot: observation.snapshot); return
        }
        let existing = publication.nextDeadline
        if wake == nil || existing?.authority != observation.authority || existing?.edge != edge
            || existing?.generation != generation {
            invalidateWake()
            let token = M3NativeDayBoundaryToken(generation: generation, authority: observation.authority, edge: edge)
            wake = scheduler.schedule(after: edge.at.timeIntervalSince(observation.reading.wallTime)) { [weak self] in
                self?.deadlineFired(token)
            }
            publication = .init(state: .ready, snapshot: observation.snapshot,
                nextDeadline: token, hasUnacknowledgedOperation: operationOwner.hasUnacknowledgedOperation)
        } else {
            publication = .init(state: .ready, snapshot: observation.snapshot,
                nextDeadline: existing, hasUnacknowledgedOperation: operationOwner.hasUnacknowledgedOperation)
        }
    }

    private func finish(_ state: State, snapshot: M3DataSnapshot? = nil) {
        invalidateWake()
        publication = .init(state: state, snapshot: snapshot ?? publication.snapshot,
            nextDeadline: nil, hasUnacknowledgedOperation: nativeSessionOwner?.unacknowledgedCommand != nil
                || operationOwner.hasUnacknowledgedOperation)
    }
}
