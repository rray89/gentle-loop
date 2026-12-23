import Foundation
import GentleLoopCore

/// One typed runtime family; all durable children use the existing atomic
/// projection builders and the common ordered native transaction.
enum M3NativeGlobalEpisode {
    /// Immutable derived graph. Keeping the complete protected batch in one
    /// heap-owned result avoids stacking nested value copies during common
    /// replay on ordinary Swift concurrency workers. It conveys no capability.
    final class Result: Sendable {
        let snapshot: M3DataSnapshot
        let batch: M3NativeCompositionBatch
        let owners: [UUID]
        let points: [M3NativeRetiredPoint]
        let effects: M3NativeGlobalEffects
        let protected: M3NativeProtectedRest.Result?
        let policy: M3NativeExecutionPolicyEffects?
        let lifecycleChild: M3NativeLifecycleChild?
        let lifecycle: M3NativeLifecycleEffects?
        let extensionRecord: M3NativeRestExtension?
        init(snapshot: M3DataSnapshot, batch: M3NativeCompositionBatch, owners: [UUID],
             points: [M3NativeRetiredPoint], effects: M3NativeGlobalEffects,
             protected: M3NativeProtectedRest.Result? = nil,
             policy: M3NativeExecutionPolicyEffects? = nil,
             lifecycleChild: M3NativeLifecycleChild? = nil,
             lifecycle: M3NativeLifecycleEffects? = nil,
             extensionRecord: M3NativeRestExtension? = nil) {
            self.snapshot = snapshot; self.batch = batch; self.owners = owners
            self.points = points; self.effects = effects; self.protected = protected
            self.policy = policy; self.lifecycleChild = lifecycleChild
            self.lifecycle = lifecycle; self.extensionRecord = extensionRecord
        }
    }
    static func result(_ base: M3NativeAskEpisode.Builder, openings: [M3NativeValidatedOpening] = [],
                       protected value: M3NativeProtectedRest.Result? = nil) throws -> Result {
        var facts: [UUID: M3NativeValidatedOpening] = [:]
        for opening in base.openings + openings {
            guard facts[opening.actual.executionID].map({ $0 == opening }) ?? true else { throw M3NativeSessionError.invalidJournal }
            facts[opening.actual.executionID] = opening
        }
        return .init(snapshot: base.snapshot,
            batch: .init(steps: base.steps, prefixes: base.prefixes, children: base.children),
            owners: base.owners, points: base.points,
            effects: .init(profile: M3NativeGlobalEffects.profile, events: base.events,
                openings: facts.values.sorted { $0.actual.executionID.uuidString < $1.actual.executionID.uuidString },
                cleanup: value?.cleanup ?? value?.ask?.cleanup, lightConfirmation: base.lightConfirmation,
                pendingCloses: base.globalPendingCloses.isEmpty ? nil : base.globalPendingCloses),
            protected: value, extensionRecord: base.extensionRecord)
    }
    static func derive(_ operation: M3NativeGlobalOperation, command: M3NativeSessionCommand,
                       origin: M3NativeSessionOrigin, before: M3DataSnapshot,
                       prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext) throws -> Result {
        try context.requirePrefix(before, prior: prior)
        try M3NativeAskEpisode.requirePrivate(command, prior: prior)
        guard command.isGlobalEpisode, let policy = context.globalPolicy,
              prior.globalPolicy == policy, origin.domain == "isolated" else { throw M3NativeSessionError.invalidAuthority }
        if context.effectiveProtection != nil {
            let protectedOperation: M3NativeProtectedOperation
            switch operation {
            case .reconcile: protectedOperation = .reconcile
            case let .action(action): protectedOperation = .action(action)
            case let .restAction(action): protectedOperation = .restAction(action)
            case let .manual(intent): protectedOperation = .manual(intent)
            case let .restNow(token): protectedOperation = .restNow(token)
            case let .headsUp(token): protectedOperation = .headsUp(token)
            case let .deliveryResult(result): protectedOperation = .deliveryResult(result)
            }
            let value = try M3NativeProtectedRest.derive(protectedOperation, command: command,
                origin: origin, before: before, prior: prior, context: context)
            return .init(snapshot: value.snapshot, batch: value.batch, owners: value.owners, points: value.points,
                effects: .init(profile: M3NativeGlobalEffects.profile, events: value.effects.events,
                    openings: try M3NativeReceiptAuthority.openingFacts(.init(newActuals: [], closedActuals: [], retiredPoints: [], newLifecycle: [], children: [], revisionOwners: [], askEpisode: value.ask, automatic: value.automatic, protectedRest: value.effects)),
                    cleanup: value.cleanup ?? value.ask?.cleanup, lightConfirmation: value.ask?.lightConfirmation,
                    pendingCloses: value.globalPendingCloses,
                    recoveryRestExecutionID: try recoveryRest(command: command, origin: origin, before: before, prior: prior, context: context, after: value.snapshot)),
                protected: value, extensionRecord: value.extensionRecord)
        }
        var base = M3NativeAskEpisode.Builder(command: command, origin: origin, snapshot: before, prior: prior, context: context)
        var openings: [M3NativeValidatedOpening] = []
        switch operation {
        case .reconcile:
            // R2-F2: the lineage ended at its first tracked
            // Workday end; an ordinary reconcile never re-enters a later day.
            if context.globalTrackingEnded(before, at: base.now) { break }
            if let ext = context.active(before) {
                if base.now >= ext.effectiveEndAt { try base.currentTimeSync(closeAt: ext.effectiveEndAt) }
            } else if try M3NativeDecisionPolicy.mode(in: before, context: context, legacy: .ask) == .ask {
                let pending = try M3NativeAskEpisode.pending(before)
                let retry = pending?.askFirst.map { pending?.status == .awaitingDecision && $0.finalRetryAt == nil
                    && base.now >= $0.initialBoundary.addingTimeInterval(300) && base.now < $0.occurrenceEndsAt } ?? false
                if try (retry || !normalIsCurrent(before, at: base.now, context: context)) { try base.reconcile() }
            } else if try !normalIsCurrent(before, at: base.now, context: context) {
                var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: base, context: context)
                try automatic.reconcile(); base = automatic.base; openings = automatic.openings
            }
        case let .action(action):
            guard try normalIsCurrent(before, at: base.now, context: context) else { throw M3NativeSessionError.expiredCommand }
            try base.action(action)
        case let .restAction(action): try base.restAction(action)
        case let .manual(intent):
            guard try normalIsCurrent(before, at: base.now, context: context),
                  try M3NativeAskEpisode.pending(before)?.status != .awaitingDecision else { throw M3NativeSessionError.expiredCommand }
            var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: base, context: context)
            try automatic.manual(intent); base = automatic.base; openings = automatic.openings
        case let .headsUp(token):
            guard try normalIsCurrent(before, at: base.now, context: context) else { throw M3NativeSessionError.expiredCommand }
            try base.headsUp(token)
        case let .deliveryResult(value):
            guard try normalIsCurrent(before, at: base.now, context: context) else { throw M3NativeSessionError.expiredCommand }
            if let claim = try M3NativeAskEpisode.claims(before).first(where: { $0.claimID == value.claimID }), claim.channel == .started {
                guard claim.opening?.commitID == prior.command.frameID else { throw M3NativeSessionError.expiredCommand }
            }
            try base.deliveryResult(value)
        case .restNow: throw M3NativeSessionError.unsupportedMutation
        }
        return try result(base, openings: openings)
    }
    /// A canonical lifecycle-created source-wait opening grants one current-time
    /// recovery. Only its fresh typed reconciliation may request Rest on-screen.
    private static func recoveryRest(command: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
        before: M3DataSnapshot, prior: M3NativeSessionCommit,
        context: M3NativeReceiptAuthority.ReplayContext, after: M3DataSnapshot) throws -> UUID? {
        guard command.operation == .globalEpisode(.reconcile),
              context.recoverySync(in: before, prior: prior, origin: origin),
              try M3NativeAskEpisode.permitsCurrentSync(command: command, origin: origin, before: before, prior: prior, context: context),
              let actual = M3NativeAskEpisode.current(after), actual.kind == .rest,
              actual.startedAt == command.reading.wallTime,
              actual.executionID != M3NativeAskEpisode.current(before)?.executionID else { return nil }
        return actual.executionID
    }
    static func normalIsCurrent(_ snapshot: M3DataSnapshot, at now: Date,
                               context: M3NativeReceiptAuthority.ReplayContext) throws -> Bool {
        guard context.globalPolicy != nil else { throw M3NativeSessionError.invalidAuthority }
        if let pending = try M3NativeAskEpisode.pending(snapshot), pending.status == .awaitingDecision {
            try context.requireAskEpisode(pending)
        }
        if let actual = M3NativeAskEpisode.current(snapshot), let occurrenceID = actual.plannedOccurrenceID {
            guard let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == occurrenceID }) else { throw M3NativeSessionError.invalidJournal }
            try M3NativeDecisionPolicy.requireOccurrence(occurrence, in: snapshot)
        }
        return try M3NativeAskEpisode.normalIsCurrent(snapshot, at: now, context: context)
    }
    static func nextWake(_ snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority,
                         at now: Date, generation: UInt64) throws -> M3NativeAskWake? {
        guard audit.context.globalPolicy != nil, audit.latest.lifecycleState?.mode == .interactive,
              now < audit.origin.coverage.endsAt, !audit.context.globalTrackingEnded(snapshot, at: now) else { return nil }
        let candidate: M3NativeAskWake?
        if audit.context.protection != nil {
            candidate = try M3NativeProtectedRest.nextWake(snapshot, audit: audit, at: now, generation: generation)
        } else { candidate = try M3NativeAskEpisode.nextWake(snapshot, audit: audit, at: now, generation: generation) }
        var choices = [candidate].compactMap { $0 }
        if audit.context.globalPolicy?.mode == .automatic, audit.context.active(snapshot) == nil,
           audit.context.protection?.source?.latch == nil,
           let next = M3NativeAutomaticEpisode.nextOccurrence(snapshot, at: now),
           let workday = audit.origin.coverage.workday(at: next.startsAt) {
            try M3NativeDecisionPolicy.requireOccurrence(next, in: snapshot)
            let start = max(next.startsAt.addingTimeInterval(-5), max(M3NativeAutomaticEpisode.previousEnd(snapshot, for: next, context: audit.context) ?? .distantPast, workday.startsAt))
            if now < start, start < next.startsAt {
                choices.append(.init(generation: generation, commitID: audit.latest.command.frameID, at: start, kind: .countdown, reminder: nil))
            }
        }
        var value = choices.min { $0.at == $1.at ? $0.kind.rawValue < $1.kind.rawValue : $0.at < $1.at }
        value?.expectedPolicyGeneration = audit.context.policyGeneration
        return value
    }
}

extension M3NativeAskEpisode.Builder {
    /// Global entry never reads a per-block startPolicyOverride. The old B02
    /// helper is used only for its complete predecessor-only terminal closure.
    mutating func globalDayBoundary() throws {
        guard let policy = context.globalPolicy else { throw M3NativeSessionError.invalidAuthority }
        if let old = actual, now >= old.workdaySnapshot!.endsAt {
            guard let boundary = try M3DayBoundaryService.prepare(snapshot: snapshot, reading: command.reading,
                globalPolicy: policy.mode, topology: .asymmetric, retryDelay: .fiveMinutes,
                identities: command.boundaryIDs, intent: .closePredecessorOnly) else { throw M3NativeSessionError.unsupportedMutation }
            var receipts: [M3ActionReceipt] = []
            for step in boundary.steps {
                let receipt: M3ActionReceipt
                switch step {
                case let .actual(value): receipt = try apply(value, addStep: false)
                case let .ask(value): receipt = try apply(value, addStep: false)
                }
                let tagged = try M3DayBoundaryAuthority.tagging(receipt, owner: boundary.identities.boundary)
                children[children.count - 1] = tagged; receipts.append(tagged)
            }
            let tagged = Dictionary(uniqueKeysWithValues: receipts.map { ($0.operationID, $0) })
            snapshot = M3NativeReceiptAuthority.changing(snapshot, receipts: snapshot.actionReceipts.map { tagged[$0.operationID] ?? $0 })
            let authority = M3DayBoundaryAuthority(command: boundary)
            let receipt = M3ActionReceipt(operationID: boundary.identities.boundary, requestData: try authority.encodedRequest(), resultData: try M3NativeWire.encode(authority.result(from: receipts)))
            children.append(receipt); snapshot = M3NativeReceiptAuthority.changing(snapshot, receipts: snapshot.actionReceipts + [receipt])
            prefixes[receipt.operationID] = snapshot; steps.append(.boundary(boundary)); return
        }
        // R2-F2: no entry after tracking end, including in the same command
        // that closes a predecessor from the ended first Workday.
        guard actual == nil, !context.globalTrackingEnded(snapshot, at: now),
              M3NativeAskEpisode.current(before)?.workdaySnapshot.map({ now < $0.endsAt }) ?? true,
              let workday = origin.coverage.workday(at: now) else { return }
        let target = snapshot.plannedOccurrences.first { $0.dateKey == workday.localDayKey && $0.startsAt <= now && now < $0.endsAt }
        if let target {
            try M3NativeDecisionPolicy.requireOccurrence(target, in: snapshot)
            guard try !M3ScheduledRestResolution.hasFinalizedDecision(for: target.occurrenceID, in: snapshot.actionEvents),
                  !snapshot.actualIntervals.contains(where: { $0.plannedOccurrenceID == target.occurrenceID }) else { throw M3NativeSessionError.unsupportedMutation }
            if policy.mode == .askFirst { try offer(target) }
            else {
                var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: self, context: context)
                try automatic.transition(to: target.kind == .focus ? .focus : .rest, occurrence: target); try automatic.started()
                self = automatic.base; openings += automatic.openings
            }
        } else { try transition(to: .idle) }
    }
    mutating func closeAskBeforeAutomatic(_ pending: M3PendingPayload, successor: M3PlannedOccurrence) throws {
        try context.requireAskEpisode(pending)
        guard command.isGlobalEpisode || command.isExecutionPolicy,
              context.globalPolicy?.mode == .automatic, pending.status == .awaitingDecision,
              let details = pending.askFirst, let current = actual,
              current.kind == .focus, details.continuingFocusExecutionID == current.executionID,
              successor.kind == .rest, successor.startsAt == details.occurrenceEndsAt,
              prior.checkpoint.at <= successor.startsAt, successor.startsAt <= now, now < successor.endsAt else { throw M3NativeSessionError.invalidAuthority }
        try M3NativeDecisionPolicy.requireOccurrence(successor, in: snapshot)
        let replacement = M3PendingPayload(generationID: pending.generationID, occurrenceID: pending.occurrenceID,
            status: .closed, revision: pending.revision + 1, createdAt: pending.createdAt,
            updatedAt: successor.startsAt, askFirst: details)
        let outcome = M3AskFirstOutcomeEvent(generationID: pending.generationID, occurrenceID: pending.occurrenceID,
            kind: .missedNoResponse, initialBoundary: details.initialBoundary,
            resolvedAt: successor.startsAt, continuingFocusExecutionID: current.executionID)
        let operationID = id("global-pending-close"), eventID = id("global-pending-close-event"), outcomeID = id("global-pending-outcome-event")
        let child = M3NativeGlobalPendingClose(format: "m3-native-session-global-pending-close", operationID: operationID,
            parentOperationID: command.operationID, eventID: eventID, outcomeEventID: outcomeID,
            expected: pending, replacement: replacement, outcome: outcome, expectedSessionRevision: snapshot.runtime!.sessionRevision)
        let pendingEvent = M3ActionEvent(eventID: eventID, idempotencyKey: eventID, occurredAt: replacement.updatedAt,
            kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(replacement))
        let outcomeEvent = M3ActionEvent(eventID: outcomeID, idempotencyKey: outcomeID, occurredAt: replacement.updatedAt,
            kind: M3AskFirstOutcomeEvent.eventKind, payload: try M3NativeWire.encode(outcome))
        try context.deriveAskMutation(expected: pending, replacement: replacement, owner: operationID, creation: false, command: command)
        steps.append(.globalPendingClose(child)); globalPendingCloses.append(child)
        append(.init(operationID: operationID, requestData: try M3NativeWire.encode(child),
            resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: child.sessionRevision, eventID: child.eventID))), ownedEvents: [pendingEvent, outcomeEvent])
    }
}

extension M3NativeExecutionPolicy {
    static func derive(command: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                       before: M3DataSnapshot, prior: M3NativeSessionCommit,
                       context: M3NativeReceiptAuthority.ReplayContext) throws -> M3NativeGlobalEpisode.Result {
        guard case let .executionPolicy(change) = command.operation, origin.domain == "isolated",
              let lifecycle = prior.lifecycleState, let request = command.lifecycleRequest,
              request.registration == lifecycle.registration, command.settingsHandover == nil,
              command.reading.wallTime < origin.coverage.endsAt,
              M3NativeAskEpisode.current(before)?.workdaySnapshot.map({ command.reading.wallTime < $0.endsAt }) ?? true,
              // R2-F2-G1: replay itself refuses a save at or
              // after the tracking end, not only the live owner.
              !context.globalTrackingEnded(before, at: command.reading.wallTime) else { throw M3NativeSessionError.invalidAuthority }
        let bytes = before.runtime!.configuration
        if !context.hasAuthoredConfiguration {
            guard change.baselineConfiguration == bytes, M3NativeWire.digest(bytes) == origin.configurationDigest else { throw M3NativeSessionError.invalidJournal }
        } else { guard change.baselineConfiguration == nil else { throw M3NativeSessionError.invalidJournal } }
        guard let after = try successor(change, configuration: bytes, context: context) else { throw M3NativeSessionError.unsupportedMutation }
        var base = M3NativeAskEpisode.Builder(command: command, origin: origin, snapshot: before, prior: prior, context: context)
        var lifecycleChild: M3NativeLifecycleChild?, lifecycleEffects: M3NativeLifecycleEffects?
        let barriers = request.facts.filter { !$0.added.isEmpty || $0.interactivity == .unproved }
        if !request.facts.isEmpty || lifecycle.mode != .interactive {
            let value = try M3NativeLifecycleKernel.derive(command, origin: origin, before: before, prior: prior, context: context)
            let prefix = M3NativeReceiptAuthority.changing(before, actual: value.actual, lifecycle: value.lifecycle,
                revision: before.runtime!.sessionRevision + 1)
            let child = M3NativeLifecycleChild(format: "m3-native-session-lifecycle-child", version: 1,
                operationID: M3NativeWire.id(command.operationID, "lifecycle-child"), parentOperationID: command.operationID,
                requestDigest: try M3NativeWire.digest(command), beforeDigest: try M3NativeReceiptAuthority.stateDigest(before),
                afterDigest: try M3NativeReceiptAuthority.stateDigest(prefix))
            let receipt = M3ActionReceipt(operationID: child.operationID, requestData: try M3NativeWire.encode(child),
                resultData: try M3NativeWire.encode(M3NativeLifecycleChildResult(revision: prefix.runtime!.sessionRevision,
                    state: value.effects.state, activeExecutionID: prefix.runtime!.activeExecutionID)))
            base.snapshot = M3NativeReceiptAuthority.changing(prefix, receipts: prefix.actionReceipts + [receipt])
            base.steps.append(.lifecycle(child)); base.children.append(receipt); base.owners.append(child.operationID)
            base.prefixes[child.operationID] = base.snapshot; base.points = value.points
            lifecycleChild = child; lifecycleEffects = value.effects
        }
        let interactive = (lifecycleEffects?.state.mode ?? lifecycle.mode) == .interactive
        // A run's first policy save right after a startup that left the block
        // in progress to policy entry (policyEntryOccurrenceID) enters nothing
        // itself: the next reconcile enters that block under the saved
        // policy, as at a workday's start. Older journals never carry it.
        let leavesPolicyEntry = context.globalPolicy == nil && prior.command.policyEntryOccurrenceID != nil
            && M3NativeAskEpisode.current(before) == nil
        // Likewise right after a startup that skipped the block in progress
        // (reminders resumed inside it): while that block lasts the run stays
        // Idle, so the first save enters nothing. The pre-save legacy Ask
        // reconcile would refuse that block's policy (unsupportedMutation)
        // unless the block has its own Ask First override. Only that refused
        // case is left out, so every save an earlier build could commit
        // derives as before; and only skips marked skipHoldsAcrossReturns
        // are carried, so older journals replay unchanged.
        let skippedInProgress = context.globalPolicy == nil
            && M3NativeAskEpisode.current(before).map { $0.kind == .idle && $0.plannedOccurrenceID == nil } == true
            ? context.startupSkippedOccurrenceID.flatMap { id in
                before.plannedOccurrences.first {
                    $0.occurrenceID == id && $0.startsAt <= command.reading.wallTime && command.reading.wallTime < $0.endsAt
                }
            } : nil
        let reconciles = interactive && request.facts.isEmpty && !leavesPolicyEntry
        var protectedResult: M3NativeProtectedRest.Result?
        var openings: [M3NativeValidatedOpening] = []
        var cleanup: M3NativePendingCleanup?
        if let enrollment = context.effectiveProtection, let old = context.protection {
            guard let frontmost = command.frontmostRequest else { throw M3NativeSessionError.invalidAuthority }
            var builder = M3NativeProtectedRest.ProtectedBuilder(command: command, origin: origin, before: before,
                prior: prior, context: context, state: old, enrollment: enrollment)
            builder.base = base
            builder.state.source = try M3NativeProtectedRest.source(frontmost, command: command, enrollment: enrollment,
                prior: old.source, sessionID: lifecycle.sessionID, lifecycleFacts: request.facts, interactive: lifecycle.mode == .interactive)
            builder.state.waiting = !interactive || builder.state.source?.category == .unavailable
            builder.state.freshBootstrap = false; builder.state.bootstrapFrontier = nil
            if !barriers.isEmpty || !interactive {
                builder.state.source?.run = nil
                if let episode = builder.state.episode, let pending = try M3NativeAskEpisode.pending(builder.base.snapshot),
                   pending.status == .awaitingDecision, pending.generationID == episode.pendingGenerationID,
                   let value = try M3NativeAskEpisode.cleanup(command: command, prior: prior, snapshot: builder.base.snapshot) {
                    try builder.pending(pending, reason: .interrupted, episode: episode, at: value.boundary, interruptCause: value.classification)
                } else if let value = try M3NativeAskEpisode.cleanup(command: command, prior: prior, snapshot: builder.base.snapshot) {
                    try appendCleanup(value, to: &builder.base); builder.cleanup = value
                }
                builder.state.episode = nil
            }
            if builder.state != old { try builder.recordState("policy-prefix") }
            if reconciles { try builder.reconcile() }
            protectedResult = builder.result(); base = builder.base; openings = builder.openings; cleanup = builder.cleanup
        } else {
            guard command.frontmostRequest == nil else { throw M3NativeSessionError.invalidAuthority }
            if let value = try M3NativeAskEpisode.cleanup(command: command, prior: prior, snapshot: base.snapshot) {
                try appendCleanup(value, to: &base); cleanup = value
            }
            if reconciles {
                let mode = try M3NativeDecisionPolicy.mode(in: base.snapshot, context: context,
                    legacy: prior.automaticProfile == nil ? .ask : .automatic)
                if mode == .ask {
                    let keepsStartupSkip = try skippedInProgress.map { occurrence in
                        do { try M3NativeAskEpisode.requireAsk(occurrence, in: base.snapshot); return false }
                        catch M3NativeSessionError.unsupportedMutation { return true }
                    } ?? false
                    if !keepsStartupSkip { try base.reconcile() }
                }
                else {
                    var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: base, context: context)
                    try automatic.reconcile(); base = automatic.base; openings = automatic.openings
                }
            }
        }
        let state = M3NativeGlobalPolicyState(mode: change.mode, generation: command.operationID)
        let child = M3NativeExecutionPolicyChild(format: "m3-native-session-execution-policy-child", version: 1,
            operationID: M3NativeWire.id(command.operationID, "execution-policy-child"), parentOperationID: command.operationID,
            frameID: command.frameID, eventID: M3NativeWire.id(command.operationID, "execution-policy-event"),
            expectedSessionRevision: base.snapshot.runtime!.sessionRevision, expectedConfigurationRevision: change.expectedConfigurationRevision,
            beforeConfiguration: bytes, afterConfiguration: after, beforeDigest: M3NativeWire.digest(bytes), afterDigest: M3NativeWire.digest(after), reading: command.reading, state: state)
        let event = M3ActionEvent(eventID: child.eventID, idempotencyKey: child.eventID, occurredAt: command.reading.wallTime,
            kind: M3NativeExecutionPolicyChild.eventKind, payload: try M3NativeWire.encode(child))
        base.snapshot = M3NativeReceiptAuthority.changing(base.snapshot, configuration: after)
        base.steps.append(.executionPolicy(child))
        base.append(.init(operationID: child.operationID, requestData: try M3NativeWire.encode(child),
            resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: child.sessionRevision, eventID: child.eventID))), ownedEvents: [event])
        var result = try M3NativeGlobalEpisode.result(base, openings: openings, protected: protectedResult)
        result = .init(snapshot: result.snapshot, batch: result.batch, owners: result.owners, points: result.points,
            effects: .init(profile: result.effects.profile, events: result.effects.events, openings: result.effects.openings,
                cleanup: cleanup, lightConfirmation: result.effects.lightConfirmation, pendingCloses: result.effects.pendingCloses),
            protected: protectedResult, policy: .init(child: child), lifecycleChild: lifecycleChild,
            lifecycle: lifecycleEffects, extensionRecord: result.extensionRecord)
        return result
    }
    private static func appendCleanup(_ cleanup: M3NativePendingCleanup, to base: inout M3NativeAskEpisode.Builder) throws {
        let event = M3ActionEvent(eventID: cleanup.eventID, idempotencyKey: cleanup.eventID, occurredAt: cleanup.boundary,
            kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(cleanup.replacement))
        if base.context.globalPolicy != nil {
            try base.context.deriveAskMutation(expected: cleanup.expected, replacement: cleanup.replacement,
                owner: cleanup.operationID, creation: false, command: base.command)
        }
        base.steps.append(.cleanup(cleanup))
        base.append(.init(operationID: cleanup.operationID, requestData: try M3NativeWire.encode(cleanup),
            resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: cleanup.sessionRevision, eventID: cleanup.eventID))), ownedEvents: [event])
    }
}
