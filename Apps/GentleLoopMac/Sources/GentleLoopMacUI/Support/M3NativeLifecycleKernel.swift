import Foundation
import GentleLoopCore

/// Pure replay of source-qualified facts. This has no issuer and no store access.
enum M3NativeLifecycleKernel {
    struct AwayEvidence: Codable, Equatable, Sendable {
        let registration: M3NativeLifecycleRegistration
        let openingOperationID: UUID
        let facts: [M3NativeLifecycleFact]
    }
    struct GapEvidence: Codable, Equatable, Sendable {
        let operationID: UUID; let priorCommitID: UUID
        let from: Date; let to: Date; let classification: A17EvidenceClass
    }
    struct Result {
        let actual: [M3ActualInterval]; let lifecycle: [M3LifecycleInterval]
        let fresh: [M3ActualInterval]; let closed: [M3ActualInterval]; let points: [M3NativeRetiredPoint]
        let newLifecycle: [M3LifecycleInterval]; let effects: M3NativeLifecycleEffects
    }
    static func requireContinuation(_ c: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                                    prior: M3NativeSessionCommit?) throws {
        if c.operation == .lifecycle || c.lifecycleRequest != nil || prior?.lifecycleState != nil {
            guard origin.domain == "isolated", c.domain == "isolated", let prior, let r = c.lifecycleRequest,
                  r.registration.root == c.root, r.registration.executorScope == c.executorScope,
                  r.registration.process == c.process, r.registration.clockScopeID == c.reading.continuousTime.scopeID,
                  r.registration.provenance == "isolated-debug-facts", r.expectedSessionID == prior.marker.sessionID else {
                throw M3NativeSessionError.invalidAuthority
            }
            if c.isLifecycleBaseline {
                guard r.facts.first?.sequence == 1, r.epoch == UInt64(r.facts.count) + 1,
                      prior.lifecycleState?.registration.id != r.registration.id,
                      prior.lifecycleState?.registration.incarnation != r.registration.incarnation else {
                    throw M3NativeSessionError.invalidAuthority
                }
            } else {
                guard let state = prior.lifecycleState, r.registration == state.registration,
                      state.sessionID == prior.marker.sessionID,
                      state.epoch <= UInt64.max - UInt64(r.facts.count),
                      r.epoch == state.epoch + UInt64(r.facts.count) else { throw M3NativeSessionError.invalidAuthority }
                if c.operation != .lifecycle && !c.isAuthoredSettings {
                    guard c.operation != .beginOrRecover, r.facts.isEmpty, state.mode == .interactive else {
                        throw M3NativeSessionError.invalidAuthority
                    }
                }
            }
            guard c.operation == .lifecycle || c.isAuthoredSettings || r.facts.isEmpty else { throw M3NativeSessionError.invalidAuthority }
        }
    }
    static func derive(_ c: M3NativeSessionCommand, origin: M3NativeSessionOrigin, before: M3DataSnapshot,
                       prior: M3NativeSessionCommit, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws -> Result {
        guard c.operation == .lifecycle || c.isAuthoredSettings, let request = c.lifecycleRequest else { throw M3NativeSessionError.invalidAuthority }
        let now = c.reading.wallTime, baseline = c.isLifecycleBaseline
        if !baseline, context.globalPolicy == nil, prior.automaticProfile != nil, prior.lifecycleState?.mode == .interactive {
            try M3NativeAutomaticEpisode.qualifyPrefix(before, prior: prior, at: request.facts.first?.observed.wallTime ?? now)
        }
        let old = prior.lifecycleState
        var actual = before.actualIntervals, life = before.lifecycleIntervals
        var points: [M3NativeRetiredPoint] = [], rawPoints: [M3NativeRetiredLifecyclePoint] = []
        var reasons = baseline ? Set<M3AwayReason>() : Set(old?.activeReasons ?? [])
        var mode: M3NativeLifecycleMode = baseline ? .unproved : (old?.mode ?? .unproved)
        var rawID: UUID? = baseline ? nil : old?.lifecycleIntervalID
        var reliableEnd: Date? = baseline ? nil : old?.reliableCauseEnd
        var sequence: UInt64 = baseline ? 0 : (old?.sequence ?? 0)
        var eventID = baseline ? request.facts[0].eventID : old!.eventID
        let session = baseline ? M3NativeWire.id(c.operationID, "session") : prior.marker.sessionID
        var cursor = prior.checkpoint.at
        var lastReading = baseline ? nil : prior.command.reading
        var ordinal = 0
        // R2-F2-N1/F1: a saved global lineage ends at the
        // structural tracking end fixed by its adoption. Lifecycle facts are still
        // recorded, but open no Actual on a Workday starting at or after it.
        let trackingEnd = context.globalTrackingEnd
        func ended(_ w: M3WorkdaySnapshot) -> Bool { trackingEnd.map { w.startsAt >= $0 } == true }
        func id(_ label: String) -> UUID { ordinal += 1; return M3NativeWire.id(c.operationID, "\(label)-\(ordinal)") }
        func closeActual(_ at: Date) throws {
            guard let a = actual.first(where: { $0.endedAt == nil }) else { return }
            guard at >= a.startedAt, let w = a.workdaySnapshot, at <= w.endsAt else {
                throw M3NativeSessionError.unsupportedMutation
            }
            actual.removeAll { $0.executionID == a.executionID }
            if at == a.startedAt {
                if before.actualIntervals.contains(where: { $0.executionID == a.executionID }) {
                    guard before.actualIntervals.contains(a), prior.checkpoint.at == at,
                          prior.checkpoint.openExecutionID == a.executionID, prior.checkpoint.openKind == a.kind,
                          let opening = M3NativeReceiptAuthority.openingOwner(a.executionID, in: before) else {
                        throw M3NativeSessionError.invalidJournal
                    }
                    points.append(.init(original: a, openingOperationID: opening, checkpointCommitID: prior.command.frameID, at: at))
                }
            } else { actual.append(M3NativeReceiptAuthority.closing(a, at: at)) }
        }
        func raw(_ intervalID: UUID) throws -> M3LifecycleInterval {
            guard let value = life.first(where: { $0.intervalID == intervalID && $0.kind == .away && $0.endedAt == nil }) else {
                throw M3NativeSessionError.invalidJournal
            }; return value
        }
        func updateRaw(_ fact: M3NativeLifecycleFact) throws {
            guard let rawID else { return }
            let row = try raw(rawID)
            guard let payload = row.evidencePayload else { throw M3NativeSessionError.invalidJournal }
            let evidence = try M3NativeWire.decode(AwayEvidence.self, payload)
            guard evidence.registration == request.registration else { throw M3NativeSessionError.invalidJournal }
            life.removeAll { $0.intervalID == rawID }
            life.append(.init(intervalID: row.intervalID, kind: .away, startedAt: row.startedAt, endedAt: nil,
                reasonCode: row.reasonCode, evidencePayload: try M3NativeWire.encode(AwayEvidence(
                    registration: evidence.registration, openingOperationID: evidence.openingOperationID, facts: evidence.facts + [fact]))))
        }
        func closeRaw(_ at: Date) throws {
            guard let intervalID = rawID else { return }
            let row = try raw(intervalID)
            guard at >= row.startedAt else { throw M3NativeSessionError.clockBeforeEvidence }
            life.removeAll { $0.intervalID == intervalID }
            if at == row.startedAt {
                if let original = before.lifecycleIntervals.first(where: { $0.intervalID == intervalID }) {
                    guard original.endedAt == nil, original.startedAt == at, prior.checkpoint.at == at,
                          prior.lifecycleState?.lifecycleIntervalID == intervalID, let payload = original.evidencePayload else {
                        throw M3NativeSessionError.invalidJournal
                    }
                    let e = try M3NativeWire.decode(AwayEvidence.self, payload)
                    guard before.actionReceipts.contains(where: { $0.operationID == e.openingOperationID }),
                          e.registration == prior.lifecycleState?.registration else { throw M3NativeSessionError.invalidJournal }
                    rawPoints.append(.init(original: original, openingOperationID: e.openingOperationID,
                        checkpointCommitID: prior.command.frameID, at: at))
                }
            } else {
                life.append(.init(intervalID: row.intervalID, kind: .away, startedAt: row.startedAt, endedAt: at,
                    reasonCode: row.reasonCode, evidencePayload: row.evidencePayload))
            }
            rawID = nil
        }
        func openRaw(_ at: Date, facts: [M3NativeLifecycleFact]) throws {
            let intervalID = id("raw-away")
            rawID = intervalID
            life.append(.init(intervalID: intervalID, kind: .away, startedAt: at, endedAt: nil,
                reasonCode: "nativeLifecycleDefiniteCause", evidencePayload: try M3NativeWire.encode(AwayEvidence(
                    registration: request.registration, openingOperationID: c.operationID, facts: facts))))
        }
        func gap(_ from: Date, _ to: Date, classification: A17EvidenceClass = .unknown) throws {
            guard from <= to else { throw M3NativeSessionError.clockBeforeEvidence }
            let evidence = try M3NativeWire.encode(GapEvidence(operationID: c.operationID, priorCommitID: prior.command.frameID,
                from: from, to: to, classification: classification))
            for w in origin.coverage.days.compactMap(\.workday) where !ended(w) {
                let start = max(from, max(w.startsAt, origin.coverage.startsAt)), end = min(to, w.endsAt)
                guard start < end else { continue }
                actual.append(.init(executionID: id("gap-actual"), kind: classification == .unknown ? .unknown : .unavailable,
                    startedAt: start, endedAt: end, plannedOccurrenceID: nil, reasonCode: "nativeLifecycleUnprovedGap",
                    evidencePayload: evidence, workdaySnapshot: w))
                life.append(.init(intervalID: id("gap-life"), kind: classification == .unknown ? .unknown : .unavailable,
                    startedAt: start, endedAt: end, reasonCode: "nativeLifecycleUnprovedGap", evidencePayload: evidence))
            }
        }
        func away(_ from: Date, _ to: Date, keepOpen: Bool) throws {
            guard from <= to, let intervalID = rawID else { throw M3NativeSessionError.invalidJournal }
            let rawRow = try raw(intervalID)
            if let a = actual.first(where: { $0.endedAt == nil }), a.workdaySnapshot!.endsAt <= from {
                try closeActual(a.workdaySnapshot!.endsAt)
            }
            for w in origin.coverage.days.compactMap(\.workday) where !ended(w) {
                let start = max(from, max(rawRow.startedAt, max(w.startsAt, origin.coverage.startsAt)))
                let end = min(to, w.endsAt)
                let isCurrent = keepOpen && to < origin.coverage.endsAt && w.startsAt <= to && to < w.endsAt
                guard start < end || isCurrent || (start == end && actual.first(where: { $0.endedAt == nil })?.workdaySnapshot == w) else { continue }
                if let a = actual.first(where: { $0.endedAt == nil }) {
                    guard a.kind == .away, a.workdaySnapshot == w else {
                        // Only the preceding day's Away may be present here.
                        if a.workdaySnapshot!.endsAt <= start { try closeActual(a.workdaySnapshot!.endsAt) }
                        else { throw M3NativeSessionError.invalidJournal }
                        continue
                    }
                    if !isCurrent { try closeActual(end) }
                } else if start < end || (start == end && isCurrent) {
                    actual.append(.init(executionID: id("away-actual"), kind: .away, startedAt: start,
                        endedAt: isCurrent ? nil : end, plannedOccurrenceID: nil, reasonCode: "nativeLifecycleAway",
                        evidencePayload: try M3NativeWire.encode(M3AwayActualEvidence(lifecycleIntervalID: intervalID,
                            activeReasons: Array(reasons), signalAt: rawRow.startedAt)), workdaySnapshot: w))
                }
            }
        }
        if baseline {
            try closeActual(prior.checkpoint.at)
            if let previousRaw = old?.lifecycleIntervalID {
                rawID = previousRaw; try closeRaw(prior.checkpoint.at)
            }
            guard life.allSatisfy({ $0.endedAt != nil }) else { throw M3NativeSessionError.invalidJournal }
            try gap(prior.checkpoint.at, now, classification: prior.marker.state == .cleanExit ? .unavailable : .unknown)
            cursor = now
        } else {
            guard let old, (old.mode == .away) == (rawID != nil),
                  (old.mode == .away) == !reasons.isEmpty,
                  before.lifecycleIntervals.filter({ $0.endedAt == nil }).map(\.intervalID) == (rawID.map { [$0] } ?? []),
                  old.mode != .unproved || before.runtime?.activeExecutionID == nil else {
                throw M3NativeSessionError.invalidJournal
            }
            guard !request.facts.isEmpty || old.mode != .interactive else { throw M3NativeSessionError.unsupportedMutation }
        }
        for (index, fact) in request.facts.enumerated() {
            guard sequence < UInt64.max, fact.sequence == sequence + 1, M3NativeWire.valid(fact.observed),
                  fact.baseline == (baseline && index == 0), fact.observed.wallTime >= prior.checkpoint.at,
                  fact.observed.wallTime <= now, fact.observed.continuousTime.scopeID == request.registration.clockScopeID,
                  fact.observed.continuousTime.seconds <= c.reading.continuousTime.seconds,
                  lastReading.map({ fact.observed.wallTime >= $0.wallTime && fact.observed.continuousTime.seconds >= $0.continuousTime.seconds }) ?? true,
                  Set(fact.added).count == fact.added.count, Set(fact.removed).count == fact.removed.count,
                  fact.added == fact.added.sorted(by: { $0.rawValue < $1.rawValue }),
                  fact.removed == fact.removed.sorted(by: { $0.rawValue < $1.rawValue }),
                  Set(fact.added).isDisjoint(with: reasons), Set(fact.removed).isSubset(of: reasons),
                  Set(fact.added).isDisjoint(with: Set(fact.removed)) else { throw M3NativeSessionError.invalidAuthority }
            let next = reasons.subtracting(fact.removed).union(fact.added)
            guard fact.interactivity != .confirmed || next.isEmpty else { throw M3NativeSessionError.invalidAuthority }
            let at = fact.observed.wallTime
            if !baseline {
                if mode == .away { try away(cursor, at, keepOpen: true); try updateRaw(fact) }
                else if mode == .unproved && !next.isEmpty { try gap(cursor, at) }
                if mode == .interactive {
                    guard !next.isEmpty || fact.interactivity == .unproved else { throw M3NativeSessionError.unsupportedMutation }
                    if let edge = try M3NativeTemporalFrontier.boundary(before, prior: prior, context: context), edge < at {
                        guard edge >= prior.checkpoint.at else { throw M3NativeSessionError.clockBeforeEvidence }
                        try closeActual(edge)
                        try gap(edge, at)
                    } else { try closeActual(at) }
                }
                if mode == .away && next.isEmpty {
                    try away(at, at, keepOpen: false); try closeRaw(at); reliableEnd = at
                }
                if mode != .away && !next.isEmpty { try openRaw(at, facts: [fact]) }
                // A historical confirmed return never backfills foreground execution.
                let remainsUnproved = mode == .unproved && next.isEmpty
                mode = next.isEmpty ? .unproved : .away
                if !remainsUnproved { cursor = at }
            }
            reasons = next; sequence = fact.sequence; eventID = fact.eventID; lastReading = fact.observed
        }
        let confirmed = request.facts.last?.interactivity == .confirmed
        if baseline {
            mode = reasons.isEmpty ? .unproved : .away
            if mode == .away { try openRaw(now, facts: request.facts) }
        }
        if mode == .away { try away(cursor, now, keepOpen: true) }
        else {
            try gap(cursor, now)
            if confirmed {
                mode = .interactive
                if trackingEnd.map({ now < $0 }) ?? true, let raw = try origin.coverage.startup(at: now, executionID: c.executionID, skipping: c.skippedOccurrenceID ?? context.startupSkippedOccurrenceID, enteringByPolicy: c.policyEntryOccurrenceID),
                   let a = context.effectiveProtection == nil ? raw : M3NativeProtectedRest.qualificationWait(raw) { actual.append(a) }
            }
        }
        let state = M3NativeLifecycleState(registration: request.registration, sessionID: session, epoch: request.epoch,
            sequence: sequence, eventID: eventID, mode: mode, activeReasons: reasons.sorted { $0.rawValue < $1.rawValue },
            lifecycleIntervalID: rawID, reliableCauseEnd: reliableEnd)
        let beforeActual = Dictionary(uniqueKeysWithValues: before.actualIntervals.map { ($0.executionID, $0) })
        let beforeLife = Dictionary(uniqueKeysWithValues: before.lifecycleIntervals.map { ($0.intervalID, $0) })
        let fresh = actual.filter { beforeActual[$0.executionID] == nil }
        let closed = actual.filter { beforeActual[$0.executionID] != nil && beforeActual[$0.executionID] != $0 }
        let newLife = life.filter { beforeLife[$0.intervalID] == nil }
        let updated = life.filter { beforeLife[$0.intervalID] != nil && beforeLife[$0.intervalID] != $0 }
        return .init(actual: actual, lifecycle: life, fresh: fresh, closed: closed, points: points, newLifecycle: newLife,
            effects: .init(state: state, updatedLifecycle: updated, retiredLifecyclePoints: rawPoints))
    }
}
