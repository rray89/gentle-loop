import Foundation
import GentleLoopCore

/// Common canonical temporal admission, shared by proof and lifecycle readers.
enum M3NativeTemporalFrontier {
    static func current(_ s: M3DataSnapshot, prior: M3NativeSessionCommit, at now: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Bool {
        if let protection = context.protection, let coverage = context.protectedCoverage {
            return try M3NativeProtectedRest.current(s, state: protection, at: now, context: context, coverage: coverage)
        }
        if context.globalPolicy != nil { return try M3NativeGlobalEpisode.normalIsCurrent(s, at: now, context: context) }
        if prior.automaticProfile != nil {
            try M3NativeAutomaticEpisode.qualifyPrefix(s, prior: prior, at: now)
            return try M3NativeAutomaticEpisode.normalIsCurrent(s, at: now, context: context)
        }
        if prior.askProfile != nil {
            if context.active(s) != nil || M3NativeAskEpisode.current(s).flatMap({ context.opening($0.executionID)?.temporaryEnd }) != nil {
                try M3NativeAskEpisode.qualifyRestPrefix(s, prior: prior, through: now)
            }
            return try M3NativeAskEpisode.normalIsCurrent(s, at: now, context: context)
        }
        return true
    }
    static func boundary(_ s: M3DataSnapshot, prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Date? {
        if let protection = context.protection, let coverage = context.protectedCoverage {
            return try M3NativeProtectedRest.boundary(s, state: protection, context: context, coverage: coverage)
        }
        if context.globalPolicy != nil { return try M3NativeAskEpisode.executionBoundary(s, context: context) }
        if prior.automaticProfile != nil { return try M3NativeAutomaticEpisode.boundary(s, context: context) }
        if prior.askProfile != nil { return try M3NativeAskEpisode.executionBoundary(s, context: context) }
        return nil
    }
}

extension M3NativeAutomaticEpisode {
    static func derive(_ operation: M3NativeAutomaticOperation, command: M3NativeSessionCommand,
                       origin: M3NativeSessionOrigin, before: M3DataSnapshot,
                       prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Result {
        try context.requirePrefix(before, prior: prior)
        try M3NativeAskEpisode.requirePrivate(command, prior: prior)
        guard origin.domain == "isolated", prior.askProfile == nil,
              prior.automaticProfile == nil || prior.automaticProfile == profile,
              try M3NativeAskEpisode.pending(before) == nil else { throw M3NativeSessionError.invalidAuthority }
        try qualifyPrefix(before, prior: prior, at: command.reading.wallTime, through: nextOccurrence(before, at: command.reading.wallTime)?.startsAt)
        var b = AutomaticBuilder(base: .init(command: command, origin: origin, snapshot: before, prior: prior, context: context), context: context)
        switch operation {
        case .reconcile: try b.reconcile()
        case let .manual(intent):
            guard try normalIsCurrent(before, at: b.base.now, context: context) else { throw M3NativeSessionError.expiredCommand }
            try b.manual(intent)
        case let .extendRest(seconds):
            guard prior.automaticProfile == profile else { throw M3NativeSessionError.invalidAuthority }
            let record = try M3NativeRestExtension.prepare(seconds: seconds, command: command, origin: origin, snapshot: before, context: context)
            try qualifyPrefix(before, prior: prior, at: b.base.now, through: record.effectiveEndAt)
            try b.base.diagnostic(.init(eventID: record.eventID, idempotencyKey: record.eventID, occurredAt: record.at,
                kind: M3NativeRestExtension.eventKind, payload: try M3NativeWire.encode(record)), childID: record.childOperationID)
            b.extensionRecord = record
        case let .headsUp(token):
            guard try normalIsCurrent(before, at: b.base.now, context: context) else { throw M3NativeSessionError.expiredCommand }
            try b.headsUp(token)
        case let .deliveryResult(result):
            guard try normalIsCurrent(before, at: b.base.now, context: context) else { throw M3NativeSessionError.expiredCommand }
            try b.deliveryResult(result)
        }
        if operation == .reconcile, prior.automaticProfile == nil, b.base.owners.isEmpty {
            // First acceptance changes canonical provenance even when the
            // recovered Actual is already current. The root owns this sole
            // revision; no child, row restart, delivery or periodic refresh.
            b.base.owners.append(command.operationID)
            b.base.snapshot = M3NativeReceiptAuthority.changing(b.base.snapshot,
                revision: b.base.snapshot.runtime!.sessionRevision + 1)
        }
        return .init(snapshot: b.base.snapshot,
            batch: .init(steps: b.base.steps, prefixes: b.base.prefixes, children: b.base.children),
            revisionOwners: b.base.owners, points: b.base.points,
            effects: .init(profile: profile, events: b.base.events, openings: b.openings), origin: origin, before: before, extensionRecord: b.extensionRecord)
    }
    struct AutomaticBuilder {
        // Reuse only exact atomic row/child projection; no Ask decision/profile.
        var base: M3NativeAskEpisode.Builder
        let context: M3NativeReceiptAuthority.ReplayContext
        var extensionRecord: M3NativeRestExtension?
        var openings: [M3NativeValidatedOpening] = []
        mutating func transition(to kind: M3ActualKind?, occurrence: M3PlannedOccurrence? = nil, at: Date? = nil) throws {
            let prefix = base.snapshot
            try base.transition(to: kind, occurrence: occurrence, at: at)
            if case let .actual(t) = base.steps.last, t.start != nil {
                openings.append(try M3NativeOpeningVerifier.verify(command: base.command, origin: base.origin, transition: t, prefix: prefix, prior: base.prior, context: context, rootBefore: base.before))
            }
        }
        mutating func reconcile() throws {
            let now = base.now
            if context.globalPolicy != nil, let ext = context.active(base.snapshot) {
                if now < ext.effectiveEndAt { return }
                try base.currentTimeSync(closeAt: ext.effectiveEndAt); openings += base.openings; return
            }
            if let old = base.actual, now >= old.workdaySnapshot!.endsAt {
                let trackedEnd = old.workdaySnapshot!.endsAt
                if let edge = try boundary(base.snapshot, context: context), edge < trackedEnd {
                    // A missed ordinary/temporary edge is not permission to
                    // extend that row through the rest of its Workday.
                    try transition(to: nil, at: edge)
                }
                if base.actual != nil || base.origin.coverage.workday(at: now) != nil { try dayBoundary() }
                try started(); return
            }
            guard let w = base.origin.coverage.workday(at: now) else { return }
            if let edge = try boundary(base.snapshot, context: context), now < edge { return }
            let target = base.snapshot.plannedOccurrences.first { $0.dateKey == w.localDayKey && $0.startsAt <= now && now < $0.endsAt }
            // Decide final target before any child. Late close does not create
            // an intermediate now-Idle that would need a fake committed point.
            if let old = base.actual, let edge = try boundary(base.snapshot, context: context), edge < now {
                guard edge >= base.prior.checkpoint.at, edge >= old.startedAt else { throw M3NativeSessionError.clockBeforeEvidence }
                try transition(to: nil, at: edge)
            }
            try transition(to: target.map { $0.kind == .focus ? .focus : .rest } ?? .idle, occurrence: target)
            try started()
        }
        mutating func dayBoundary() throws {
            if context.globalPolicy != nil { try base.globalDayBoundary(); openings += base.openings; return }
            let intent: M3DayBoundaryIntent = base.now == base.origin.coverage.endsAt ? .closePredecessorOnly : .full
            guard let b = try M3DayBoundaryService.prepare(snapshot: base.snapshot, reading: base.command.reading,
                globalPolicy: .automatic, topology: .asymmetric, retryDelay: .oneMinute,
                identities: base.command.boundaryIDs, intent: intent) else { throw M3NativeSessionError.unsupportedMutation }
            for step in b.steps {
                guard case let .actual(t) = step else { throw M3NativeSessionError.unsupportedMutation }
                if let id = t.start?.plannedOccurrenceID {
                    guard let o = base.snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }) else { throw M3NativeSessionError.invalidAuthority }
                    try M3NativeDecisionPolicy.requireAutomatic(o, in: base.snapshot, context: context)
                }
            }
            var receipts: [M3ActionReceipt] = []
            for step in b.steps {
                guard case let .actual(t) = step else { throw M3NativeSessionError.invalidAuthority }
                if t.start != nil { openings.append(try M3NativeOpeningVerifier.verify(command: base.command, origin: base.origin, transition: t, prefix: base.snapshot, prior: base.prior, context: self.context, rootBefore: base.before)) }
                let receipt = try base.apply(t, addStep: false)
                let tagged = try M3DayBoundaryAuthority.tagging(receipt, owner: b.identities.boundary)
                base.children[base.children.count - 1] = tagged; receipts.append(tagged)
            }
            let tagged = Dictionary(uniqueKeysWithValues: receipts.map { ($0.operationID, $0) })
            base.snapshot = M3NativeReceiptAuthority.changing(base.snapshot, receipts: base.snapshot.actionReceipts.map { tagged[$0.operationID] ?? $0 })
            let authority = M3DayBoundaryAuthority(command: b)
            let receipt = M3ActionReceipt(operationID: b.identities.boundary, requestData: try authority.encodedRequest(), resultData: try M3NativeWire.encode(authority.result(from: receipts)))
            base.children.append(receipt)
            base.snapshot = M3NativeReceiptAuthority.changing(base.snapshot, receipts: base.snapshot.actionReceipts + [receipt])
            base.prefixes[b.identities.boundary] = base.snapshot; base.steps.append(.boundary(b))
        }
        mutating func manual(_ intent: M3NativeActualIntent) throws {
            let now = base.now
            guard let w = base.origin.coverage.workday(at: now) else { throw M3NativeSessionError.missingCoverage }
            let kind: M3ActualKind, request: M3RuntimeRequestKind
            switch intent {
            case .manualFocus: kind = .focus; request = .manualSwitch
            case .manualRest: kind = .rest; request = .manualSwitch
            case .endTemporary:
                guard let a = base.actual, let fact = try opening(base.snapshot, executionID: a.executionID), fact.temporaryEnd != nil else { throw M3NativeSessionError.unsupportedMutation }
                kind = .idle; request = .endTemporary
            case .leaveTracking: throw M3NativeSessionError.unsupportedMutation
            }
            guard base.actual?.kind != kind else { throw M3NativeSessionError.unsupportedMutation }
            var occurrence: M3PlannedOccurrence?
            if request == .manualSwitch {
                occurrence = base.snapshot.plannedOccurrences.first { $0.startsAt <= now && now < $0.endsAt && ($0.kind == .focus ? M3ActualKind.focus : .rest) == kind }
                if occurrence == nil, let next = nextOccurrence(base.snapshot, at: now),
                   (next.kind == .focus ? M3ActualKind.focus : .rest) == kind,
                   M3NativeAutomaticCountdown.value(next, previousEnd: previousEnd(base.snapshot, for: next, context: context), workday: w, at: now) != nil {
                    try qualifyPrefix(base.snapshot, prior: base.prior, at: now, through: next.startsAt); occurrence = next
                }
            }
            let op = base.id("automatic-manual"), execution = base.id("automatic-manual-execution")
            let context = M3RuntimeTransitionContext(requestKind: request, targetKind: kind,
                plannedOccurrenceID: occurrence?.occurrenceID, expectedPredecessor: base.actual.map { .execution($0.executionID) } ?? .noOpenActual,
                deviceID: base.command.deviceID, configurationToken: base.snapshot.runtime!.configuration.base64EncodedString(),
                dateKey: w.localDayKey, coverageStartAt: w.startsAt, coverageEndAt: w.endsAt,
                coverageRuleID: w.ruleID, coverageRuleRevision: w.ruleRevision, coverageLocalDayKey: w.localDayKey,
                coverageTimeZoneIdentifier: w.timeZoneIdentifier, coverageUTCOffsetAtStart: TimeZone(identifier: w.timeZoneIdentifier)!.secondsFromGMT(for: w.startsAt), boundOccurrence: occurrence)
            let t = M3ActualTransition(operationID: op, at: now, start: .init(executionID: execution, kind: kind, plannedOccurrenceID: occurrence?.occurrenceID), runtimeContext: context)
            openings.append(try M3NativeOpeningVerifier.verify(command: base.command, origin: base.origin, transition: t, prefix: base.snapshot, prior: base.prior, context: self.context, rootBefore: base.before))
            _ = try base.apply(t)
        }
        mutating func claim(_ channel: M3NativeDeliveryChannel, occurrence: M3PlannedOccurrence, until: Date, opening: M3NativeStartedOpening? = nil) throws {
            let state = base.prior.lifecycleState!
            let id = base.id("automatic-claim"), child = base.id("automatic-claim-child")
            let claim = M3NativeDeliveryClaim(claimID: id, parentOperationID: base.command.operationID,
                lineageID: base.origin.lineageID, channel: channel, occurrenceID: occurrence.occurrenceID,
                planRevision: occurrence.planRevision, pendingGenerationID: nil, at: base.now, eligibleUntil: until,
                lifecycleEpoch: state.epoch, lifecycleRegistrationID: state.registration.id, opening: opening, expectedSettingsGeneration: base.settingsGeneration, expectedPolicyGeneration: context.policyGeneration)
            try base.diagnostic(.init(eventID: id, idempotencyKey: id, occurredAt: base.now,
                kind: M3NativeDeliveryClaim.eventKind, payload: try M3NativeWire.encode(claim)), childID: child)
        }
        mutating func started() throws {
            guard let a = base.actual, let fact = openings.first(where: { $0.actual.executionID == a.executionID }),
                  !fact.manual, let o = fact.occurrence, a.startedAt == base.now, let w = a.workdaySnapshot else { return }
            try claim(.started, occurrence: o, until: min(o.endsAt, min(w.endsAt, base.origin.coverage.endsAt)),
                opening: .init(commitID: base.command.frameID, childOperationID: fact.childOperationID,
                    executionID: a.executionID, occurrence: o, workday: w))
        }
        mutating func headsUp(_ token: M3NativeReminderToken) throws {
            guard context.active(base.snapshot) == nil else { throw M3NativeSessionError.expiredCommand }
            guard token.expectedSettingsGeneration == base.settingsGeneration, token.expectedPolicyGeneration == context.policyGeneration, token.lineageID == base.origin.lineageID, token.commitID == base.prior.command.frameID,
                  token.headsUpAt <= base.now, base.now < token.startsAt,
                  let o = nextOccurrence(base.snapshot, at: base.now), o.occurrenceID == token.occurrenceID,
                  o.planRevision == token.planRevision, o.startsAt == token.startsAt,
                  let w = base.origin.coverage.workday(at: o.startsAt) else { throw M3NativeSessionError.expiredCommand }
            try qualifyPrefix(base.snapshot, prior: base.prior, at: base.now, through: o.startsAt, context: context)
            let due = max(o.startsAt.addingTimeInterval(-M3DeadlineSource.advanceInterval), previousEnd(base.snapshot, for: o, context: context) ?? .distantPast)
            guard due == token.headsUpAt, due >= w.startsAt, due < o.startsAt,
                  try !M3NativeAskEpisode.claims(base.snapshot).contains(where: { $0.channel == .headsUp && $0.occurrenceID == o.occurrenceID && $0.planRevision == o.planRevision }) else { throw M3NativeSessionError.expiredCommand }
            try claim(.headsUp, occurrence: o, until: o.startsAt)
        }
        mutating func deliveryResult(_ result: M3NativeDeliveryResult) throws {
            guard let claim = try M3NativeAskEpisode.claims(base.snapshot).first(where: { $0.claimID == result.claimID }), context.allows(claim, in: base.snapshot) else { throw M3NativeSessionError.expiredCommand }
            guard claim.channel != .finalRetry else { throw M3NativeSessionError.invalidAuthority }
            if claim.channel == .started { guard claim.opening?.commitID == base.prior.command.frameID else { throw M3NativeSessionError.expiredCommand } }
            try base.deliveryResult(result)
        }
    }
}
