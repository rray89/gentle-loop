import Foundation
import GentleLoopCore

extension M3NativeAskEpisode {
    static func derive(_ operation: M3NativeAskOperation, command: M3NativeSessionCommand,
                       origin: M3NativeSessionOrigin, before: M3DataSnapshot,
                       prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Result {
        try context.requirePrefix(before, prior: prior)
        try requirePrivate(command, prior: prior)
        guard prior.automaticProfile == nil else { throw M3NativeSessionError.unsupportedMutation }
        var builder = Builder(command: command, origin: origin, snapshot: before, prior: prior, context: context)
        switch operation {
        case .reconcile: try builder.reconcile()
        case let .restAction(action): try builder.restAction(action)
        case let .action(action):
            guard try normalIsCurrent(before, at: command.reading.wallTime, context: context) else { throw M3NativeSessionError.expiredCommand }
            try builder.action(action)
        case let .headsUp(token):
            guard try normalIsCurrent(before, at: command.reading.wallTime, context: context) else { throw M3NativeSessionError.expiredCommand }
            try builder.headsUp(token)
        case let .deliveryResult(result):
            guard try normalIsCurrent(before, at: command.reading.wallTime, context: context) else { throw M3NativeSessionError.expiredCommand }
            try builder.deliveryResult(result)
        }
        return builder.result()
    }

    /// Exact source/operation-derived cleanup; the caller cannot choose a cause.
    static func cleanup(command c: M3NativeSessionCommand, prior: M3NativeSessionCommit,
                        snapshot: M3DataSnapshot) throws -> M3NativePendingCleanup? {
        guard let p = try pending(snapshot), p.status == .awaitingDecision else { return nil }
        let at: Date, cause: M3NativePendingCleanup.Cause
        switch c.operation {
        case .cleanExit: at = c.reading.wallTime; cause = .unavailable
        case .beginOrRecover: at = prior.checkpoint.at; cause = .unknown
        case .lifecycle, .protectedSettings, .executionPolicy:
            guard let request = c.lifecycleRequest else { throw M3NativeSessionError.invalidAuthority }
            if c.isAuthoredSettings && request.facts.isEmpty { return nil }
            if c.isLifecycleBaseline {
                at = prior.checkpoint.at; cause = prior.marker.state == .cleanExit ? .unavailable : .unknown
            } else {
                var reasons = Set(prior.lifecycleState?.activeReasons ?? [])
                var boundary: (Date, M3NativePendingCleanup.Cause)?
                for fact in request.facts {
                    reasons.subtract(fact.removed); reasons.formUnion(fact.added)
                    if !reasons.isEmpty { boundary = (fact.observed.wallTime, .away); break }
                    if fact.interactivity == .unproved { boundary = (fact.observed.wallTime, .unknown); break }
                }
                guard let boundary else { return nil }
                (at, cause) = boundary
            }
        default: return nil
        }
        guard at >= p.updatedAt, p.revision < Int.max - 1,
              snapshot.runtime!.sessionRevision < Int.max - 1 else { throw M3NativeSessionError.invalidJournal }
        let next = M3PendingPayload(generationID: p.generationID, occurrenceID: p.occurrenceID,
            status: cause == .away ? .interruptedByAway : .closed, revision: p.revision + 1,
            createdAt: p.createdAt, updatedAt: at, askFirst: p.askFirst)
        return .init(format: "m3-native-session-pending-cleanup", operationID: M3NativeWire.id(c.operationID, "pending-cleanup"),
            parentOperationID: c.operationID, eventID: M3NativeWire.id(c.operationID, "pending-cleanup-event"),
            expected: p, replacement: next, expectedSessionRevision: snapshot.runtime!.sessionRevision,
            classification: cause, boundary: at)
    }

    struct Builder {
        let command: M3NativeSessionCommand
        let origin: M3NativeSessionOrigin
        let prior: M3NativeSessionCommit
        var context: M3NativeReceiptAuthority.ReplayContext
        let before: M3DataSnapshot
        var openings: [M3NativeValidatedOpening] = []
        var extensionRecord: M3NativeRestExtension?
        var snapshot: M3DataSnapshot
        var steps: [M3NativeAskStep] = []
        var children: [M3ActionReceipt] = []
        var owners: [UUID] = []
        var points: [M3NativeRetiredPoint] = []
        var events: [M3ActionEvent] = []
        var prefixes: [UUID: M3DataSnapshot] = [:]
        var lightConfirmation: M3NativeLightConfirmation?
        var globalPendingCloses: [M3NativeGlobalPendingClose] = []
        private var ordinal = 0
        init(command: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
             snapshot: M3DataSnapshot, prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext = .empty) {
            self.command = command; self.origin = origin; self.snapshot = snapshot; self.prior = prior
            self.before = snapshot; self.context = context
        }
        var now: Date { command.reading.wallTime }
        var settingsGeneration: UUID? { command.isProtectedSettings ? command.operationID : context.settingsGeneration }
        var actual: M3ActualInterval? { current(snapshot) }
        mutating func id(_ label: String) -> UUID {
            ordinal += 1; return M3NativeWire.id(command.operationID, "ask-\(label)-\(ordinal)")
        }
        func result() -> Result {
            .init(snapshot: snapshot, steps: steps, prefixes: prefixes, children: children, revisionOwners: owners, points: points,
                effects: .init(profile: profile, events: events, lightConfirmation: lightConfirmation, openings: openings.isEmpty ? nil : openings), extensionRecord: extensionRecord)
        }
        mutating func append(_ receipt: M3ActionReceipt, ownedEvents: [M3ActionEvent] = []) {
            // Typed pure derivation is checked again by root/prefix validation.
            // Intermediate context mutation cannot throw after a child has been
            // projected: its before-prefix was already admitted by that step.

            children.append(receipt); owners.append(receipt.operationID); events += ownedEvents
            snapshot = M3NativeReceiptAuthority.changing(snapshot, revision: snapshot.runtime!.sessionRevision + 1,
                events: snapshot.actionEvents + ownedEvents, receipts: snapshot.actionReceipts + [receipt])
            prefixes[receipt.operationID] = snapshot
        }
        mutating func close(at: Date) throws -> UUID? {
            guard let a = actual else { return nil }
            guard at >= a.startedAt, let w = a.workdaySnapshot, at <= w.endsAt,
                  at >= prior.checkpoint.at else { throw M3NativeSessionError.clockBeforeEvidence }
            var rows = snapshot.actualIntervals.filter { $0.executionID != a.executionID }
            if at == a.startedAt {
                guard prior.checkpoint.at == at, prior.checkpoint.openExecutionID == a.executionID,
                      prior.checkpoint.openKind == a.kind,
                      let owner = M3NativeReceiptAuthority.openingOwner(a.executionID, in: snapshot) else {
                    throw M3NativeSessionError.invalidJournal
                }
                points.append(.init(original: a, openingOperationID: owner,
                    checkpointCommitID: prior.command.frameID, at: at))
            } else { rows.append(M3NativeReceiptAuthority.closing(a, at: at)) }
            snapshot = M3NativeReceiptAuthority.changing(snapshot, actual: rows)
            return a.executionID
        }
        mutating func apply(_ transition: M3ActualTransition, addStep: Bool = true) throws -> M3ActionReceipt {
            try transition.runtimeContext?.validateShape(for: transition)
            let ended = try close(at: transition.at)
            if let start = transition.start, let ctx = transition.runtimeContext {
                let row = M3ActualInterval(executionID: start.executionID, kind: start.kind, startedAt: transition.at,
                    endedAt: nil, plannedOccurrenceID: start.plannedOccurrenceID, reasonCode: "nativeTransition",
                    workdaySnapshot: .init(ruleID: ctx.coverageRuleID, ruleRevision: ctx.coverageRuleRevision,
                        localDayKey: ctx.coverageLocalDayKey, startsAt: ctx.coverageStartAt,
                        endsAt: ctx.coverageEndAt, timeZoneIdentifier: ctx.coverageTimeZoneIdentifier))
                snapshot = M3NativeReceiptAuthority.changing(snapshot, actual: snapshot.actualIntervals + [row])
            }
            let receipt = M3ActionReceipt(operationID: transition.operationID, requestData: try M3NativeWire.encode(transition),
                resultData: try M3NativeWire.encode(M3ActualTransitionResult(endedExecutionID: ended, activeExecutionID: actual?.executionID)))
            if addStep { steps.append(.actual(transition)) }; append(receipt); return receipt
        }
        mutating func apply(_ c: M3AskFirstTransitionCommand, addStep: Bool = true) throws -> M3ActionReceipt {
            try c.validateShape()
            guard c.expectedPending == (try pending(snapshot)), c.expectedExecutionID == actual?.executionID,
                  c.expectedSessionRevision == snapshot.runtime!.sessionRevision else { throw M3NativeSessionError.invalidJournal }
            let closes = c.effect == .start || c.effect == .closeAtNextFocus || c.effect == .closeAtTrackingEnd
                || (c.effect == .offer && c.openingActual != nil)
            let workday = actual?.workdaySnapshot
            let ended = closes ? try close(at: c.reading.wallTime) : nil
            if let opening = c.openingActual {
                snapshot = M3NativeReceiptAuthority.changing(snapshot, actual: snapshot.actualIntervals + [opening])
            }
            var owned: [M3ActionEvent] = []
            let boundaries = try CoreDataM3DataRepository.validateAskFirstMissedRestBatch(command: c,
                occurrences: snapshot.plannedOccurrences, actuals: snapshot.actualIntervals,
                pendingHistory: M3PendingPayload.all(in: snapshot.actionEvents),
                outcomes: M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents), workday: workday)
            if let kind = c.effect.outcomeKind, let p = c.expectedPending, let d = p.askFirst, let eventID = c.outcomeEventID {
                let outcome = M3AskFirstOutcomeEvent(generationID: p.generationID, occurrenceID: p.occurrenceID,
                    kind: kind, initialBoundary: d.initialBoundary, resolvedAt: boundaries.first ?? c.reading.wallTime,
                    continuingFocusExecutionID: d.continuingFocusExecutionID)
                owned.append(.init(eventID: eventID, idempotencyKey: eventID,
                    occurredAt: c.observedAt ?? c.reading.wallTime, kind: M3AskFirstOutcomeEvent.eventKind,
                    payload: try M3NativeWire.encode(outcome)))
                for (index, missed) in (c.observedMissedRestOccurrences ?? []).enumerated() {
                    let eventID = c.additionalOutcomeEventIDs![index]
                    let outcome = M3AskFirstOutcomeEvent(generationID: missed.generationID, occurrenceID: missed.occurrenceID,
                        kind: .missedNoResponse, initialBoundary: missed.startsAt, resolvedAt: boundaries[index + 1],
                        continuingFocusExecutionID: d.continuingFocusExecutionID)
                    owned.append(.init(eventID: eventID, idempotencyKey: eventID,
                        occurredAt: c.observedAt ?? c.reading.wallTime, kind: M3AskFirstOutcomeEvent.eventKind,
                        payload: try M3NativeWire.encode(outcome)))
                }
            }
            owned.append(.init(eventID: c.pendingEventID, idempotencyKey: c.pendingEventID,
                occurredAt: c.reading.wallTime, kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(c.replacementPending)))
            let receipt = M3ActionReceipt(operationID: c.operationID, requestData: try M3NativeWire.encode(c),
                resultData: try M3NativeWire.encode(M3AskFirstTransitionReceipt(endedExecutionID: ended,
                    activeExecutionID: actual?.executionID, pendingGenerationID: c.replacementPending.generationID,
                    pendingRevision: c.replacementPending.revision, outcomeEventID: c.outcomeEventID,
                    additionalOutcomeEventIDs: c.additionalOutcomeEventIDs, sessionRevision: snapshot.runtime!.sessionRevision + 1)))
            if context.globalPolicy != nil {
                try context.deriveAskMutation(expected: c.expectedPending, replacement: c.replacementPending,
                    owner: c.operationID, creation: c.effect == .offer || c.effect == .replaceAdjacentRest, command: command)
            }
            if addStep { steps.append(.ask(c)) }; append(receipt, ownedEvents: owned); return receipt
        }

        mutating func transition(to kind: M3ActualKind?, occurrence: M3PlannedOccurrence? = nil,
                                 at: Date? = nil, operationID: UUID? = nil, executionID: UUID? = nil) throws {
            let instant = at ?? now
            if kind == nil, let a = actual, instant < a.workdaySnapshot!.endsAt {
                let op = operationID ?? id("scheduled-end")
                let child = M3NativeScheduledEnd(format: "m3-native-session-scheduled-end", operationID: op,
                    parentOperationID: command.operationID, expected: a, at: instant,
                    expectedRevision: snapshot.runtime!.sessionRevision)
                let ended = try close(at: instant)
                steps.append(.scheduledEnd(child))
                append(.init(operationID: op, requestData: try M3NativeWire.encode(child),
                    resultData: try M3NativeWire.encode(M3ActualTransitionResult(endedExecutionID: ended, activeExecutionID: nil))))
                return
            }
            let w = actual?.workdaySnapshot ?? origin.coverage.workday(at: instant)
            guard let w else { throw M3NativeSessionError.missingCoverage }
            let op = operationID ?? id("actual"), execution = executionID ?? id("execution")
            let context = M3RuntimeTransitionContext(requestKind: kind == nil ? .leaveTracking : .syncTrackedState,
                targetKind: kind, plannedOccurrenceID: occurrence?.occurrenceID,
                expectedPredecessor: actual.map { .execution($0.executionID) } ?? .noOpenActual,
                deviceID: command.deviceID, configurationToken: snapshot.runtime!.configuration.base64EncodedString(),
                dateKey: w.localDayKey, coverageStartAt: w.startsAt, coverageEndAt: w.endsAt,
                coverageRuleID: w.ruleID, coverageRuleRevision: w.ruleRevision,
                coverageLocalDayKey: w.localDayKey, coverageTimeZoneIdentifier: w.timeZoneIdentifier,
                coverageUTCOffsetAtStart: TimeZone(identifier: w.timeZoneIdentifier)!.secondsFromGMT(for: w.startsAt),
                boundOccurrence: occurrence)
            let value = M3ActualTransition(operationID: op, at: instant,
                start: kind.map { .init(executionID: execution, kind: $0, plannedOccurrenceID: occurrence?.occurrenceID) }, runtimeContext: context)
            let prefix = snapshot
            _ = try apply(value)
            if self.context.globalPolicy != nil, value.start != nil {
                openings.append(try M3NativeOpeningVerifier.verify(command: command, origin: origin, transition: value,
                    prefix: prefix, prior: prior, context: self.context, rootBefore: before))
            }
        }
        func opening(_ kind: M3ActualKind, occurrence: M3PlannedOccurrence?, executionID: UUID, at: Date? = nil) throws -> M3ActualInterval {
            let instant = at ?? now
            guard let w = origin.coverage.workday(at: instant) else { throw M3NativeSessionError.missingCoverage }
            return .init(executionID: executionID, kind: kind, startedAt: instant, endedAt: nil,
                plannedOccurrenceID: occurrence?.occurrenceID, reasonCode: "m3.askFirst.pending", workdaySnapshot: w)
        }
        mutating func offer(_ occurrence: M3PlannedOccurrence, replacingAdjacent: Bool = false) throws {
            try M3NativeDecisionPolicy.requireAsk(occurrence, in: snapshot, context: context)
            let p = try pending(snapshot), continues = actual?.kind == .focus && occurrence.kind == .rest
            guard replacingAdjacent || p?.status != .awaitingDecision else { throw M3NativeSessionError.invalidAuthority }
            let details = M3AskFirstPendingDetails(topology: .asymmetric, targetKind: occurrence.kind,
                planRevision: occurrence.planRevision, occurrenceStartsAt: occurrence.startsAt,
                occurrenceEndsAt: occurrence.endsAt, initialBoundary: now, retryDelay: .fiveMinutes,
                continuingFocusExecutionID: continues ? actual?.executionID : nil)
            let replacement = M3PendingPayload(generationID: id("pending-generation"), occurrenceID: occurrence.occurrenceID,
                status: .awaitingDecision, revision: (p?.revision ?? -1) + 1, createdAt: now, updatedAt: now, askFirst: details)
            let op = id("offer")
            let idle = !continues && actual?.kind != .idle ? try opening(.idle, occurrence: nil, executionID: id("idle")) : nil
            _ = try apply(.init(operationID: op, reading: command.reading,
                configurationToken: snapshot.runtime!.configuration.base64EncodedString(),
                expectedSessionRevision: snapshot.runtime!.sessionRevision, expectedExecutionID: actual?.executionID,
                expectedPending: p, replacementPending: replacement,
                effect: replacingAdjacent ? .replaceAdjacentRest : .offer, openingActual: idle))
        }
        mutating func change(_ p: M3PendingPayload, effect: M3AskFirstTransitionEffect,
                             details: M3AskFirstPendingDetails? = nil, opening: M3ActualInterval? = nil,
                             at: Date? = nil, missed: [M3AskFirstMissedRestOccurrence]? = nil,
                             operationID: UUID? = nil) throws {
            let instant = at ?? now, op = operationID ?? id("pending-change")
            let d = details ?? p.askFirst!
            let closed = [.start, .skip, .expireIdle, .closeAtNextFocus, .closeAtTrackingEnd].contains(effect)
            let replacement = M3PendingPayload(generationID: p.generationID, occurrenceID: p.occurrenceID,
                status: closed ? .closed : .awaitingDecision, revision: p.revision + 1,
                createdAt: p.createdAt, updatedAt: instant, askFirst: d)
            let currentOpeningCount = openings.count
            _ = try apply(.init(operationID: op, reading: .init(wallTime: instant, continuousTime: command.reading.continuousTime),
                configurationToken: snapshot.runtime!.configuration.base64EncodedString(),
                expectedSessionRevision: snapshot.runtime!.sessionRevision, expectedExecutionID: actual?.executionID,
                expectedPending: p, replacementPending: replacement, effect: effect, openingActual: opening,
                observedMissedRestOccurrences: missed,
                observedAt: effect == .closeAtTrackingEnd && instant != now ? now : nil))
            if context.globalPolicy?.mode == .automatic, effect == .closeAtNextFocus,
               let opening, let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == opening.plannedOccurrenceID }) {
                try M3NativeDecisionPolicy.requireOccurrence(occurrence, in: snapshot)
                guard opening.kind == .focus, occurrence.kind == .focus, opening.startedAt == now,
                      occurrence.startsAt <= now, now < occurrence.endsAt else { throw M3NativeSessionError.invalidAuthority }
                let fact = M3NativeValidatedOpening(parentOperationID: command.operationID, childOperationID: op,
                    actual: opening, predecessor: p.askFirst?.continuingFocusExecutionID, occurrence: occurrence, temporaryEnd: nil, manual: false)
                guard openings.count == currentOpeningCount else { throw M3NativeSessionError.invalidJournal }
                openings.append(fact); try globalStarted()
            }
        }
        mutating func action(_ action: M3NativePendingAction) throws {
            guard let p = try pending(snapshot), action.token == M3NativePendingToken(p, settingsGeneration: settingsGeneration, policyGeneration: context.policyGeneration),
                  let d = p.askFirst, d.occurrenceStartsAt <= now, now < d.occurrenceEndsAt,
                  let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == p.occurrenceID }) else {
                throw M3NativeSessionError.expiredCommand
            }
            try M3NativeDecisionPolicy.requireAsk(occurrence, in: snapshot, context: context)
            if context.globalPolicy != nil { try context.requireAskEpisode(p) }
            if case .restNow = action, p.status == .closed {
                guard d.targetKind == .rest, try skippedContinuation(snapshot) == d else { throw M3NativeSessionError.unsupportedMutation }
                try transition(to: .rest, occurrence: occurrence); return
            }
            guard p.status == .awaitingDecision else { throw M3NativeSessionError.expiredCommand }
            switch action {
            case .start, .restNow:
                if case .restNow = action, d.targetKind != .rest { throw M3NativeSessionError.unsupportedMutation }
                try change(p, effect: .start,
                    opening: opening(d.targetKind == .focus ? .focus : .rest, occurrence: occurrence, executionID: id("started")))
            case .skip: try change(p, effect: .skip)
            case .hide:
                let next = M3AskFirstPendingDetails(topology: d.topology, targetKind: d.targetKind,
                    planRevision: d.planRevision, occurrenceStartsAt: d.occurrenceStartsAt, occurrenceEndsAt: d.occurrenceEndsAt,
                    initialBoundary: d.initialBoundary, retryDelay: d.retryDelay, finalRetryAt: d.finalRetryAt,
                    promptState: d.finalRetryAt == nil ? .hiddenUntilFinalRetry : .hiddenAfterFinalRetry,
                    continuingFocusExecutionID: d.continuingFocusExecutionID)
                try change(p, effect: .hide, details: next)
            }
        }

        mutating func reconcile() throws {
            if let ext = context.active(snapshot) {
                if now < ext.effectiveEndAt { return }
                try currentTimeSync(closeAt: ext.effectiveEndAt); return
            }
            if let a = actual, let w = a.workdaySnapshot, now >= w.endsAt {
                try dayBoundary(); return
            }
            if actual == nil, origin.coverage.workday(at: now) != nil { try dayBoundary(); return }
            if let p = try pending(snapshot), p.status == .awaitingDecision, let d = p.askFirst {
                if d.continuingFocusExecutionID != nil {
                    guard actual?.kind == .focus, actual?.executionID == d.continuingFocusExecutionID else {
                        throw M3NativeSessionError.invalidJournal
                    }
                    // The same exact saved-policy prefix also gates scheduling
                    // after a whole Focus window was missed. No past entry is
                    // manufactured, and unsupported successors refuse atomically.
                    try requireCrossedContinuingSuccessors(snapshot, details: d, at: now, context: context)
                    if let next = snapshot.plannedOccurrences.first(where: {
                        $0.kind == .rest && $0.startsAt == d.occurrenceEndsAt && $0.startsAt <= now && now < $0.endsAt
                    }) {
                        if context.globalPolicy?.mode == .automatic {
                            try closeAskBeforeAutomatic(p, successor: next)
                            var automatic = M3NativeAutomaticEpisode.AutomaticBuilder(base: self, context: context)
                            try automatic.transition(to: .rest, occurrence: next); try automatic.started()
                            self = automatic.base; openings += automatic.openings
                        } else { try offer(next, replacingAdjacent: true) }
                        return
                    }
                    if let next = snapshot.plannedOccurrences.first(where: {
                        $0.kind == .focus && $0.startsAt >= d.occurrenceEndsAt && $0.startsAt <= now && now < $0.endsAt
                    }) {
                        try M3NativeDecisionPolicy.requireAsk(next, in: snapshot, context: context)
                        let op = id("close-next-focus")
                        var chain: [M3AskFirstMissedRestOccurrence] = [], cursor = d.occurrenceEndsAt
                        while let rest = snapshot.plannedOccurrences.first(where: { $0.startsAt == cursor && $0.kind == .rest }) {
                            try M3NativeDecisionPolicy.requireAsk(rest, in: snapshot, context: context)
                            chain.append(.init(generationID: M3AskFirstTransitionCommand.missedRestGenerationID(operationID: op, index: chain.count),
                                occurrenceID: rest.occurrenceID, planRevision: rest.planRevision, startsAt: rest.startsAt, endsAt: rest.endsAt))
                            cursor = rest.endsAt
                        }
                        try change(p, effect: .closeAtNextFocus,
                            opening: opening(.focus, occurrence: next, executionID: id("next-focus")),
                            missed: chain.isEmpty ? nil : chain, operationID: op); return
                    }
                } else if now >= d.occurrenceEndsAt {
                    try change(p, effect: .expireIdle, at: d.occurrenceEndsAt)
                    try evaluate(); return
                }
                let retry = M3AskFirstRetryPolicy.decision(now: now, initialBoundary: d.initialBoundary,
                    occurrenceEnd: d.occurrenceEndsAt, delay: d.retryDelay, pendingIsOpen: true,
                    awayIsActive: false, finalRetryWasDelivered: d.finalRetryAt != nil)
                if retry == .deliverFinalRetry {
                    let next = M3AskFirstPendingDetails(topology: d.topology, targetKind: d.targetKind,
                        planRevision: d.planRevision, occurrenceStartsAt: d.occurrenceStartsAt, occurrenceEndsAt: d.occurrenceEndsAt,
                        initialBoundary: d.initialBoundary, retryDelay: d.retryDelay, finalRetryAt: now, promptState: .visible,
                        continuingFocusExecutionID: d.continuingFocusExecutionID)
                    try change(p, effect: .finalRetry, details: next)
                    try claim(channel: .finalRetry, occurrenceID: p.occurrenceID, revision: d.planRevision,
                        generation: p.generationID, until: d.occurrenceEndsAt)
                }
                return
            }
            try evaluate()
        }

        mutating func evaluate() throws {
            guard let w = origin.coverage.workday(at: now) else { return }
            let target = snapshot.plannedOccurrences.first { $0.dateKey == w.localDayKey && $0.startsAt <= now && now < $0.endsAt }
            if let d = try skippedContinuation(snapshot), now < d.occurrenceEndsAt { return }
            if let target, actual?.plannedOccurrenceID == target.occurrenceID { return }
            if let target {
                // Policy is checked before ANY closure, so refusal preserves the whole batch.
                try M3NativeDecisionPolicy.requireAsk(target, in: snapshot, context: context)
                if try M3ScheduledRestResolution.hasFinalizedDecision(for: target.occurrenceID, in: snapshot.actionEvents) { return }
            }
            let old = actual
            var adjacentDecision: M3AskFirstDecision?
            if let old, let occurrenceID = old.plannedOccurrenceID,
               let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == occurrenceID }), now >= occurrence.endsAt {
                let skipped = try skippedContinuation(snapshot)
                let end = skipped?.occurrenceEndsAt ?? occurrence.endsAt
                if let target, target.startsAt == end {
                    // Closure must not erase the predecessor's policy input.
                    // Only the exact Focus→Rest Ask episode may continue it.
                    adjacentDecision = M3NativeDecisionPolicy.decision(from: old.kind, to: target, context: context)
                }
                let continues = old.kind == .focus && target?.kind == .rest && adjacentDecision == .ask
                if !continues {
                    // A late observation never backdates a new execution. The saved end is exact.
                    try transition(to: nil, at: end)
                }
            }
            guard let target else {
                if actual == nil { try transition(to: .idle) }
                else if let a = actual, a.kind != .idle, a.plannedOccurrenceID == nil,
                        snapshot.plannedOccurrences.contains(where: { $0.startsAt > a.startedAt && $0.startsAt <= now }) {
                    try transition(to: .idle)
                }
                return
            }
            let decision = adjacentDecision ?? M3NativeDecisionPolicy.decision(from: actual?.kind, to: target, context: context)
            switch decision {
            case .ask: try offer(target)
            case .autoStart:
                try transition(to: target.kind == .focus ? .focus : .rest, occurrence: target)
                if context.globalPolicy?.mode == .automatic { try globalStarted() }
            case .confirmSameType:
                try transition(to: target.kind == .focus ? .focus : .rest, occurrence: target)
                lightConfirmation = .init(parentOperationID: command.operationID, executionID: actual!.executionID,
                    occurrenceID: target.occurrenceID, planRevision: target.planRevision, kind: actual!.kind, at: now)
            case .unavailable: throw M3NativeSessionError.invalidAuthority
            }
        }

        mutating func dayBoundary() throws {
            if context.globalPolicy != nil { try globalDayBoundary(); return }
            let intent: M3DayBoundaryIntent = now == origin.coverage.endsAt ? .closePredecessorOnly : .full
            guard let b = try M3DayBoundaryService.prepare(snapshot: snapshot, reading: command.reading,
                globalPolicy: .askFirst, topology: .asymmetric, retryDelay: .fiveMinutes,
                identities: command.boundaryIDs, intent: intent) else { throw M3NativeSessionError.unsupportedMutation }
            // Validate every entry/chain before applying the first close.
            for step in b.steps {
                switch step {
                case let .ask(c):
                    let ids = [c.replacementPending.occurrenceID] + (c.observedMissedRestOccurrences ?? []).map(\.occurrenceID)
                    for id in ids {
                        guard let o = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }) else { throw M3NativeSessionError.invalidJournal }
                        try M3NativeDecisionPolicy.requireAsk(o, in: snapshot, context: context)
                    }
                case let .actual(t):
                    if let id = t.start?.plannedOccurrenceID {
                        let block = try M3NativeReceiptAuthority.plans(snapshot, keepingLocks: true).flatMap(\.blocks).first { $0.id == id }
                        guard block?.startPolicyOverride == .automatic else { throw M3NativeSessionError.unsupportedMutation }
                    }
                }
            }
            var receipts: [M3ActionReceipt] = []
            for step in b.steps {
                let receipt: M3ActionReceipt
                switch step {
                case let .actual(t): receipt = try apply(t, addStep: false)
                case let .ask(c): receipt = try apply(c, addStep: false)
                }
                let tagged = try M3DayBoundaryAuthority.tagging(receipt, owner: b.identities.boundary)
                children[children.count - 1] = tagged
                receipts.append(tagged)
            }
            // The writer installs backlinks only after every child succeeds.
            // Preserve those exact untagged intermediate prefixes, then seal
            // all child receipts together in the completed batch value.
            let taggedByID = Dictionary(uniqueKeysWithValues: receipts.map { ($0.operationID, $0) })
            snapshot = M3NativeReceiptAuthority.changing(snapshot,
                receipts: snapshot.actionReceipts.map { taggedByID[$0.operationID] ?? $0 })
            let authority = M3DayBoundaryAuthority(command: b)
            let receipt = M3ActionReceipt(operationID: b.identities.boundary, requestData: try authority.encodedRequest(),
                resultData: try M3NativeWire.encode(authority.result(from: receipts)))
            children.append(receipt)
            snapshot = M3NativeReceiptAuthority.changing(snapshot, receipts: snapshot.actionReceipts + [receipt])
            prefixes[b.identities.boundary] = snapshot
            steps.append(.boundary(b))
        }

        mutating func claim(channel: M3NativeDeliveryChannel, occurrenceID: UUID, revision: Int,
                            generation: UUID?, until: Date, opening: M3NativeStartedOpening? = nil, protectedEpisode: M3NativeProtectedEpisode? = nil) throws {
            let state = prior.lifecycleState!
            let claimID = id("delivery-claim"), childID = id("delivery-child")
            let claim = M3NativeDeliveryClaim(claimID: claimID, parentOperationID: command.operationID,
                lineageID: origin.lineageID, channel: channel, occurrenceID: occurrenceID, planRevision: revision,
                pendingGenerationID: generation, at: now, eligibleUntil: until,
                lifecycleEpoch: state.epoch, lifecycleRegistrationID: state.registration.id, opening: opening,
                protectedEpisodeGenerationID: protectedEpisode?.generationID, protectedCycle: protectedEpisode?.cycle,
                protectedRevision: protectedEpisode?.revision, expectedSettingsGeneration: settingsGeneration, expectedPolicyGeneration: context.policyGeneration)
            let event = M3ActionEvent(eventID: claimID, idempotencyKey: claimID, occurredAt: now,
                kind: M3NativeDeliveryClaim.eventKind, payload: try M3NativeWire.encode(claim))
            try diagnostic(event, childID: childID)
        }
        mutating func diagnostic(_ event: M3ActionEvent, childID: UUID) throws {
            let child = M3NativeDiagnosticChild(format: "m3-native-session-diagnostic-child", operationID: childID,
                parentOperationID: command.operationID, expectedRevision: snapshot.runtime!.sessionRevision, event: event)
            steps.append(.diagnostic(child))
            append(.init(operationID: childID, requestData: try M3NativeWire.encode(child),
                resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: child.expectedRevision + 1,
                    eventID: event.eventID))), ownedEvents: [event])
        }
        mutating func headsUp(_ token: M3NativeReminderToken) throws {
            guard token.expectedSettingsGeneration == settingsGeneration, token.expectedPolicyGeneration == context.policyGeneration, context.active(snapshot) == nil, token.lineageID == origin.lineageID, token.commitID == prior.command.frameID,
                  token.headsUpAt <= now, now < token.startsAt,
                  let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == token.occurrenceID }),
                  occurrence.planRevision == token.planRevision, occurrence.startsAt == token.startsAt,
                  let day = origin.coverage.days.first(where: { $0.dateKey == occurrence.dateKey }), let w = day.workday else {
                throw M3NativeSessionError.expiredCommand
            }
            try M3NativeDecisionPolicy.requireAsk(occurrence, in: snapshot, context: context)
            let ordered = day.occurrences.sorted { $0.startsAt < $1.startsAt }
            let preceding = ordered.last { $0.endsAt <= occurrence.startsAt && $0.occurrenceID != occurrence.occurrenceID }
            let due = max(occurrence.startsAt.addingTimeInterval(-M3DeadlineSource.advanceInterval), preceding?.endsAt ?? .distantPast, context.closureCut(for: occurrence) ?? .distantPast)
            guard due == token.headsUpAt, due >= w.startsAt, due < occurrence.startsAt,
                  try !claims(snapshot).contains(where: { $0.channel == .headsUp && $0.occurrenceID == token.occurrenceID && $0.planRevision == token.planRevision }) else {
                throw M3NativeSessionError.unsupportedMutation
            }
            try claim(channel: .headsUp, occurrenceID: token.occurrenceID, revision: token.planRevision,
                generation: nil, until: token.startsAt)
        }
        mutating func deliveryResult(_ result: M3NativeDeliveryResult) throws {
            guard let claim = try claims(snapshot).first(where: { $0.claimID == result.claimID }),
                  context.allows(claim, in: snapshot), claim.lineageID == origin.lineageID, claim.at <= now, now < claim.eligibleUntil,
                  claim.lifecycleEpoch == prior.lifecycleState?.epoch,
                  claim.lifecycleRegistrationID == prior.lifecycleState?.registration.id,
                  !snapshot.actionEvents.contains(where: {
                      $0.kind == M3NativeDeliveryResult.eventKind
                        && $0.payload.flatMap { try? M3NativeWire.decode(M3NativeDeliveryResult.self, $0) }?.claimID == claim.claimID
                  }) else { throw M3NativeSessionError.expiredCommand }
            if claim.channel == .finalRetry {
                guard let p = try pending(snapshot), p.status == .awaitingDecision,
                      p.generationID == claim.pendingGenerationID, p.askFirst?.finalRetryAt == claim.at else {
                    throw M3NativeSessionError.expiredCommand
                }
            }
            let eventID = id("delivery-result")
            try diagnostic(.init(eventID: eventID, idempotencyKey: eventID, occurredAt: now,
                kind: M3NativeDeliveryResult.eventKind, payload: try M3NativeWire.encode(result)), childID: id("delivery-result-child"))
        }
    }
}

extension M3NativeAskEpisode.Builder {
    mutating func globalStarted() throws {
        guard context.globalPolicy?.mode == .automatic, let actual,
              let opening = openings.last(where: { $0.actual.executionID == actual.executionID }),
              !opening.manual, let occurrence = opening.occurrence else { throw M3NativeSessionError.invalidAuthority }
        try claim(channel: .started, occurrenceID: occurrence.occurrenceID, revision: occurrence.planRevision,
            generation: nil, until: min(occurrence.endsAt, min(actual.workdaySnapshot!.endsAt, origin.coverage.endsAt)),
            opening: .init(commitID: command.frameID, childOperationID: opening.childOperationID,
                executionID: actual.executionID, occurrence: occurrence, workday: actual.workdaySnapshot!))
    }
}
