import Foundation
import GentleLoopCore

/// A value token, never a source, process or execution capability.
struct M3NativePendingToken: Codable, Equatable, Sendable {
    let generationID: UUID
    let occurrenceID: UUID
    let revision: Int
    var expectedSettingsGeneration: UUID? = nil
    var expectedPolicyGeneration: UUID? = nil
    init(_ pending: M3PendingPayload, settingsGeneration: UUID? = nil, policyGeneration: UUID? = nil) {
        expectedSettingsGeneration = settingsGeneration
        expectedPolicyGeneration = policyGeneration
        generationID = pending.generationID; occurrenceID = pending.occurrenceID; revision = pending.revision
    }
}

enum M3NativePendingAction: Codable, Equatable, Sendable {
    case start(M3NativePendingToken), skip(M3NativePendingToken), hide(M3NativePendingToken)
    case restNow(M3NativePendingToken)
    var token: M3NativePendingToken {
        switch self { case let .start(t), let .skip(t), let .hide(t), let .restNow(t): t }
    }
}

enum M3NativeAskOperation: Codable, Equatable, Sendable {
    case reconcile
    case action(M3NativePendingAction)
    case restAction(M3NativeAskRestAction)
    case headsUp(M3NativeReminderToken)
    case deliveryResult(M3NativeDeliveryResult)
}

struct M3NativeReminderToken: Codable, Equatable, Sendable {
    let lineageID: UUID
    let commitID: UUID
    let occurrenceID: UUID
    let planRevision: Int
    let headsUpAt: Date
    let startsAt: Date
    var expectedSettingsGeneration: UUID? = nil
    var expectedPolicyGeneration: UUID? = nil
}

enum M3NativeDeliveryChannel: String, Codable, Equatable, Sendable { case headsUp, finalRetry, started, delayed, card }
struct M3NativeDeliveryClaim: Codable, Equatable, Sendable {
    static let eventKind = "m3.native-ask.delivery-claim.v1"
    let claimID: UUID
    let parentOperationID: UUID
    let lineageID: UUID
    let channel: M3NativeDeliveryChannel
    let occurrenceID: UUID
    let planRevision: Int
    let pendingGenerationID: UUID?
    let at: Date
    let eligibleUntil: Date
    let lifecycleEpoch: UInt64
    let lifecycleRegistrationID: UUID
    var opening: M3NativeStartedOpening? = nil
    var protectedEpisodeGenerationID: UUID? = nil
    var protectedCycle: Int? = nil
    var protectedRevision: Int? = nil
    var expectedSettingsGeneration: UUID? = nil
    var expectedPolicyGeneration: UUID? = nil
}
struct M3NativeDeliveryResult: Codable, Equatable, Sendable {
    static let eventKind = "m3.native-ask.delivery-result.v1"
    let claimID: UUID
    enum Notification: String, Codable, Equatable, Sendable { case accepted, denied, permissionNotRequested, failed }
    enum Companion: String, Codable, Equatable, Sendable { case recorded, unavailable, suppressed }
    let notification: Notification
    let companion: Companion
}

/// Only a canonical native lifecycle/clean/recovery root can derive this child.
/// No public cleanup flag or reason is accepted by an execution owner.
struct M3NativePendingCleanup: Codable, Equatable, Sendable {
    let format: String
    let operationID: UUID
    let parentOperationID: UUID
    let eventID: UUID
    let expected: M3PendingPayload
    let replacement: M3PendingPayload
    let expectedSessionRevision: Int
    enum Cause: String, Codable, Equatable, Sendable { case away, unavailable, unknown }
    let classification: Cause
    let boundary: Date
    var sessionRevision: Int { expectedSessionRevision + 1 }
}

struct M3NativeAskEffects: Codable, Equatable, Sendable {
    let profile: String
    let events: [M3ActionEvent]
    var cleanup: M3NativePendingCleanup? = nil
    var lightConfirmation: M3NativeLightConfirmation? = nil
    var openings: [M3NativeValidatedOpening]? = nil
}

/// A bound value directive for a future presentation consumer. It is neither
/// an actionable Pending nor evidence that any confirmation was displayed.
struct M3NativeLightConfirmation: Codable, Equatable, Sendable {
    let parentOperationID: UUID
    let executionID: UUID
    let occurrenceID: UUID
    let planRevision: Int
    let kind: M3ActualKind
    let at: Date
}

enum M3NativeAskStep: Equatable, Sendable {
    case actual(M3ActualTransition)
    case ask(M3AskFirstTransitionCommand)
    case boundary(M3DayBoundaryCommand)
    case cleanup(M3NativePendingCleanup)
    case diagnostic(M3NativeDiagnosticChild)
    case scheduledEnd(M3NativeScheduledEnd)
    case protectedPending(M3NativeProtectedPending)
    case lifecycle(M3NativeLifecycleChild)
    case protectedBase(M3NativeProtectedBaseChild)
    case protectedSettings(M3NativeProtectedSettingsChild)
    case executionPolicy(M3NativeExecutionPolicyChild)
    case globalPendingClose(M3NativeGlobalPendingClose)
    var operationID: UUID {
        switch self {
        case let .actual(t): t.operationID
        case let .ask(c): c.operationID
        case let .boundary(b): b.identities.boundary
        case let .cleanup(c): c.operationID
        case let .diagnostic(c): c.operationID
        case let .scheduledEnd(c): c.operationID
        case let .protectedPending(c): c.operationID
        case let .lifecycle(c): c.operationID
        case let .protectedBase(c): c.operationID
        case let .protectedSettings(c): c.operationID
        case let .executionPolicy(c): c.operationID
        case let .globalPendingClose(c): c.operationID
        }
    }
}

/// A late reconciliation closes the saved end without backdating a new
/// execution. This exact native child has no standalone mutation API.
struct M3NativeScheduledEnd: Codable, Equatable, Sendable {
    let format: String
    let operationID: UUID
    let parentOperationID: UUID
    let expected: M3ActualInterval
    let at: Date
    let expectedRevision: Int
}

struct M3NativeDiagnosticChild: Codable, Equatable, Sendable {
    let format: String
    let operationID: UUID
    let parentOperationID: UUID
    let expectedRevision: Int
    let event: M3ActionEvent
}
struct M3NativeDiagnosticReceipt: Codable, Equatable, Sendable {
    let sessionRevision: Int
    let eventID: UUID
}

/// Pure production rules behind an isolated-only native root. This module
/// cannot acquire admission, observe the OS, schedule work or emit a UI effect.
enum M3NativeAskEpisode {
    static let profile = "isolated-explicit-ask-asymmetric-five-minutes-v1"
    static let eventKinds = [M3PendingPayload.eventKind, M3AskFirstOutcomeEvent.eventKind,
        M3NativeDeliveryClaim.eventKind, M3NativeDeliveryResult.eventKind]

    struct Result: Sendable {
        let snapshot: M3DataSnapshot
        let steps: [M3NativeAskStep]
        let prefixes: [UUID: M3DataSnapshot]
        let children: [M3ActionReceipt]
        let revisionOwners: [UUID]
        let points: [M3NativeRetiredPoint]
        let effects: M3NativeAskEffects
        var extensionRecord: M3NativeRestExtension? = nil
        var batch: M3NativeCompositionBatch { .init(steps: steps, prefixes: prefixes, children: children) }
    }

    static func requirePrivate(_ c: M3NativeSessionCommand, prior: M3NativeSessionCommit?) throws {
        guard c.domain == "isolated", let state = prior?.lifecycleState, state.mode == .interactive,
              let request = c.lifecycleRequest, request.registration == state.registration,
              request.facts.isEmpty, request.epoch == state.epoch else {
            throw M3NativeSessionError.invalidAuthority
        }
    }

    static func pending(_ snapshot: M3DataSnapshot) throws -> M3PendingPayload? {
        try M3PendingPayload.current(in: snapshot.actionEvents)
    }
    static func current(_ snapshot: M3DataSnapshot) -> M3ActualInterval? {
        snapshot.actualIntervals.first { $0.endedAt == nil }
    }
    static func claims(_ snapshot: M3DataSnapshot) throws -> [M3NativeDeliveryClaim] {
        try snapshot.actionEvents.filter { $0.kind == M3NativeDeliveryClaim.eventKind }.map {
            guard let payload = $0.payload else { throw M3NativeSessionError.invalidJournal }
            return try M3NativeWire.decode(M3NativeDeliveryClaim.self, payload)
        }
    }
    static func requireAsk(_ occurrence: M3PlannedOccurrence, in snapshot: M3DataSnapshot) throws {
        guard let plan = try M3NativeReceiptAuthority.plans(snapshot, keepingLocks: true).first(where: {
            $0.date.storageKey == occurrence.dateKey
        }), plan.revision == occurrence.planRevision,
            plan.blocks.first(where: { $0.id == occurrence.occurrenceID })?.startPolicyOverride == .askFirst else {
            throw M3NativeSessionError.unsupportedMutation
        }
    }

    /// A skipped Focus is eligible only through this exact episode's next
    /// boundary; it never licenses another occurrence's entry policy.
    static func skippedContinuation(_ snapshot: M3DataSnapshot) throws -> M3AskFirstPendingDetails? {
        guard let actual = current(snapshot), actual.kind == .focus,
              let p = try pending(snapshot), p.status == .closed,
              let d = p.askFirst, d.continuingFocusExecutionID == actual.executionID,
              try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).contains(where: {
                  $0.1.generationID == p.generationID && $0.1.occurrenceID == p.occurrenceID && $0.1.kind == .skipped
              }) else { return nil }
        return d
    }

    static func normalIsCurrent(_ snapshot: M3DataSnapshot, at now: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Bool {
        if let ext = context.active(snapshot) { return now < ext.effectiveEndAt }
        if let p = try pending(snapshot), p.status == .awaitingDecision, let d = p.askFirst,
           d.continuingFocusExecutionID == nil {
            return current(snapshot)?.kind == .idle && now < d.occurrenceEndsAt
                && now < current(snapshot)!.workdaySnapshot!.endsAt
        }
        if let p = try pending(snapshot), p.status == .awaitingDecision,
           let d = p.askFirst, let a = current(snapshot), a.kind == .focus,
           d.continuingFocusExecutionID == a.executionID {
            let boundary = snapshot.plannedOccurrences.filter {
                $0.dateKey == a.workdaySnapshot?.localDayKey && $0.startsAt >= d.occurrenceEndsAt
            }.map(\.startsAt).min() ?? a.workdaySnapshot!.endsAt
            // E ends action eligibility, not the deliberately continuing Focus.
            return now < min(boundary, a.workdaySnapshot!.endsAt)
        }
        if let d = try skippedContinuation(snapshot) { return now < d.occurrenceEndsAt }
        if let a = current(snapshot) {
            guard let w = a.workdaySnapshot, now < w.endsAt else { return false }
            if let id = a.plannedOccurrenceID,
               let o = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }) {
                return now < o.endsAt
            }
            if let boundary = try executionBoundary(snapshot, context: context), now >= boundary { return false }
        } else {
            if try M3NativeCoverage.capture(snapshot, at: now).workday(at: now) != nil { return false }
        }
        if let p = try pending(snapshot), p.status == .awaitingDecision,
           let d = p.askFirst, d.continuingFocusExecutionID == nil, now >= d.occurrenceEndsAt { return false }
        return true
    }

    /// Exact closure boundary for an enrolled interactive state. Lifecycle
    /// source facts can arrive after this edge; the intervening tracked gap
    /// must remain Unknown instead of extending expired execution.
    static func executionBoundary(_ snapshot: M3DataSnapshot, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Date? {
        if let ext = context.active(snapshot) { return ext.effectiveEndAt }
        guard let a = current(snapshot), let w = a.workdaySnapshot else { return nil }
        if let p = try pending(snapshot), p.status == .awaitingDecision, let d = p.askFirst {
            if d.continuingFocusExecutionID == a.executionID {
                return min(w.endsAt, snapshot.plannedOccurrences.filter {
                    $0.dateKey == w.localDayKey && $0.startsAt >= d.occurrenceEndsAt
                }.map(\.startsAt).min() ?? w.endsAt)
            }
            return min(w.endsAt, d.occurrenceEndsAt)
        }
        if let d = try skippedContinuation(snapshot) { return min(w.endsAt, d.occurrenceEndsAt) }
        if let id = a.plannedOccurrenceID, let o = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }) {
            return min(w.endsAt, o.endsAt)
        }
        if let end = context.opening(a.executionID)?.temporaryEnd { return min(end, w.endsAt) }
        return try idleFrontier(snapshot, actual: a, workday: w)
    }

    /// Only an exact resolved Idle episode advances the original Idle's
    /// frontier. Cleanup, Start and unrelated outcomes grant no such progress.
    static func idleFrontier(_ snapshot: M3DataSnapshot, actual: M3ActualInterval,
                             workday: M3WorkdaySnapshot) throws -> Date {
        var handled = Set<UUID>()
        if actual.kind == .idle {
            let outcomes = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).map(\.1)
            for (_, p) in try M3PendingPayload.all(in: snapshot.actionEvents) {
                guard p.status == .closed, p.createdAt >= actual.startedAt, let d = p.askFirst,
                      d.continuingFocusExecutionID == nil,
                      let o = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == p.occurrenceID }),
                      o.dateKey == workday.localDayKey, o.planRevision == d.planRevision,
                      o.startsAt == d.occurrenceStartsAt, o.endsAt == d.occurrenceEndsAt,
                      outcomes.contains(where: {
                          $0.generationID == p.generationID && $0.occurrenceID == p.occurrenceID
                            && $0.continuingFocusExecutionID == nil && $0.initialBoundary == d.initialBoundary
                            && $0.resolvedAt == p.updatedAt && ($0.kind == .skipped || $0.kind == .expiredNoResponse)
                      }) else { continue }
                handled.insert(p.occurrenceID)
            }
        }
        return min(workday.endsAt, snapshot.plannedOccurrences.filter {
            $0.dateKey == workday.localDayKey && $0.startsAt > actual.startedAt && !handled.contains($0.occurrenceID)
        }.map(\.startsAt).min() ?? workday.endsAt)
    }

    /// No execution consent or ordinary proof is issued in a missed Focus
    /// gap. This value selects only a future reconciliation of the still
    /// unresolved exact episode, within its existing finite saved coverage.
    static func continuingReconciliationEdge(_ snapshot: M3DataSnapshot, at now: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Date? {
        guard let a = current(snapshot), a.kind == .focus, let w = a.workdaySnapshot,
              let p = try pending(snapshot), p.status == .awaitingDecision, let d = p.askFirst,
              d.targetKind == .rest, d.continuingFocusExecutionID == a.executionID else { return nil }
        let successors = snapshot.plannedOccurrences.filter {
            $0.dateKey == w.localDayKey && $0.startsAt >= d.occurrenceEndsAt
        }.sorted { $0.startsAt < $1.startsAt }
        // Every crossed successor remains policy-qualified, even if it was
        // wholly unobserved. Unsupported input cannot be skipped for a later D.
        for o in successors where o.startsAt <= now { try M3NativeDecisionPolicy.requireAsk(o, in: snapshot, context: context) }
        if let current = successors.first(where: { $0.startsAt <= now && now < $0.endsAt }) {
            if current.kind == .focus || current.startsAt == d.occurrenceEndsAt { return current.startsAt }
        }
        if let next = successors.first(where: { $0.kind == .focus && $0.startsAt > now }) {
            // Qualify the entire prefix rather than jumping over an unsupported
            // Rest or Focus to create a wake for a later supported occurrence.
            for o in successors where o.startsAt <= next.startsAt { try M3NativeDecisionPolicy.requireAsk(o, in: snapshot, context: context) }
            return min(next.startsAt, w.endsAt)
        }
        for o in successors { try M3NativeDecisionPolicy.requireAsk(o, in: snapshot, context: context) }
        return w.endsAt
    }

    static func requireCrossedContinuingSuccessors(_ snapshot: M3DataSnapshot,
                                                  details: M3AskFirstPendingDetails, at now: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws {
        guard let w = current(snapshot)?.workdaySnapshot else { throw M3NativeSessionError.invalidJournal }
        for o in snapshot.plannedOccurrences where o.dateKey == w.localDayKey
            && o.startsAt >= details.occurrenceEndsAt && o.startsAt <= now {
            try M3NativeDecisionPolicy.requireAsk(o, in: snapshot, context: context)
        }
    }

    static func reminder(_ snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority,
                         at now: Date, generation: UInt64) throws -> M3NativeReminderToken? {
        guard audit.latest.lifecycleState?.mode == .interactive, audit.context.active(snapshot) == nil else { return nil }
        var delivered = Set(try claims(snapshot).filter { $0.channel == .headsUp }.map {
            M3DeadlineDeduplicationKey(occurrenceID: $0.occurrenceID, planRevision: $0.planRevision)
        })
        // An observed late wake can still claim only its strict-before-T
        // window. Past occurrences are excluded without inventing deliveries.
        delivered.formUnion(snapshot.plannedOccurrences.filter { $0.startsAt <= max(now, audit.context.closureCut(for: $0) ?? .distantPast) }.map {
            M3DeadlineDeduplicationKey(occurrenceID: $0.occurrenceID, planRevision: $0.planRevision)
        })
        let candidates = try audit.origin.coverage.days.compactMap { day -> M3NextDeadline? in
            guard let w = day.workday, let revision = day.occurrences.first?.planRevision else { return nil }
            guard let candidate = M3DeadlineSource.nextDeadline(in: .init(planRevision: revision,
                occurrences: day.occurrences, workdays: [w], currentState: current(snapshot)?.kind,
                availability: .activeUnlocked, applicationState: .background, generation: generation),
                after: min(now, w.startsAt.addingTimeInterval(-0.001)), excluding: delivered) else { return nil }
            do { try M3NativeDecisionPolicy.requireAsk(candidate.occurrence, in: snapshot, context: audit.context) }
            catch M3NativeSessionError.unsupportedMutation { return nil }
            return candidate
        }
        guard let d = candidates.min(by: { $0.deliveryAt < $1.deliveryAt }) else { return nil }
        return .init(lineageID: audit.origin.lineageID, commitID: audit.latest.command.frameID,
            occurrenceID: d.identity.occurrenceID, planRevision: d.identity.planRevision,
            headsUpAt: max(d.deliveryAt, audit.context.closureCut(for: d.occurrence) ?? .distantPast), startsAt: d.occurrenceStartsAt, expectedSettingsGeneration: audit.context.settingsGeneration, expectedPolicyGeneration: audit.context.policyGeneration)
    }
}
