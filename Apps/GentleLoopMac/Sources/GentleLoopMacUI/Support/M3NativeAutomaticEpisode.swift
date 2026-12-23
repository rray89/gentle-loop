import Foundation
import GentleLoopCore

/// Canonical isolated engineering provenance. It is never global Auto consent.
enum M3NativeAutomaticOperation: Codable, Equatable, Sendable {
    case reconcile
    case manual(M3NativeActualIntent)
    case extendRest(Int)
    case headsUp(M3NativeReminderToken)
    case deliveryResult(M3NativeDeliveryResult)
}
struct M3NativeCompositionBatch: Sendable {
    let steps: [M3NativeAskStep]
    let prefixes: [UUID: M3DataSnapshot]
    let children: [M3ActionReceipt]
}
struct M3NativeValidatedOpening: Codable, Equatable, Sendable {
    let parentOperationID: UUID
    let childOperationID: UUID
    let actual: M3ActualInterval
    let predecessor: UUID?
    let occurrence: M3PlannedOccurrence?
    let temporaryEnd: Date?
    let manual: Bool
}
struct M3NativeAutomaticEffects: Codable, Equatable, Sendable {
    let profile: String
    let events: [M3ActionEvent]
    let openings: [M3NativeValidatedOpening]
}
struct M3NativeStartedOpening: Codable, Equatable, Sendable {
    let commitID: UUID
    let childOperationID: UUID
    let executionID: UUID
    let occurrence: M3PlannedOccurrence
    let workday: M3WorkdaySnapshot
}
struct M3NativeAutomaticCountdown: Equatable, Sendable {
    let occurrence: M3PlannedOccurrence
    let secondsRemaining: Int
    static func value(_ occurrence: M3PlannedOccurrence, previousEnd: Date?, workday: M3WorkdaySnapshot, at now: Date) -> Self? {
        let start = max(occurrence.startsAt.addingTimeInterval(-5), max(previousEnd ?? .distantPast, workday.startsAt))
        guard now.timeIntervalSinceReferenceDate.isFinite, start < occurrence.startsAt,
              now >= start, now < occurrence.startsAt, now < workday.endsAt else { return nil }
        let seconds = Int(ceil(occurrence.startsAt.timeIntervalSince(now)))
        guard (1...5).contains(seconds) else { return nil }
        return .init(occurrence: occurrence, secondsRemaining: seconds)
    }
}

/// This verifier never calls audit, full validation or a store. Replay creates
/// the typed index only from a complete canonical child/prefix relationship.
enum M3NativeOpeningVerifier {
    static func verify(command c: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                       transition t: M3ActualTransition, prefix: M3DataSnapshot, prior: M3NativeSessionCommit,
                       context: M3NativeReceiptAuthority.ReplayContext = .empty, rootBefore: M3DataSnapshot? = nil) throws -> M3NativeValidatedOpening {
        guard let start = t.start, let ctx = t.runtimeContext,
              let w = origin.coverage.workday(at: t.at), c.reading.wallTime == t.at,
              ctx.deviceID == c.deviceID, ctx.configurationToken == prefix.runtime!.configuration.base64EncodedString(),
              ctx.coverageLocalDayKey == w.localDayKey, ctx.coverageStartAt == w.startsAt, ctx.coverageEndAt == w.endsAt,
              ctx.coverageRuleID == w.ruleID, ctx.coverageRuleRevision == w.ruleRevision,
              ctx.coverageTimeZoneIdentifier == w.timeZoneIdentifier, ctx.dateKey == w.localDayKey,
              ctx.coverageUTCOffsetAtStart == TimeZone(identifier: w.timeZoneIdentifier)!.secondsFromGMT(for: w.startsAt),
              ctx.expectedPredecessor == (M3NativeAskEpisode.current(prefix).map({ .execution($0.executionID) }) ?? .noOpenActual) else {
            throw M3NativeSessionError.invalidAuthority
        }
        try ctx.validateShape(for: t)
        if let old = M3NativeAskEpisode.current(prefix), old.startedAt == t.at {
            guard prior.checkpoint.at == t.at, prior.checkpoint.openExecutionID == old.executionID,
                  prior.checkpoint.openKind == old.kind,
                  M3NativeReceiptAuthority.openingOwner(old.executionID, in: prefix) != nil else { throw M3NativeSessionError.invalidJournal }
        }
        let askAction = M3NativeAskRestAction.from(c.operation)
        let askManual: Bool
        if case .focusNow = askAction {
            guard let before = rootBefore, context.globalPolicy != nil || prior.askProfile == M3NativeAskEpisode.profile,
                  c.expectedStateDigest == (try M3NativeReceiptAuthority.stateDigest(before)),
                  askAction?.token == M3NativeAskEpisode.restToken(before, context: context),
                  M3NativeAskEpisode.current(before)?.kind == .rest, start.kind == .focus else { throw M3NativeSessionError.invalidAuthority }
            try context.requirePrefix(before, prior: prior)
            try M3NativeAskEpisode.qualifyRestPrefix(before, prior: prior, through: t.at, context: context)
            askManual = true
        } else { askManual = false }
        let askSync = try rootBefore.map { try M3NativeAskEpisode.permitsCurrentSync(command: c, origin: origin, before: $0, prior: prior, context: context) } ?? false
        let manual: Bool
        if case .automaticEpisode(.manual) = c.operation { manual = true }
        else if case .globalEpisode(.manual) = c.operation { manual = true }
        else if case .globalEpisode(.restNow) = c.operation { manual = true }
        else if case .protectedEpisode(.restNow) = c.operation { manual = true }
        else { manual = askManual }
        guard manual == (ctx.requestKind == .manualSwitch || ctx.requestKind == .endTemporary),
              !manual || M3NativeAskEpisode.current(prefix)?.kind != start.kind else { throw M3NativeSessionError.unsupportedMutation }
        let protectedAskRestNow: Bool
        if context.effectiveProtection?.mode == .ask, case .protectedEpisode(.restNow) = c.operation { protectedAskRestNow = true }
        else { protectedAskRestNow = false }
        if let o = ctx.boundOccurrence {
            if context.globalPolicy != nil {
                try M3NativeDecisionPolicy.requireOccurrence(o, in: prefix)
                guard c.isGlobalEpisode || c.isAuthoredSettings else { throw M3NativeSessionError.invalidAuthority }
            } else if askManual || askSync || protectedAskRestNow || (c.isAuthoredSettings && prior.askProfile == M3NativeAskEpisode.profile) {
                try M3NativeAskEpisode.requireAsk(o, in: prefix)
            } else { try M3NativeAutomaticEpisode.requireAutomatic(o, in: prefix) }
            guard prefix.plannedOccurrences.contains(o), start.plannedOccurrenceID == o.occurrenceID else { throw M3NativeSessionError.invalidAuthority }
            if t.at < o.startsAt {
                let previous = prefix.plannedOccurrences.filter { $0.dateKey == o.dateKey && $0.endsAt <= o.startsAt && $0.occurrenceID != o.occurrenceID }.map(\.endsAt).max()
                guard manual, !askManual, M3NativeAutomaticCountdown.value(o, previousEnd: previous, workday: w, at: t.at) != nil else { throw M3NativeSessionError.expiredCommand }
            } else { guard t.at < o.endsAt else { throw M3NativeSessionError.expiredCommand } }
        } else { guard start.kind == .idle || manual else { throw M3NativeSessionError.invalidAuthority } }
        if askSync, start.kind != .idle {
            guard let expected = try origin.coverage.current(at: t.at, executionID: start.executionID),
                  expected.kind == start.kind, expected.plannedOccurrenceID == start.plannedOccurrenceID else { throw M3NativeSessionError.invalidAuthority }
        }
        let temporaryEnd = manual && start.plannedOccurrenceID == nil && start.kind != .idle
            ? min(w.endsAt, prefix.plannedOccurrences.filter { $0.dateKey == w.localDayKey && $0.startsAt > t.at }.map(\.startsAt).min() ?? w.endsAt) : nil
        let row = M3ActualInterval(executionID: start.executionID, kind: start.kind, startedAt: t.at,
            endedAt: nil, plannedOccurrenceID: start.plannedOccurrenceID, reasonCode: "nativeTransition", workdaySnapshot: w)
        return .init(parentOperationID: c.operationID, childOperationID: t.operationID, actual: row,
            predecessor: M3NativeAskEpisode.current(prefix)?.executionID, occurrence: ctx.boundOccurrence,
            temporaryEnd: temporaryEnd, manual: manual)
    }
}

enum M3NativeAutomaticEpisode {
    static let profile = "isolated-explicit-automatic-v1"
    struct Result: Sendable {
        let snapshot: M3DataSnapshot
        let batch: M3NativeCompositionBatch
        let revisionOwners: [UUID]
        let points: [M3NativeRetiredPoint]
        let effects: M3NativeAutomaticEffects
        let origin: M3NativeSessionOrigin
        let before: M3DataSnapshot
        var extensionRecord: M3NativeRestExtension? = nil
    }
    static func requireAutomatic(_ o: M3PlannedOccurrence, in s: M3DataSnapshot) throws {
        guard let p = try M3NativeReceiptAuthority.plans(s, keepingLocks: true).first(where: { $0.date.storageKey == o.dateKey }),
              p.revision == o.planRevision, p.blocks.first(where: { $0.id == o.occurrenceID })?.startPolicyOverride == .automatic else {
            throw M3NativeSessionError.unsupportedMutation
        }
    }
    static func opening(_ s: M3DataSnapshot, executionID: UUID) throws -> M3NativeValidatedOpening? {
        for receipt in s.actionReceipts where M3NativeWire.isRoot(receipt.requestData) {
            guard let command = try? M3NativeWire.decode(M3NativeSessionCommand.self, receipt.requestData), command.format == M3NativeWire.requestFormat else { continue }
            let value = try M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData)
            if let fact = try M3NativeReceiptAuthority.openingFacts(value.effects).first(where: { $0.actual.executionID == executionID }) { return fact }
        }
        return nil
    }
    static func boundary(_ s: M3DataSnapshot, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Date? {
        try context.requireEvents(s)
        if context.globalPolicy != nil { return try M3NativeAskEpisode.executionBoundary(s, context: context) }
        if let ext = context.active(s) { return ext.effectiveEndAt }
        guard let a = M3NativeAskEpisode.current(s), let w = a.workdaySnapshot else { return nil }
        if let id = a.plannedOccurrenceID {
            guard let o = s.plannedOccurrences.first(where: { $0.occurrenceID == id }) else { throw M3NativeSessionError.invalidJournal }
            return min(o.endsAt, w.endsAt)
        }
        if let fact = try opening(s, executionID: a.executionID), let end = fact.temporaryEnd { return end }
        guard a.kind == .idle else { throw M3NativeSessionError.invalidAuthority }
        return min(w.endsAt, s.plannedOccurrences.filter { $0.dateKey == w.localDayKey && $0.startsAt > a.startedAt }.map(\.startsAt).min() ?? w.endsAt)
    }
    static func normalIsCurrent(_ s: M3DataSnapshot, at now: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Bool {
        if let a = M3NativeAskEpisode.current(s), let id = a.plannedOccurrenceID {
            guard let o = s.plannedOccurrences.first(where: { $0.occurrenceID == id }) else { throw M3NativeSessionError.invalidJournal }
            try M3NativeDecisionPolicy.requireAutomatic(o, in: s, context: context)
        }
        if let edge = try boundary(s, context: context) { return now < edge }
        return try (context.protectedCoverage ?? M3NativeCoverage.capture(s, at: now)).workday(at: now) == nil
    }
    static func qualifyPrefix(_ s: M3DataSnapshot, prior: M3NativeSessionCommit, at now: Date, through future: Date? = nil, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws {
        let start = min(prior.checkpoint.at, M3NativeAskEpisode.current(s)?.startedAt ?? prior.checkpoint.at)
        let end = max(now, future ?? now)
        for o in s.plannedOccurrences where o.endsAt > start && o.startsAt <= end { try M3NativeDecisionPolicy.requireAutomatic(o, in: s, context: context) }
    }
    static func nextOccurrence(_ s: M3DataSnapshot, at now: Date) -> M3PlannedOccurrence? {
        let bound = M3NativeAskEpisode.current(s)?.plannedOccurrenceID
        return s.plannedOccurrences.filter { $0.startsAt > now && $0.occurrenceID != bound }.min { $0.startsAt < $1.startsAt }
    }
    static func previousEnd(_ s: M3DataSnapshot, for o: M3PlannedOccurrence, context: M3NativeReceiptAuthority.ReplayContext = .empty) -> Date? {
        let saved = s.plannedOccurrences.filter { $0.dateKey == o.dateKey && $0.endsAt <= o.startsAt && $0.occurrenceID != o.occurrenceID }.map(\.endsAt).max()
        return [saved, context.closureCut(for: o)].compactMap { $0 }.max()
    }
    static func reminder(_ s: M3DataSnapshot, audit: M3NativeReceiptAuthority, at now: Date, generation: UInt64) throws -> M3NativeReminderToken? {
        guard audit.context.active(s) == nil, let o = nextOccurrence(s, at: now), let w = audit.origin.coverage.workday(at: o.startsAt) else { return nil }
        try qualifyPrefix(s, prior: audit.latest, at: now, through: o.startsAt, context: audit.context)
        let at = max(o.startsAt.addingTimeInterval(-M3DeadlineSource.advanceInterval), previousEnd(s, for: o, context: audit.context) ?? .distantPast)
        guard at >= w.startsAt, at < o.startsAt,
              try !M3NativeAskEpisode.claims(s).contains(where: { $0.channel == .headsUp && $0.occurrenceID == o.occurrenceID && $0.planRevision == o.planRevision }) else { return nil }
        return .init(lineageID: audit.origin.lineageID, commitID: audit.latest.command.frameID,
            occurrenceID: o.occurrenceID, planRevision: o.planRevision, headsUpAt: at, startsAt: o.startsAt, expectedSettingsGeneration: audit.context.settingsGeneration, expectedPolicyGeneration: audit.context.policyGeneration)
    }
    static func nextWake(_ s: M3DataSnapshot, audit: M3NativeReceiptAuthority, at now: Date, generation: UInt64) throws -> M3NativeAskWake? {
        guard now < audit.origin.coverage.endsAt else { return nil }
        if let ext = audit.context.active(s) {
            return .init(generation: generation, commitID: audit.latest.command.frameID,
                at: max(now, ext.effectiveEndAt), kind: .structural, reminder: nil)
        }
        var choices: [M3NativeAskWake] = []
        func add(_ at: Date, _ kind: M3NativeAskWake.Kind, _ reminder: M3NativeReminderToken? = nil) {
            if at > now { choices.append(.init(generation: generation, commitID: audit.latest.command.frameID, at: at, kind: kind, reminder: reminder)) }
        }
        if let end = try boundary(s, context: audit.context) {
            if end <= now { return .init(generation: generation, commitID: audit.latest.command.frameID, at: now, kind: .structural, reminder: nil) }
            add(end, .structural)
        } else if audit.origin.coverage.workday(at: now) != nil {
            return .init(generation: generation, commitID: audit.latest.command.frameID, at: now, kind: .structural, reminder: nil)
        } else if let w = audit.origin.coverage.days.compactMap(\.workday).filter({ $0.startsAt > now }).min(by: { $0.startsAt < $1.startsAt }) { add(w.startsAt, .structural) }
        if let o = nextOccurrence(s, at: now), let w = audit.origin.coverage.workday(at: o.startsAt) {
            try qualifyPrefix(s, prior: audit.latest, at: now, through: o.startsAt, context: audit.context)
            add(o.startsAt, .structural)
            add(max(o.startsAt.addingTimeInterval(-5), max(previousEnd(s, for: o, context: audit.context) ?? .distantPast, w.startsAt)), .countdown)
        }
        if let token = try reminder(s, audit: audit, at: now, generation: generation) { add(token.headsUpAt, .headsUp, token) }
        add(audit.origin.coverage.endsAt, .structural)
        return choices.min { $0.at == $1.at ? $0.kind.rawValue < $1.kind.rawValue : $0.at < $1.at }
    }
}
