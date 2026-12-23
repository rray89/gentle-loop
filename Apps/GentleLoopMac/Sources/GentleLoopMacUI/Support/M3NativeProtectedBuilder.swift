import Foundation
import GentleLoopCore

extension M3NativeProtectedRest {
    static func derive(_ operation: M3NativeProtectedOperation, command: M3NativeSessionCommand,
                       origin: M3NativeSessionOrigin, before: M3DataSnapshot, prior: M3NativeSessionCommit,
                       context: M3NativeReceiptAuthority.ReplayContext) throws -> Result {
        try context.requirePrefix(before, prior: prior)
        guard let enrollment = context.effectiveProtection, let previous = context.protection,
              let lifecycle = prior.lifecycleState, lifecycle.mode == .interactive,
              command.lifecycleRequest?.facts.isEmpty == true,
              command.lifecycleRequest?.registration == lifecycle.registration,
              command.protectedEnrollment == origin.protectedEnrollment, let request = command.frontmostRequest else {
            throw M3NativeSessionError.invalidAuthority
        }
        let firstBaseline = request.facts.first?.baseline == true
        if firstBaseline, previous.freshBootstrap {
            if let edge = previous.bootstrapFrontier, command.reading.wallTime >= edge {
                throw M3NativeSessionError.expiredCommand
            }
        }
        let from = min(prior.checkpoint.at, M3NativeAskEpisode.current(before)?.startedAt ?? prior.checkpoint.at)
        try qualifyPolicies(before, enrollment: enrollment, from: from, through: command.reading.wallTime, context: context)
        var b = ProtectedBuilder(command: command, origin: origin, before: before, prior: prior,
            context: context, state: previous, enrollment: enrollment)
        b.state.source = try source(request, command: command, enrollment: enrollment,
            prior: previous.source, sessionID: lifecycle.sessionID)
        b.state.waiting = b.state.source?.category == .unavailable
        b.state.freshBootstrap = false
        b.state.bootstrapFrontier = nil
        if b.state != previous { try b.recordState("source") }
        if case let .headsUp(token) = operation {
            guard context.globalPolicy != nil, b.state == previous, !b.state.waiting else { throw M3NativeSessionError.expiredCommand }
            try b.base.headsUp(token)
        } else if case let .manual(intent) = operation {
            guard context.globalPolicy != nil, b.state == previous, !b.state.waiting else { throw M3NativeSessionError.expiredCommand }
            if intent == .manualRest, let episode = b.state.episode { try b.start(episode, manual: true) }
            else {
                guard try M3NativeAskEpisode.pending(b.base.snapshot)?.status != .awaitingDecision else { throw M3NativeSessionError.unsupportedMutation }
                var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: b.base, context: context)
                try automatic.manual(intent); b.base = automatic.base; b.openings += automatic.openings
                if b.state.episode != nil { b.state.episode = nil; try b.recordState("manual-finalized") }
            }
        } else if case let .deliveryResult(result) = operation {
            guard let claim = try M3NativeAskEpisode.claims(before).first(where: { $0.claimID == result.claimID }),
                  context.allows(claim, in: before), b.state == previous else { throw M3NativeSessionError.expiredCommand }
            try b.base.deliveryResult(result)
        } else if case let .action(action) = operation {
            guard action.token.expectedSettingsGeneration == context.settingsGeneration, action.token.expectedPolicyGeneration == context.policyGeneration, b.state == previous, !b.state.waiting else { throw M3NativeSessionError.expiredCommand }
            if let episode = b.state.episode {
                guard episode.pendingGenerationID == action.token.generationID else { throw M3NativeSessionError.expiredCommand }
                if case .restNow = action { try b.start(episode, manual: true) }
                else {
                    guard !b.blocked, episode.asking else { throw M3NativeSessionError.expiredCommand }
                    try b.base.action(action)
                    if case .hide = action {} else { b.state.episode = nil; try b.recordState("action-finalized") }
                }
            } else { try b.base.action(action) }
        } else if case let .restAction(action) = operation {
            guard (context.globalPolicy != nil || enrollment.mode == .ask), b.state == previous, !b.state.waiting,
                  b.state.episode == nil else { throw M3NativeSessionError.expiredCommand }
            try b.base.restAction(action); b.openings += b.base.openings
        } else if case let .restNow(token) = operation {
            guard let episode = b.state.episode, token == M3NativeProtectedToken(episode, settingsGeneration: context.settingsGeneration, policyGeneration: context.policyGeneration),
                  !b.state.waiting, episode.occurrence.startsAt <= b.now, b.now < episode.occurrence.endsAt else {
                throw M3NativeSessionError.expiredCommand
            }
            try b.start(episode, manual: true)
        } else if !context.globalTrackingEnded(b.base.snapshot, at: b.now) {
            // R2-F2: after saved global tracking end only the source facts above apply.
            try b.reconcile()
        }
        try requireWinners(b.base.snapshot, context: context)
        return b.result()
    }

    struct ProtectedBuilder {
        var base: M3NativeAskEpisode.Builder
        let context: M3NativeReceiptAuthority.ReplayContext
        var enrollment: M3NativeEffectiveProtectedAuthority
        var state: M3NativeProtectedState
        var openings: [M3NativeValidatedOpening] = []
        var pendingChanges: [M3NativeProtectedPending] = []
        var cleanup: M3NativePendingCleanup?
        init(command: M3NativeSessionCommand, origin: M3NativeSessionOrigin, before: M3DataSnapshot,
             prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext,
             state: M3NativeProtectedState, enrollment: M3NativeEffectiveProtectedAuthority) {
            base = .init(command: command, origin: origin, snapshot: before, prior: prior, context: context)
            self.context = context; self.state = state; self.enrollment = enrollment
        }
        var now: Date { base.now }
        var blocked: Bool { state.source?.latch != nil }
        var decisionMode: M3NativeProtectedMode {
            get throws { try M3NativeDecisionPolicy.mode(in: base.snapshot, context: base.context, legacy: enrollment.mode) }
        }
        func result() -> Result {
            .init(snapshot: base.snapshot, batch: .init(steps: base.steps, prefixes: base.prefixes, children: base.children),
                owners: base.owners, points: base.points,
                effects: .init(state: state, events: base.events, openings: openings, pendingChanges: pendingChanges),
                automatic: enrollment.mode == .automatic ? .init(profile: enrollment.profile, events: base.events, openings: openings) : nil,
                ask: enrollment.mode == .ask ? .init(profile: enrollment.profile, events: base.events, cleanup: cleanup, openings: base.openings.isEmpty ? nil : base.openings) : nil, extensionRecord: base.extensionRecord, globalPendingCloses: base.globalPendingCloses.isEmpty ? nil : base.globalPendingCloses, cleanup: cleanup)
        }
        mutating func recordState(_ label: String) throws {
            let eventID = base.id("protected-" + label), childID = base.id("protected-state-child")
            let record = M3NativeProtectedRecord(format: "m3-native-protected-rest-state", parentOperationID: base.command.operationID,
                state: state, requestDigest: try M3NativeWire.digest(base.command))
            try base.diagnostic(.init(eventID: eventID, idempotencyKey: eventID, occurredAt: now,
                kind: stateKind, payload: try M3NativeWire.encode(record)), childID: childID)
        }
        mutating func pending(_ expected: M3PendingPayload, reason: M3NativeProtectedPending.Reason,
                              episode: M3NativeProtectedEpisode, at: Date? = nil,
                              restoring: M3AskFirstPendingDetails? = nil,
                              interruptCause: M3NativePendingCleanup.Cause? = nil) throws {
            let instant = at ?? now
            guard expected.status == .awaitingDecision, let details = expected.askFirst,
                  expected.occurrenceID == episode.occurrence.occurrenceID,
                  expected.generationID == episode.pendingGenerationID, instant >= expected.updatedAt,
                  try (base.prior.askProfile == M3NativeAskEpisode.profile || context.globalPolicy != nil || decisionMode == .ask) else {
                throw M3NativeSessionError.invalidAuthority
            }
            let hidden = M3AskFirstPendingDetails(topology: details.topology, targetKind: details.targetKind,
                planRevision: details.planRevision, occurrenceStartsAt: details.occurrenceStartsAt,
                occurrenceEndsAt: details.occurrenceEndsAt, initialBoundary: details.initialBoundary,
                retryDelay: details.retryDelay, finalRetryAt: details.finalRetryAt,
                promptState: details.finalRetryAt == nil ? .hiddenUntilFinalRetry : .hiddenAfterFinalRetry,
                continuingFocusExecutionID: details.continuingFocusExecutionID)
            let replacement = M3PendingPayload(generationID: expected.generationID, occurrenceID: expected.occurrenceID,
                status: reason == .hidden || reason == .restored ? .awaitingDecision : interruptCause == .away ? .interruptedByAway : .closed, revision: expected.revision + 1,
                createdAt: expected.createdAt, updatedAt: instant,
                askFirst: reason == .hidden ? hidden : restoring ?? details)
            let childID = base.id("protected-pending"), eventID = base.id("protected-pending-event")
            var change = M3NativeProtectedPending(format: "m3-native-protected-rest-pending", operationID: childID,
                parentOperationID: base.command.operationID, eventID: eventID, expected: expected, replacement: replacement,
                expectedSessionRevision: base.snapshot.runtime!.sessionRevision, episodeGenerationID: episode.generationID,
                cycle: episode.cycle, reason: reason)
            change.interruptCause = interruptCause
            let event = M3ActionEvent(eventID: eventID, idempotencyKey: eventID, occurredAt: instant,
                kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(replacement))
            if base.context.globalPolicy != nil {
                try base.context.deriveAskMutation(expected: expected, replacement: replacement,
                    owner: childID, creation: false, command: base.command)
            }
            base.steps.append(.protectedPending(change))
            base.append(.init(operationID: childID, requestData: try M3NativeWire.encode(change),
                resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: change.sessionRevision,
                    eventID: eventID))), ownedEvents: [event])
            pendingChanges.append(change)
        }
        mutating func transition(_ kind: M3ActualKind?, occurrence: M3PlannedOccurrence? = nil,
                                 at: Date? = nil, manual: Bool = false) throws {
            if manual {
                guard let workday = base.origin.coverage.workday(at: now) else { throw M3NativeSessionError.missingCoverage }
                let context = M3RuntimeTransitionContext(requestKind: .manualSwitch, targetKind: kind,
                    plannedOccurrenceID: occurrence?.occurrenceID,
                    expectedPredecessor: base.actual.map { .execution($0.executionID) } ?? .noOpenActual,
                    deviceID: base.command.deviceID, configurationToken: base.snapshot.runtime!.configuration.base64EncodedString(),
                    dateKey: workday.localDayKey, coverageStartAt: workday.startsAt, coverageEndAt: workday.endsAt,
                    coverageRuleID: workday.ruleID, coverageRuleRevision: workday.ruleRevision,
                    coverageLocalDayKey: workday.localDayKey, coverageTimeZoneIdentifier: workday.timeZoneIdentifier,
                    coverageUTCOffsetAtStart: TimeZone(identifier: workday.timeZoneIdentifier)!.secondsFromGMT(for: workday.startsAt),
                    boundOccurrence: occurrence)
                let transition = M3ActualTransition(operationID: base.id("protected-manual"), at: now,
                    start: kind.map { .init(executionID: base.id("protected-execution"), kind: $0,
                        plannedOccurrenceID: occurrence?.occurrenceID) }, runtimeContext: context)
                let prefix = base.snapshot
                _ = try base.apply(transition)
                if transition.start != nil { openings.append(try M3NativeOpeningVerifier.verify(command: base.command,
                    origin: base.origin, transition: transition, prefix: prefix, prior: base.prior, context: self.context, rootBefore: base.before)) }
            } else {
                let prefix = base.snapshot, startCount = base.steps.count
                try base.transition(to: kind, occurrence: occurrence, at: at)
                if let step = base.steps.dropFirst(startCount).first, case let .actual(transition) = step,
                   transition.start != nil, try (kind == .rest || decisionMode == .automatic) {
                    openings.append(try M3NativeOpeningVerifier.verify(command: base.command,
                        origin: base.origin, transition: transition, prefix: prefix, prior: base.prior, context: self.context, rootBefore: base.before))
                }
            }
        }
        mutating func start(_ episode: M3NativeProtectedEpisode, manual: Bool) throws {
            guard now < episode.occurrence.endsAt, !state.waiting,
                  manual || (!episode.locked && !blocked && episode.occurrence.endsAt.timeIntervalSince(now) >= 180) else {
                throw M3NativeSessionError.expiredCommand
            }
            if let p = try M3NativeAskEpisode.pending(base.snapshot), p.status == .awaitingDecision,
               p.generationID == episode.pendingGenerationID {
                if (try decisionMode) == .ask {
                    try base.action(manual ? .restNow(M3NativePendingToken(p, settingsGeneration: base.settingsGeneration, policyGeneration: context.policyGeneration)) : .start(M3NativePendingToken(p, settingsGeneration: base.settingsGeneration, policyGeneration: context.policyGeneration)))
                    state.episode = nil; try recordState("ask-start"); return
                }
                throw M3NativeSessionError.invalidAuthority
            }
            try transition(.rest, occurrence: episode.occurrence, manual: manual)
            let outcome = M3ProtectedRestOutcomeEvent(generationID: episode.generationID,
                occurrenceID: episode.occurrence.occurrenceID, planRevision: episode.occurrence.planRevision,
                occurrenceStartsAt: episode.occurrence.startsAt, occurrenceEndsAt: episode.occurrence.endsAt,
                originExecutionID: episode.origin.executionID, originKind: episode.origin.kind, workday: episode.workday,
                kind: .started, resolvedAt: now, startSource: manual ? .restNowOverride : .autoAfterStableClear,
                startedExecutionID: base.actual!.executionID)
            try recordOutcome(episode, protected: outcome)
            state.episode = nil; try recordState("started")
            if !manual, (try decisionMode) == .automatic, let opening = openings.last {
                try base.claim(channel: .started, occurrenceID: episode.occurrence.occurrenceID,
                    revision: episode.occurrence.planRevision, generation: nil,
                    until: min(episode.occurrence.endsAt, episode.workday.endsAt), opening: .init(commitID: base.command.frameID,
                        childOperationID: opening.childOperationID, executionID: opening.actual.executionID,
                        occurrence: episode.occurrence, workday: episode.workday))
            }
        }
        mutating func recordOutcome(_ episode: M3NativeProtectedEpisode,
                                    protected outcome: M3ProtectedRestOutcomeEvent? = nil,
                                    ask: M3AskFirstOutcomeEvent? = nil) throws {
            guard try !hasWinner(base.snapshot, episode: episode, context: context) else {
                throw M3NativeSessionError.invalidJournal
            }
            let eventID = base.id("protected-outcome"), childID = base.id("protected-outcome-child")
            let record = M3NativeProtectedOutcome(format: "m3-native-protected-rest-outcome",
                parentOperationID: base.command.operationID, episode: episode, protected: outcome, ask: ask)
            try base.diagnostic(.init(eventID: eventID, idempotencyKey: eventID, occurredAt: now,
                kind: outcomeKind, payload: try M3NativeWire.encode(record)), childID: childID)
        }
        mutating func resolve(_ episode: M3NativeProtectedEpisode, at instant: Date) throws {
            let p = try M3NativeAskEpisode.pending(base.snapshot)
            let missed = (try decisionMode) == .ask && episode.restored && !episode.locked
            if missed, let p, let details = p.askFirst, p.generationID == episode.pendingGenerationID {
                try recordOutcome(episode, ask: .init(generationID: p.generationID, occurrenceID: p.occurrenceID,
                    kind: episode.origin.kind == .focus ? .missedNoResponse : .expiredNoResponse,
                    initialBoundary: details.initialBoundary, resolvedAt: instant,
                    continuingFocusExecutionID: details.continuingFocusExecutionID))
            } else {
                try recordOutcome(episode, protected: .init(generationID: episode.generationID,
                    occurrenceID: episode.occurrence.occurrenceID, planRevision: episode.occurrence.planRevision,
                    occurrenceStartsAt: episode.occurrence.startsAt, occurrenceEndsAt: episode.occurrence.endsAt,
                    originExecutionID: episode.origin.executionID, originKind: episode.origin.kind, workday: episode.workday,
                    kind: .suppressedByProtectedApp, resolvedAt: instant, startSource: nil, startedExecutionID: nil))
            }
            if let p, p.status == .awaitingDecision, p.generationID == episode.pendingGenerationID {
                try pending(p, reason: missed ? .noResponse : .suppression, episode: episode, at: instant)
            }
            state.episode = nil; try recordState("resolved")
        }
        mutating func beginDelay(_ occurrence: M3PlannedOccurrence) throws {
            let recovered = context.recoverySync(in: base.command.isAuthoredSettings ? base.snapshot : base.before,
                prior: base.prior, origin: base.origin)
            let won = try hasWinner(base.snapshot, occurrenceID: occurrence.occurrenceID)
            guard let source = state.source, let bundle = source.latch, !state.waiting,
                  let origin = base.actual, origin.kind == .focus || origin.kind == .idle,
                  (recovered || !won) else { throw M3NativeSessionError.invalidAuthority }
            let p = try M3NativeAskEpisode.pending(base.snapshot)
            let pendingID = p?.status == .awaitingDecision && p?.occurrenceID == occurrence.occurrenceID ? p?.generationID : nil
            var episode = M3NativeProtectedEpisode(generationID: base.id("protected-generation"), revision: 0,
                occurrence: occurrence, workday: origin.workdaySnapshot!, origin: origin, firstDelayedAt: now,
                protectedBundleID: bundle, cycle: 1, restored: false, locked: occurrence.endsAt.timeIntervalSince(now) < 180,
                asking: false, pendingGenerationID: pendingID, updatedAt: now)
            if let p, pendingID != nil { try pending(p, reason: .hidden, episode: episode) }
            episode.updatedAt = now; state.episode = episode; try recordState("delay")
            try base.claim(channel: .delayed, occurrenceID: occurrence.occurrenceID, revision: occurrence.planRevision,
                generation: pendingID, until: min(occurrence.endsAt, episode.workday.endsAt), protectedEpisode: episode)
        }
        /// The ordinary Ask offer forbids re-offering the same occurrence.
        /// A verified recovered delay restores a new generation through its
        /// existing native Pending carrier, without widening that public API.
        mutating func recoveryOffer(_ previous: M3PendingPayload, episode: M3NativeProtectedEpisode) throws {
            guard (try decisionMode) == .ask, context.isRecoveryEpisode(episode.generationID),
                  previous.status != .awaitingDecision, previous.occurrenceID == episode.occurrence.occurrenceID,
                  base.actual?.executionID == episode.origin.executionID, base.actual?.kind == .idle,
                  state.episode?.generationID == episode.generationID, !blocked, !state.waiting else { throw M3NativeSessionError.invalidAuthority }
            try M3NativeDecisionPolicy.requireAsk(episode.occurrence, in: base.snapshot, context: context)
            let details = M3AskFirstPendingDetails(topology: .asymmetric, targetKind: .rest,
                planRevision: episode.occurrence.planRevision, occurrenceStartsAt: episode.occurrence.startsAt,
                occurrenceEndsAt: episode.occurrence.endsAt, initialBoundary: now, retryDelay: .fiveMinutes,
                continuingFocusExecutionID: nil)
            let replacement = M3PendingPayload(generationID: base.id("recovery-pending-generation"),
                occurrenceID: episode.occurrence.occurrenceID, status: .awaitingDecision,
                revision: previous.revision + 1, createdAt: now, updatedAt: now, askFirst: details)
            let childID = base.id("recovery-pending"), eventID = base.id("recovery-pending-event")
            let change = M3NativeProtectedPending(format: "m3-native-protected-rest-pending", operationID: childID,
                parentOperationID: base.command.operationID, eventID: eventID, expected: previous, replacement: replacement,
                expectedSessionRevision: base.snapshot.runtime!.sessionRevision, episodeGenerationID: episode.generationID,
                cycle: episode.cycle, reason: .restored)
            let event = M3ActionEvent(eventID: eventID, idempotencyKey: eventID, occurredAt: now,
                kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(replacement))
            if base.context.globalPolicy != nil {
                try base.context.deriveAskMutation(expected: previous, replacement: replacement,
                    owner: childID, creation: true, command: base.command)
            }
            base.steps.append(.protectedPending(change))
            base.append(.init(operationID: childID, requestData: try M3NativeWire.encode(change),
                resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: change.sessionRevision, eventID: eventID))), ownedEvents: [event])
            pendingChanges.append(change)
        }
        mutating func restore(_ episode: M3NativeProtectedEpisode) throws {
            if (try decisionMode) == .automatic { try start(episode, manual: false); return }
            var episode = episode
            if let p = try M3NativeAskEpisode.pending(base.snapshot), p.status == .awaitingDecision,
               p.generationID == episode.pendingGenerationID, let details = p.askFirst {
                let restored = M3AskFirstPendingDetails(topology: details.topology, targetKind: details.targetKind,
                    planRevision: details.planRevision, occurrenceStartsAt: details.occurrenceStartsAt,
                    occurrenceEndsAt: details.occurrenceEndsAt, initialBoundary: details.initialBoundary,
                    retryDelay: details.retryDelay, finalRetryAt: details.finalRetryAt, promptState: .visible,
                    continuingFocusExecutionID: details.continuingFocusExecutionID)
                try pending(p, reason: .restored, episode: episode, restoring: restored)
            } else {
                if let previous = try M3NativeAskEpisode.pending(base.snapshot),
                   previous.occurrenceID == episode.occurrence.occurrenceID,
                   context.isRecoveryEpisode(episode.generationID) {
                    try recoveryOffer(previous, episode: episode)
                } else { try base.offer(episode.occurrence) }
                episode.pendingGenerationID = try M3NativeAskEpisode.pending(base.snapshot)?.generationID
            }
            episode.asking = true; episode.restored = true; episode.revision += 1; episode.updatedAt = now
            state.episode = episode; try recordState("restored")
            try base.claim(channel: .card, occurrenceID: episode.occurrence.occurrenceID,
                revision: episode.occurrence.planRevision, generation: episode.pendingGenerationID,
                until: min(episode.occurrence.endsAt, episode.workday.endsAt), protectedEpisode: episode)
        }
        mutating func reconcile() throws {
            if let ext = context.active(base.snapshot), now < ext.effectiveEndAt { return }
            if try (context.globalPolicy != nil || decisionMode == .ask), !state.waiting, state.episode == nil,
               try M3NativeAskEpisode.permitsCurrentSync(command: base.command, origin: base.origin,
                    before: base.before, prior: base.prior, context: context) {
                let target = base.origin.coverage.workday(at: now).flatMap { w in
                    base.snapshot.plannedOccurrences.first { $0.dateKey == w.localDayKey && $0.startsAt <= now && now < $0.endsAt }
                }
                let delayed = blocked && target?.kind == .rest
                try base.currentTimeSync(closeAt: context.active(base.snapshot)?.effectiveEndAt, blockedRest: delayed)
                openings += base.openings
                if delayed, let target { try beginDelay(target) }
                return
            }
            var continuedFocus = false
            var closedContinuingFocus = false
            if var episode = state.episode {
                if try hasWinner(base.snapshot, episode: episode, context: context) {
                    state.episode = nil; try recordState("finalized")
                } else {
                    if blocked && episode.asking {
                        episode.cycle += 1; episode.revision += 1; episode.restored = false; episode.asking = false; episode.updatedAt = now
                        if let p = try M3NativeAskEpisode.pending(base.snapshot), p.status == .awaitingDecision,
                           p.generationID == episode.pendingGenerationID { try pending(p, reason: .hidden, episode: episode) }
                        state.episode = episode; try recordState("reblocked")
                    }
                    if !episode.asking, !episode.locked, episode.occurrence.endsAt.timeIntervalSince(now) < 180 {
                        episode.locked = true; episode.revision += 1; episode.updatedAt = now
                        state.episode = episode; try recordState("locked")
                    }
                    let edge = resolution(episode, in: base.snapshot)
                    if now >= edge {
                        guard edge >= base.prior.checkpoint.at else { throw M3NativeSessionError.clockBeforeEvidence }
                        continuedFocus = episode.origin.kind == .focus && base.actual?.executionID == episode.origin.executionID
                        try resolve(episode, at: edge)
                        // A missed next-Focus entry still closes the continuing
                        // predecessor at its resolution, without backfilling it.
                        if continuedFocus, edge < now, base.snapshot.plannedOccurrences.contains(where: {
                            $0.kind == .focus && $0.startsAt == edge
                        }) {
                            try transition(nil, at: edge)
                            continuedFocus = false
                            closedContinuingFocus = true
                        }
                        if episode.origin.kind == .focus, let focus = base.snapshot.plannedOccurrences.first(where: {
                            $0.kind == .focus && $0.startsAt == edge && $0.startsAt <= now && now < $0.endsAt
                        }) { try transition(.focus, occurrence: focus); return }
                    } else if !episode.asking, !episode.locked, !blocked, !state.waiting,
                              state.source?.category == .other, now < episode.occurrence.endsAt {
                        try restore(episode); return
                    } else {
                        if episode.asking && !blocked && !state.waiting { try base.reconcile() }
                        return
                    }
                }
            }
            guard let workday = base.origin.coverage.workday(at: now) else {
                if let actual = base.actual, now >= actual.workdaySnapshot!.endsAt {
                    if (try decisionMode) == .ask, try M3NativeAskEpisode.pending(base.snapshot)?.status == .awaitingDecision {
                        // Keep terminal Pending cleanup and Actual closure in
                        // the existing predecessor-only day-boundary batch.
                        try base.reconcile()
                    } else { try transition(nil, at: actual.workdaySnapshot!.endsAt) }
                }
                return
            }
            let target = base.snapshot.plannedOccurrences.first { $0.dateKey == workday.localDayKey && $0.startsAt <= now && now < $0.endsAt }
            if let target, base.actual?.plannedOccurrenceID == target.occurrenceID { return }
            if let target, target.kind == .rest, blocked, !state.waiting,
               try !hasWinner(base.snapshot, occurrenceID: target.occurrenceID) {
                let old = base.actual
                let atBoundary = old?.kind == .focus && old?.plannedOccurrenceID.flatMap { id in
                    base.snapshot.plannedOccurrences.first { $0.occurrenceID == id }?.endsAt
                } == target.startsAt
                    || (old?.kind == .focus && old.flatMap { context.opening($0.executionID)?.temporaryEnd } == target.startsAt)
                let witnessed = state.source?.latchAt.map { $0.wallTime <= target.startsAt } ?? false
                let pending = try M3NativeAskEpisode.pending(base.snapshot)
                let genuineAskContinuation = (try decisionMode) == .ask && old?.kind == .focus
                    && pending?.status == .awaitingDecision && pending?.occurrenceID == target.occurrenceID
                    && pending?.askFirst?.continuingFocusExecutionID == old?.executionID
                if !(continuedFocus || genuineAskContinuation || (atBoundary && witnessed)) && old?.kind != .idle {
                    let closure = try context.active(base.snapshot)?.effectiveEndAt ?? rawBoundary(base.snapshot, coverage: base.origin.coverage)
                    if old != nil, let edge = closure, edge < now {
                        guard edge >= base.prior.checkpoint.at else { throw M3NativeSessionError.clockBeforeEvidence }
                        try transition(nil, at: edge)
                    }
                    try transition(.idle)
                }
                try beginDelay(target); return
            }
            if state.waiting { return }
            if continuedFocus, let target, target.kind == .rest {
                if (try decisionMode) == .ask { try base.offer(target) }
                else {
                    try transition(.rest, occurrence: target)
                    var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: base, context: context)
                    automatic.openings = openings; try automatic.started(); base = automatic.base
                }
                return
            }
            if context.globalPolicy != nil, try M3NativeGlobalEpisode.normalIsCurrent(base.snapshot, at: now, context: context) {
                let pending = try M3NativeAskEpisode.pending(base.snapshot)
                let retry = pending?.askFirst.map { pending?.status == .awaitingDecision && $0.finalRetryAt == nil
                    && now >= $0.initialBoundary.addingTimeInterval(300) && now < $0.occurrenceEndsAt } ?? false
                if !retry { return }
            }
            if (try decisionMode) == .automatic {
                var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: base, context: context)
                try automatic.reconcile(); base = automatic.base; openings += automatic.openings
            } else if closedContinuingFocus {
                // Closing a missed successor here is still inside this
                // workday; evaluate its current target without a day entry.
                try base.evaluate()
            } else { try base.reconcile() }
        }
    }
}
