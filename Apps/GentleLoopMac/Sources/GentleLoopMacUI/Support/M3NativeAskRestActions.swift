import Foundation
import GentleLoopCore

/// A value bound to one committed Rest opening and its extension predecessor.
struct M3NativeAskRestToken: Codable, Equatable, Sendable {
    let executionID: UUID
    let openingOperationID: UUID
    let expectedPreviousExtensionEventID: UUID?
    var expectedSettingsGeneration: UUID? = nil
    var expectedPolicyGeneration: UUID? = nil
}
enum M3NativeAskRestAction: Codable, Equatable, Sendable {
    case extend(token: M3NativeAskRestToken, seconds: Int)
    case focusNow(token: M3NativeAskRestToken)
    var token: M3NativeAskRestToken {
        switch self { case let .extend(token, _), let .focusNow(token): token }
    }
    static func from(_ operation: M3NativeSessionOperation) -> Self? {
        switch operation {
        case let .askEpisode(.restAction(action)), let .protectedEpisode(.restAction(action)), let .globalEpisode(.restAction(action)): action
        default: nil
        }
    }
}
struct M3NativeAskRestControls: Equatable, Sendable {
    let token: M3NativeAskRestToken
    let numbers: M3NativeRestNumbers
    let availableSeconds: Set<Int>
}

extension M3NativeAskEpisode {
    static func qualifyRestPrefix(_ s: M3DataSnapshot, prior: M3NativeSessionCommit, through end: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws {
        let from = min(prior.checkpoint.at, current(s)?.startedAt ?? prior.checkpoint.at)
        for occurrence in s.plannedOccurrences where occurrence.endsAt >= from && occurrence.startsAt <= end {
            try M3NativeDecisionPolicy.requireAsk(occurrence, in: s, context: context)
        }
    }
    static func restToken(_ s: M3DataSnapshot, context: M3NativeReceiptAuthority.ReplayContext) -> M3NativeAskRestToken? {
        guard let a = current(s), a.kind == .rest, let opening = context.opening(a.executionID), opening.actual == a else { return nil }
        return .init(executionID: a.executionID, openingOperationID: opening.operationID,
            expectedPreviousExtensionEventID: context.progress(a.executionID)?.eventID, expectedSettingsGeneration: context.settingsGeneration, expectedPolicyGeneration: context.policyGeneration)
    }
    /// This permission is recomputed from the canonical root prefix. Neither a
    /// child runtime context nor a caller-selected reason can grant it.
    static func permitsCurrentSync(command c: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                                   before: M3DataSnapshot, prior: M3NativeSessionCommit,
                                   context: M3NativeReceiptAuthority.ReplayContext) throws -> Bool {
        if context.globalPolicy != nil {
            try context.requireExpectedPrefix(before, prior: prior, expectedDigest: c.expectedStateDigest)
        } else {
            guard prior.askProfile == profile && prior.automaticProfile == nil,
                  c.expectedStateDigest == (try M3NativeReceiptAuthority.stateDigest(before)) else { return false }
            try context.requirePrefix(before, prior: prior)
        }
        switch c.operation {
        case .globalEpisode(.reconcile): guard context.globalPolicy != nil else { return false }
        case .askEpisode(.reconcile): guard context.effectiveProtection == nil else { return false }
        case .protectedEpisode(.reconcile), .protectedEpisode(.observe): guard context.effectiveProtection?.mode == .ask else { return false }
        case .protectedSettings, .executionPolicy:
            // The root digest binds the original prefix, but a lifecycle child
            // may replace its opening before the settings cut is reconciled.
            // Only the same canonical opening/session may retain sync permission.
            guard let request = c.lifecycleRequest else { return false }
            if !request.facts.isEmpty {
                let prefix = try M3NativeLifecycleKernel.derive(c, origin: origin, before: before,
                    prior: prior, context: context)
                guard prefix.effects.state.mode == .interactive,
                      prefix.effects.state.sessionID == prior.marker.sessionID,
                      let actual = current(before),
                      prefix.actual.first(where: { $0.endedAt == nil }) == actual else { return false }
            }
        default: return false
        }
        if let ext = context.active(before) { return c.reading.wallTime >= ext.effectiveEndAt && ext.effectiveEndAt >= prior.checkpoint.at }
        return context.recoverySync(in: before, prior: prior, origin: origin)
    }
}

extension M3NativeAskEpisode.Builder {
    mutating func restAction(_ action: M3NativeAskRestAction) throws {
        guard (context.globalPolicy != nil || (prior.askProfile == M3NativeAskEpisode.profile && prior.automaticProfile == nil)),
              context.globalPolicy != nil || context.effectiveProtection == nil || context.effectiveProtection?.mode == .ask,
              try M3NativeAskEpisode.pending(snapshot)?.status != .awaitingDecision,
              action.token == M3NativeAskEpisode.restToken(snapshot, context: context),
              try M3NativeAskEpisode.normalIsCurrent(snapshot, at: now, context: context) else { throw M3NativeSessionError.expiredCommand }
        try M3NativeAskEpisode.qualifyRestPrefix(snapshot, prior: prior, through: now, context: context)
        switch action {
        case let .extend(_, seconds):
            let record = try M3NativeRestExtension.prepare(seconds: seconds, command: command, origin: origin, snapshot: snapshot, context: context)
            try M3NativeAskEpisode.qualifyRestPrefix(snapshot, prior: prior, through: record.effectiveEndAt, context: context)
            try diagnostic(.init(eventID: record.eventID, idempotencyKey: record.eventID, occurredAt: record.at,
                kind: M3NativeRestExtension.eventKind, payload: try M3NativeWire.encode(record)), childID: record.childOperationID)
            extensionRecord = record
        case .focusNow:
            guard let workday = origin.coverage.workday(at: now) else { throw M3NativeSessionError.missingCoverage }
            let occurrence = snapshot.plannedOccurrences.first { $0.dateKey == workday.localDayKey && $0.kind == .focus && $0.startsAt <= now && now < $0.endsAt }
            if let occurrence { try M3NativeDecisionPolicy.requireAsk(occurrence, in: snapshot, context: context) }
            let runtime = M3RuntimeTransitionContext(requestKind: .manualSwitch, targetKind: .focus,
                plannedOccurrenceID: occurrence?.occurrenceID, expectedPredecessor: .execution(actual!.executionID),
                deviceID: command.deviceID, configurationToken: snapshot.runtime!.configuration.base64EncodedString(),
                dateKey: workday.localDayKey, coverageStartAt: workday.startsAt, coverageEndAt: workday.endsAt,
                coverageRuleID: workday.ruleID, coverageRuleRevision: workday.ruleRevision,
                coverageLocalDayKey: workday.localDayKey, coverageTimeZoneIdentifier: workday.timeZoneIdentifier,
                coverageUTCOffsetAtStart: TimeZone(identifier: workday.timeZoneIdentifier)!.secondsFromGMT(for: workday.startsAt), boundOccurrence: occurrence)
            let transition = M3ActualTransition(operationID: id("rest-focus-now"), at: now,
                start: .init(executionID: id("rest-focus-execution"), kind: .focus, plannedOccurrenceID: occurrence?.occurrenceID), runtimeContext: runtime)
            let prefix = snapshot
            openings.append(try M3NativeOpeningVerifier.verify(command: command, origin: origin, transition: transition,
                prefix: prefix, prior: prior, context: context, rootBefore: before))
            _ = try apply(transition)
        }
    }
    /// Decide the final target before the first durable child; a late close
    /// preserves the old U and a successor opens only at this observation.
    mutating func currentTimeSync(closeAt: Date? = nil, blockedRest: Bool = false) throws {
        guard try M3NativeAskEpisode.permitsCurrentSync(command: command, origin: origin, before: before,
            prior: prior, context: context) else { throw M3NativeSessionError.invalidAuthority }
        try M3NativeAskEpisode.qualifyRestPrefix(before, prior: prior, through: now, context: context)
        let workday = origin.coverage.workday(at: now)
        let occurrence = workday.flatMap { w in snapshot.plannedOccurrences.first { $0.dateKey == w.localDayKey && $0.startsAt <= now && now < $0.endsAt } }
        let kind: M3ActualKind? = workday == nil ? nil : blockedRest && occurrence?.kind == .rest ? .idle : occurrence.map { $0.kind == .focus ? .focus : .rest } ?? .idle
        if let edge = closeAt, edge < now { try transition(to: nil, at: edge) }
        if kind == nil {
            if let a = actual { try transition(to: nil, at: min(a.workdaySnapshot!.endsAt, closeAt ?? now)) }
            return
        }
        // A source-wait Idle becomes one final Idle when protection blocks
        // entry; this avoids inventing an intermediate zero-duration point.
        if kind == .idle, actual?.kind == .idle, closeAt == nil { return }
        let prefix = snapshot, count = steps.count
        try transition(to: kind, occurrence: kind == .idle ? nil : occurrence)
        guard case let .actual(t) = steps[count] else { throw M3NativeSessionError.invalidJournal }
        openings.append(try M3NativeOpeningVerifier.verify(command: command, origin: origin, transition: t,
            prefix: prefix, prior: prior, context: context, rootBefore: before))
    }
}
