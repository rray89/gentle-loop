import Foundation
import GentleLoopCore

enum M3NativeProtectedOperation: Codable, Equatable, Sendable {
    case observe, reconcile
    case restNow(M3NativeProtectedToken)
    case action(M3NativePendingAction)
    case restAction(M3NativeAskRestAction)
    case deliveryResult(M3NativeDeliveryResult)
    case headsUp(M3NativeReminderToken)
    case manual(M3NativeActualIntent)
}
struct M3NativeProtectedToken: Codable, Equatable, Sendable {
    let generationID: UUID; let occurrenceID: UUID; let revision: Int
    var expectedSettingsGeneration: UUID? = nil
    var expectedPolicyGeneration: UUID? = nil
    init(_ episode: M3NativeProtectedEpisode, settingsGeneration: UUID? = nil, policyGeneration: UUID? = nil) {
        expectedSettingsGeneration = settingsGeneration
        expectedPolicyGeneration = policyGeneration
        generationID = episode.generationID; occurrenceID = episode.occurrence.occurrenceID; revision = episode.revision
    }
}
struct M3NativeProtectedEpisode: Codable, Equatable, Sendable {
    let generationID: UUID
    var revision: Int
    let occurrence: M3PlannedOccurrence
    let workday: M3WorkdaySnapshot
    let origin: M3ActualInterval
    let firstDelayedAt: Date
    let protectedBundleID: String
    var cycle: Int
    var restored: Bool
    var locked: Bool
    var asking: Bool
    var pendingGenerationID: UUID?
    var updatedAt: Date
}
struct M3NativeProtectedState: Codable, Equatable, Sendable {
    var source: M3NativeFrontmostState?
    var episode: M3NativeProtectedEpisode?
    var waiting: Bool
    var freshBootstrap: Bool
    var bootstrapFrontier: Date? = nil
}
struct M3NativeProtectedEffects: Codable, Equatable, Sendable {
    let state: M3NativeProtectedState
    let events: [M3ActionEvent]
    var openings: [M3NativeValidatedOpening] = []
    var pendingChanges: [M3NativeProtectedPending] = []
}
struct M3NativeProtectedRecord: Codable, Equatable, Sendable {
    let format: String; let parentOperationID: UUID
    let state: M3NativeProtectedState
    let requestDigest: String
}
struct M3NativeProtectedOutcome: Codable, Equatable, Sendable {
    let format: String; let parentOperationID: UUID
    let episode: M3NativeProtectedEpisode
    let protected: M3ProtectedRestOutcomeEvent?
    let ask: M3AskFirstOutcomeEvent?
}
struct M3NativeProtectedBaseChild: Codable, Equatable, Sendable {
    let format: String; let operationID: UUID; let parentOperationID: UUID
    let expectedRevision: Int; let beforeDigest: String; let afterDigest: String
}
/// A genuine Pending projection; suppression is not an Unknown cleanup.
struct M3NativeProtectedPending: Codable, Equatable, Sendable {
    let format: String; let operationID: UUID; let parentOperationID: UUID
    let eventID: UUID; let expected: M3PendingPayload; let replacement: M3PendingPayload
    let expectedSessionRevision: Int; let episodeGenerationID: UUID
    let cycle: Int; let reason: Reason
    enum Reason: String, Codable, Equatable, Sendable { case hidden, restored, suppression, noResponse, interrupted }
    var sessionRevision: Int { expectedSessionRevision + 1 }
    var interruptCause: M3NativePendingCleanup.Cause? = nil
}

enum M3NativeProtectedRest {
    static let stateKind = "m3.native-protected-rest.state.v1"
    static let outcomeKind = "m3.native-protected-rest.outcome.v1"
    static let eventKinds = [stateKind, outcomeKind]
    struct Result: Sendable {
        let snapshot: M3DataSnapshot
        let batch: M3NativeCompositionBatch
        let owners: [UUID]
        let points: [M3NativeRetiredPoint]
        let effects: M3NativeProtectedEffects
        var automatic: M3NativeAutomaticEffects? = nil
        var ask: M3NativeAskEffects? = nil
        var extensionRecord: M3NativeRestExtension? = nil
        var globalPendingCloses: [M3NativeGlobalPendingClose]? = nil
        var cleanup: M3NativePendingCleanup? = nil
    }
    static func outcomes(_ events: [M3ActionEvent]) throws -> [(M3ActionEvent, M3NativeProtectedOutcome)] {
        try events.filter { $0.kind.hasPrefix("m3.native-protected-rest.outcome.") }.map { event in
            guard event.kind == outcomeKind, let bytes = event.payload else { throw M3NativeSessionError.invalidJournal }
            let outcome = try M3NativeWire.decode(M3NativeProtectedOutcome.self, bytes)
            guard outcome.format == "m3-native-protected-rest-outcome", (outcome.protected == nil) != (outcome.ask == nil),
                  event.idempotencyKey == event.eventID, event.payload == (try M3NativeWire.encode(outcome)) else { throw M3NativeSessionError.invalidJournal }
            if let value = outcome.protected { try value.validate() }
            if let value = outcome.ask { try value.validate() }
            guard outcome.protected?.occurrenceID ?? outcome.ask?.occurrenceID == outcome.episode.occurrence.occurrenceID else { throw M3NativeSessionError.invalidJournal }
            return (event, outcome)
        }
    }
    static func requireWinners(_ snapshot: M3DataSnapshot, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws {
        struct Decision: Hashable { let occurrenceID: UUID; let recoveryScope: UUID? }
        var decisions = Set<Decision>()
        for (_, value) in try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents) {
            guard decisions.insert(.init(occurrenceID: value.occurrenceID, recoveryScope: context.recoveryDecisionScope(value.generationID))).inserted else { throw M3NativeSessionError.invalidJournal }
        }
        for (_, value) in try M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents) {
            guard decisions.insert(.init(occurrenceID: value.occurrenceID, recoveryScope: context.recoveryDecisionScope(value.generationID))).inserted else { throw M3NativeSessionError.invalidJournal }
        }
        for (_, value) in try outcomes(snapshot.actionEvents) {
            guard snapshot.plannedOccurrences.contains(value.episode.occurrence) else { throw M3NativeSessionError.invalidJournal }
        }
    }
    static func outcomeIndex(_ events: [M3ActionEvent]) throws -> [UUID: M3NativeProtectedOutcome] {
        try Dictionary(uniqueKeysWithValues: outcomes(events).map { ($0.0.eventID, $0.1) })
    }
    static func hasWinner(_ snapshot: M3DataSnapshot, episode: M3NativeProtectedEpisode,
                          context: M3NativeReceiptAuthority.ReplayContext) throws -> Bool {
        if context.isRecoveryEpisode(episode.generationID) {
            return try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).contains { $0.1.generationID == episode.pendingGenerationID }
                || outcomes(snapshot.actionEvents).contains { $0.1.episode.generationID == episode.generationID }
        }
        return try hasWinner(snapshot, occurrenceID: episode.occurrence.occurrenceID)
    }
    static func hasWinner(_ snapshot: M3DataSnapshot, occurrenceID: UUID) throws -> Bool {
        try M3ScheduledRestResolution.hasFinalizedDecision(for: occurrenceID, in: snapshot.actionEvents)
            || outcomes(snapshot.actionEvents).contains { $0.1.episode.occurrence.occurrenceID == occurrenceID }
    }
    static func rawBoundary(_ snapshot: M3DataSnapshot, coverage: M3NativeCoverage) throws -> Date? {
        guard let actual = M3NativeAskEpisode.current(snapshot), let workday = actual.workdaySnapshot else { return nil }
        if let occurrenceID = actual.plannedOccurrenceID {
            guard let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == occurrenceID }) else {
                throw M3NativeSessionError.invalidJournal
            }
            return min(occurrence.endsAt, workday.endsAt)
        }
        return min(workday.endsAt, snapshot.plannedOccurrences.filter {
            $0.dateKey == workday.localDayKey && $0.startsAt > actual.startedAt
        }.map(\.startsAt).min() ?? workday.endsAt)
    }
    static func resolution(_ episode: M3NativeProtectedEpisode, in snapshot: M3DataSnapshot) -> Date {
        if episode.origin.kind == .idle { return episode.occurrence.endsAt }
        return min(episode.workday.endsAt, snapshot.plannedOccurrences.filter {
            $0.dateKey == episode.occurrence.dateKey && $0.startsAt >= episode.occurrence.endsAt
                && ($0.kind == .focus || $0.startsAt == episode.occurrence.endsAt)
        }.map(\.startsAt).min() ?? episode.workday.endsAt)
    }
    static func boundary(_ snapshot: M3DataSnapshot, state: M3NativeProtectedState,
                         context: M3NativeReceiptAuthority.ReplayContext, coverage: M3NativeCoverage) throws -> Date? {
        if let ext = context.active(snapshot) { return ext.effectiveEndAt }
        if let episode = state.episode { return resolution(episode, in: snapshot) }
        if state.waiting, let actual = M3NativeAskEpisode.current(snapshot), actual.kind == .idle,
           let occurrence = snapshot.plannedOccurrences.first(where: { $0.startsAt <= actual.startedAt && actual.startedAt < $0.endsAt }) {
            return min(occurrence.endsAt, actual.workdaySnapshot!.endsAt)
        }
        if let pending = try M3NativeAskEpisode.pending(snapshot), pending.status == .awaitingDecision,
           pending.askFirst != nil { return try M3NativeAskEpisode.executionBoundary(snapshot, context: context) }
        if try M3NativeAskEpisode.skippedContinuation(snapshot) != nil {
            return try M3NativeAskEpisode.executionBoundary(snapshot, context: context)
        }
        if let actual = M3NativeAskEpisode.current(snapshot), let end = context.opening(actual.executionID)?.temporaryEnd { return end }
        return try rawBoundary(snapshot, coverage: coverage)
    }
    static func nextWake(_ snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority, at now: Date,
                         generation: UInt64) throws -> M3NativeAskWake? {
        guard let state = audit.context.protection, !state.waiting, now < audit.origin.coverage.endsAt else { return nil }
        if let ext = audit.context.active(snapshot) {
            return .init(generation: generation, commitID: audit.latest.command.frameID,
                at: max(now, ext.effectiveEndAt), kind: .structural, reminder: nil)
        }
        var choices: [M3NativeAskWake] = []
        func add(_ at: Date, _ kind: M3NativeAskWake.Kind, _ reminder: M3NativeReminderToken? = nil) {
            if at > now { choices.append(.init(generation: generation, commitID: audit.latest.command.frameID,
                at: at, kind: kind, reminder: reminder)) }
        }
        if let edge = try boundary(snapshot, state: state, context: audit.context, coverage: audit.origin.coverage) {
            // The final qualified observation may cross an edge after the
            // producer reconciled. Retain that owed edge for its next turn.
            if edge <= now {
                return .init(generation: generation, commitID: audit.latest.command.frameID,
                    at: now, kind: .structural, reminder: nil)
            }
            add(edge, .structural)
        }
        else if let day = audit.origin.coverage.days.compactMap(\.workday).filter({ $0.startsAt > now }).min(by: { $0.startsAt < $1.startsAt }) { add(day.startsAt, .structural) }
        if let run = state.source?.run, state.source?.latch != nil, state.source?.category == .other {
            let remaining = 5 - (run.tail.continuousTime.seconds - run.start.continuousTime.seconds)
            if remaining > 0 { add(now.addingTimeInterval(remaining), .structural) }
        }
        if let episode = state.episode {
            if !episode.locked, !episode.asking { add(episode.occurrence.endsAt.addingTimeInterval(-180).addingTimeInterval(0.001), .structural) }
            if episode.asking, state.source?.latch == nil,
               let p = try M3NativeAskEpisode.pending(snapshot), let details = p.askFirst, details.finalRetryAt == nil {
                let at = details.initialBoundary.addingTimeInterval(300)
                // A final read can pass the retry instant after the producer
                // reconciled. Keep that owed retry due now, as the edge above.
                if at < episode.occurrence.endsAt, now < episode.occurrence.endsAt {
                    choices.append(.init(generation: generation, commitID: audit.latest.command.frameID,
                        at: max(at, now), kind: .retry, reminder: nil))
                }
            }
        } else {
            let normal = state.source?.latch == nil
            let wake = (try M3NativeDecisionPolicy.mode(in: snapshot, context: audit.context, legacy: audit.context.effectiveProtection?.mode ?? .ask)) == .automatic
                ? try M3NativeAutomaticEpisode.nextWake(snapshot, audit: audit, at: now, generation: generation)
                : try M3NativeAskEpisode.nextWake(snapshot, audit: audit, at: now, generation: generation)
            if let wake, wake.at > now, wake.kind != .countdown || normal { choices.append(wake) }
            // An unprotected Ask's final retry whose instant a final read
            // passed stays due now, but only while the owner would issue it:
            // not latched, and on a global lineage only while normal timing
            // is current. The Ask wake itself requires an awaiting Pending,
            // no final retry yet, and a reading before the occurrence end.
            else if let wake, wake.kind == .retry, normal,
                    audit.context.globalPolicy == nil
                        || (try? M3NativeGlobalEpisode.normalIsCurrent(snapshot, at: now, context: audit.context)) == true {
                choices.append(.init(generation: generation, commitID: audit.latest.command.frameID,
                    at: now, kind: .retry, reminder: nil))
            }
        }
        add(audit.origin.coverage.endsAt, .structural)
        return choices.min { $0.at == $1.at ? $0.kind.rawValue < $1.kind.rawValue : $0.at < $1.at }
    }
    static func current(_ snapshot: M3DataSnapshot, state: M3NativeProtectedState, at now: Date,
                        context: M3NativeReceiptAuthority.ReplayContext, coverage: M3NativeCoverage) throws -> Bool {
        guard !state.waiting, state.source?.category != .unavailable, state.source != nil else { return false }
        if context.active(snapshot) == nil, let source = state.source, source.latch != nil,
           source.category == .other, let run = source.run, !run.elapsed(),
           now >= run.start.wallTime.addingTimeInterval(5) { return false }
        if let edge = try boundary(snapshot, state: state, context: context, coverage: coverage) { return now < edge }
        return coverage.workday(at: now) == nil
    }
    /// A new execution at a return has no live foreground qualification yet.
    static func qualificationWait(_ actual: M3ActualInterval?) -> M3ActualInterval? {
        guard let actual, actual.kind == .rest else { return actual }
        return .init(executionID: actual.executionID, kind: .idle, startedAt: actual.startedAt, endedAt: nil,
            plannedOccurrenceID: nil, reasonCode: "nativeProtectedSourceQualificationWait", workdaySnapshot: actual.workdaySnapshot)
    }
    static func qualifyPolicies(_ snapshot: M3DataSnapshot, enrollment: M3NativeProtectedEnrollment,
                                from: Date, through: Date) throws {
        for occurrence in snapshot.plannedOccurrences where occurrence.endsAt > from && occurrence.startsAt <= through {
            if enrollment.mode == .automatic { try M3NativeAutomaticEpisode.requireAutomatic(occurrence, in: snapshot) }
            else { try M3NativeAskEpisode.requireAsk(occurrence, in: snapshot) }
        }
    }
    static func qualifyPolicies(_ snapshot: M3DataSnapshot, enrollment: M3NativeEffectiveProtectedAuthority,
                                from: Date, through: Date, context: M3NativeReceiptAuthority.ReplayContext = .empty) throws {
        for occurrence in snapshot.plannedOccurrences where occurrence.endsAt > from && occurrence.startsAt <= through {
            if enrollment.mode == .automatic { try M3NativeDecisionPolicy.requireAutomatic(occurrence, in: snapshot, context: context) }
            else { try M3NativeDecisionPolicy.requireAsk(occurrence, in: snapshot, context: context) }
        }
    }
    static func source(_ request: M3NativeFrontmostRequest, command: M3NativeSessionCommand,
                       enrollment: some M3NativeProtectedSelectionAuthority, prior: M3NativeFrontmostState?, sessionID: UUID,
                       lifecycleFacts: [M3NativeLifecycleFact] = [], interactive: Bool = true) throws -> M3NativeFrontmostState {
        let registration = request.registration
        guard registration.root == command.root, registration.executorScope == command.executorScope,
              registration.process == command.process, registration.sessionID == sessionID,
              registration.clockScopeID == command.reading.continuousTime.scopeID,
              registration.selectedDigest == enrollment.selectedDigest, registration.provenance == "isolated-debug-frontmost" else {
            throw M3NativeSessionError.invalidAuthority
        }
        let baseline = request.facts.first?.baseline == true
        if baseline {
            guard request.facts.first?.firstSequence == 1, prior?.registration.id != registration.id,
                  prior?.registration.incarnation != registration.incarnation else { throw M3NativeSessionError.invalidAuthority }
        } else {
            guard prior?.registration == registration else { throw M3NativeSessionError.invalidAuthority }
        }
        var state = baseline ? nil : prior
        var sequence: UInt64 = baseline ? 0 : prior!.sequence
        var epoch: UInt64 = baseline ? 1 : prior!.epoch
        var last = baseline ? nil : prior?.observed
        var interactive = interactive
        var lifecycleIndex = 0
        for (index, fact) in request.facts.enumerated() {
            var barrier = false
            while lifecycleIndex < lifecycleFacts.count && lifecycleFacts[lifecycleIndex].observed.wallTime <= fact.observed.wallTime {
                let lifecycle = lifecycleFacts[lifecycleIndex]
                if lifecycle.observed.wallTime > fact.firstObserved.wallTime && fact.sequence != fact.firstSequence {
                    throw M3NativeSessionError.invalidAuthority
                }
                barrier = true
                interactive = lifecycle.interactivity == .confirmed && lifecycle.added.isEmpty
                lifecycleIndex += 1
            }
            if barrier { state?.run = nil }
            guard sequence < UInt64.max, fact.firstSequence == sequence + 1, fact.sequence >= fact.firstSequence,
                  fact.baseline == (baseline && index == 0), M3NativeWire.valid(fact.firstObserved), M3NativeWire.valid(fact.observed),
                  fact.firstObserved.continuousTime.scopeID == registration.clockScopeID,
                  fact.observed.continuousTime.scopeID == registration.clockScopeID,
                  fact.firstObserved.wallTime <= fact.observed.wallTime, fact.observed.wallTime <= command.reading.wallTime,
                  fact.firstObserved.continuousTime.seconds <= fact.observed.continuousTime.seconds,
                  fact.observed.continuousTime.seconds <= command.reading.continuousTime.seconds,
                  last.map({ fact.firstObserved.wallTime >= $0.wallTime && fact.firstObserved.continuousTime.seconds >= $0.continuousTime.seconds }) ?? true,
                  fact.bundleID.map({ $0 == ProtectedApplicationSelection.canonicalIdentity($0) }) ?? true,
                  fact.firstBundleID.map({ $0 == ProtectedApplicationSelection.canonicalIdentity($0) }) ?? true else {
                throw M3NativeSessionError.invalidAuthority
            }
            let category = M3NativeFrontmostCategory.classify(fact.bundleID, enrollment: enrollment)
            if fact.sequence != fact.firstSequence {
                guard !fact.baseline, category == .other,
                      M3NativeFrontmostCategory.classify(fact.firstBundleID, enrollment: enrollment) == .other else {
                    throw M3NativeSessionError.invalidAuthority
                }
            }
            let count = fact.sequence - fact.firstSequence + 1
            guard epoch <= UInt64.max - count else { throw M3NativeSessionError.invalidAuthority }
            epoch += count; sequence = fact.sequence
            var value = state ?? .init(registration: registration, sequence: 0, epoch: 1,
                eventID: fact.eventID, observed: fact.observed, category: category, bundleID: fact.bundleID,
                latch: prior?.latch, causalFactID: prior?.causalFactID, latchAt: prior?.latchAt, run: nil)
            if !interactive { value.run = nil }
            else { switch category {
            case .protected:
                value.latch = fact.bundleID; value.causalFactID = value.causalFactID ?? fact.eventID
                value.latchAt = value.latchAt ?? fact.firstObserved; value.run = nil
            case .neutral, .unavailable: value.run = nil
            case .other:
                if value.latch != nil {
                    if value.run == nil {
                        value.run = .init(id: M3NativeWire.id(fact.eventID, "other-run"), precedingFactID: state?.eventID,
                            start: fact.firstObserved, tail: fact.observed, firstSequence: fact.firstSequence,
                            sequence: sequence, firstEpoch: epoch - count + 1, epoch: epoch)
                    } else {
                        value.run!.tail = fact.observed; value.run!.sequence = sequence; value.run!.epoch = epoch
                    }
                    if value.run!.elapsed() { value.latch = nil; value.causalFactID = nil; value.latchAt = nil }
                }
            }
            }
            value.sequence = sequence; value.epoch = epoch; value.eventID = fact.eventID
            value.observed = fact.observed; value.category = category; value.bundleID = fact.bundleID
            state = value; last = fact.observed
        }
        guard let state, state.sequence == sequence, state.epoch == request.epoch, request.epoch == epoch else {
            throw M3NativeSessionError.invalidAuthority
        }
        return state
    }
}
