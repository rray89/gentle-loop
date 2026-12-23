import Foundation
import GentleLoopCore

/// A strict, value-only reconstruction of every native commit. Readers share
/// this index; it never issues a process capability or performs a store write.
struct M3NativeReceiptAuthority: Sendable {
    let origin: M3NativeSessionOrigin
    let latest: M3NativeSessionCommit
    let latestDigest: String
    let receipts: [UUID: M3NativeSessionReceipt]
    let retiredPoints: [UUID: M3NativeRetiredPoint]
    let revisionOwners: [Int: UUID]
    var retiredLifecyclePoints: [UUID: M3NativeRetiredLifecyclePoint] = [:]
    var pendingCleanups: [UUID: M3NativePendingCleanup] = [:]
    var globalPendingCloses: [UUID: M3NativeGlobalPendingClose] = [:]
    var validatedOpenings: [UUID: M3NativeValidatedOpening] = [:]
    var protectedPending: [UUID: M3NativeProtectedPending] = [:]
    var protectedOutcomes: [UUID: M3NativeProtectedOutcome] = [:]
    var context: ReplayContext = .empty

    struct CanonicalOpening: Sendable {
        let actual: M3ActualInterval
        let operationID: UUID
        let temporaryEnd: Date?
    }
    struct ReplayContext: Sendable {
        /// Standard value semantics with a small stack representation. A pure
        /// child builder clones storage before any mutation; it cannot alter
        /// the accepted parent context or grant authority to another branch.
        private final class Storage: @unchecked Sendable {
            var openings: [UUID: CanonicalOpening] = [:]
            var extensions: [UUID: M3NativeRestExtension] = [:]
            var extensionEventIDs: Set<UUID> = []
            var records: [UUID: M3NativeRestExtension] = [:]
            var acceptedStateDigest: String? = nil
            var closed: [UUID: Date] = [:]
            var fenced: Set<UUID> = []
            var commitID: UUID? = nil
            var acceptedSnapshot: M3DataSnapshot? = nil
            var globalTrackingEnd: Date? = nil
            var pendingRecoverySync: RecoverySync? = nil
            var recoveryEpisodes: Set<UUID> = []
            var recoveryPendingScopes: [UUID: UUID] = [:]
            var globalPolicy: M3NativeGlobalPolicyState? = nil
            var hasAuthoredConfiguration: Bool = false
            var askEpisodes: [UUID: AskEpisode] = [:]
            var effectiveProtection: M3NativeEffectiveProtectedAuthority? = nil
            var configurationSuccessors: [String: String] = [:]
            var protection: M3NativeProtectedState? = nil
            var protectedCoverage: M3NativeCoverage? = nil
            var startupSkippedOccurrenceID: UUID? = nil
            init() {}
            init(copying value: Storage) {
                openings = value.openings
                extensions = value.extensions
                extensionEventIDs = value.extensionEventIDs
                records = value.records
                acceptedStateDigest = value.acceptedStateDigest
                closed = value.closed
                fenced = value.fenced
                commitID = value.commitID
                acceptedSnapshot = value.acceptedSnapshot
                globalTrackingEnd = value.globalTrackingEnd
                pendingRecoverySync = value.pendingRecoverySync
                recoveryEpisodes = value.recoveryEpisodes
                recoveryPendingScopes = value.recoveryPendingScopes
                globalPolicy = value.globalPolicy
                hasAuthoredConfiguration = value.hasAuthoredConfiguration
                askEpisodes = value.askEpisodes
                effectiveProtection = value.effectiveProtection
                configurationSuccessors = value.configurationSuccessors
                protection = value.protection
                protectedCoverage = value.protectedCoverage
                startupSkippedOccurrenceID = value.startupSkippedOccurrenceID
            }
        }
        private var storage = Storage()
        private mutating func ensureUniqueStorage() {
            if !isKnownUniquelyReferenced(&storage) { storage = Storage(copying: storage) }
        }

        private var openings: [UUID: CanonicalOpening] {
            get { storage.openings }
            set { ensureUniqueStorage(); storage.openings = newValue }
        }
        private var extensions: [UUID: M3NativeRestExtension] {
            get { storage.extensions }
            set { ensureUniqueStorage(); storage.extensions = newValue }
        }
        private var extensionEventIDs: Set<UUID> {
            get { storage.extensionEventIDs }
            set { ensureUniqueStorage(); storage.extensionEventIDs = newValue }
        }
        private var records: [UUID: M3NativeRestExtension] {
            get { storage.records }
            set { ensureUniqueStorage(); storage.records = newValue }
        }
        private var acceptedStateDigest: String? {
            get { storage.acceptedStateDigest }
            set { ensureUniqueStorage(); storage.acceptedStateDigest = newValue }
        }
        private var closed: [UUID: Date] {
            get { storage.closed }
            set { ensureUniqueStorage(); storage.closed = newValue }
        }
        private var fenced: Set<UUID> {
            get { storage.fenced }
            set { ensureUniqueStorage(); storage.fenced = newValue }
        }
        private var commitID: UUID? {
            get { storage.commitID }
            set { ensureUniqueStorage(); storage.commitID = newValue }
        }
        // Retained only after full ordered replay acceptance. Equality against
        // this immutable prefix avoids nested re-encoding in global sync checks.
        private var acceptedSnapshot: M3DataSnapshot? {
            get { storage.acceptedSnapshot }
            set { ensureUniqueStorage(); storage.acceptedSnapshot = newValue }
        }
        private(set) var globalTrackingEnd: Date? {
            get { storage.globalTrackingEnd }
            set { ensureUniqueStorage(); storage.globalTrackingEnd = newValue }
        }
        /// The planned block this run's startup skipped (reminders resumed
        /// inside it). Every later lifecycle return of the run, an unlock or a
        /// relaunch baseline, keeps it skipped while it lasts: its time stays
        /// Idle and it is never entered. Derived from the accepted startup
        /// commands marked `skipHoldsAcrossReturns`, so replay reaches the
        /// same records; an unmarked skip (an earlier build's journal) is not
        /// carried, as that build derived it.
        private(set) var startupSkippedOccurrenceID: UUID? {
            get { storage.startupSkippedOccurrenceID }
            set { ensureUniqueStorage(); storage.startupSkippedOccurrenceID = newValue }
        }
        func globalTrackingEnded(_ snapshot: M3DataSnapshot, at now: Date) -> Bool {
            M3NativeAskEpisode.current(snapshot) == nil && globalTrackingEnd.map { now >= $0 } == true
        }
        private struct RecoverySync: Sendable {
            let executionID: UUID; let openingOperationID: UUID
            let lineageID: UUID; let sessionID: UUID; let workday: M3WorkdaySnapshot
        }
        private var pendingRecoverySync: RecoverySync? {
            get { storage.pendingRecoverySync }
            set { ensureUniqueStorage(); storage.pendingRecoverySync = newValue }
        }
        private var recoveryEpisodes: Set<UUID> {
            get { storage.recoveryEpisodes }
            set { ensureUniqueStorage(); storage.recoveryEpisodes = newValue }
        }
        private var recoveryPendingScopes: [UUID: UUID] {
            get { storage.recoveryPendingScopes }
            set { ensureUniqueStorage(); storage.recoveryPendingScopes = newValue }
        }
        func isRecoveryEpisode(_ generation: UUID) -> Bool { recoveryEpisodes.contains(generation) }
        func recoveryDecisionScope(_ generation: UUID) -> UUID? {
            recoveryEpisodes.contains(generation) ? generation : recoveryPendingScopes[generation]
        }
        func permitsRecoveryPending(_ generation: UUID, occurrenceID: UUID) -> Bool {
            guard let episode = protection?.episode, episode.pendingGenerationID == generation,
                  episode.occurrence.occurrenceID == occurrenceID else { return false }
            return recoveryEpisodes.contains(episode.generationID) && recoveryPendingScopes[generation] == episode.generationID
        }
        func recoverySync(in s: M3DataSnapshot, prior: M3NativeSessionCommit, origin: M3NativeSessionOrigin) -> Bool {
            guard let sync = pendingRecoverySync, let actual = M3NativeAskEpisode.current(s),
                  actual.executionID == sync.executionID, actual.workdaySnapshot == sync.workday,
                  openings[actual.executionID]?.operationID == sync.openingOperationID,
                  sync.lineageID == origin.lineageID, sync.sessionID == prior.marker.sessionID,
                  prior.lifecycleState?.mode == .interactive, protection?.episode == nil,
                  (try? M3NativeAskEpisode.pending(s))?.status != .awaitingDecision else { return false }
            return true
        }
        private(set) var globalPolicy: M3NativeGlobalPolicyState? {
            get { storage.globalPolicy }
            set { ensureUniqueStorage(); storage.globalPolicy = newValue }
        }
        var policyGeneration: UUID? { globalPolicy?.generation }
        private(set) var hasAuthoredConfiguration: Bool {
            get { storage.hasAuthoredConfiguration }
            set { ensureUniqueStorage(); storage.hasAuthoredConfiguration = newValue }
        }
        private struct AskEpisode: Sendable {
            let creationOwner: UUID
            var pending: M3PendingPayload
        }
        private var askEpisodes: [UUID: AskEpisode] {
            get { storage.askEpisodes }
            set { ensureUniqueStorage(); storage.askEpisodes = newValue }
        }
        /// A pure builder advances only a typed, exact Pending prefix. This
        /// never changes acceptedStateDigest or issues any process capability.
        mutating func deriveAskMutation(expected: M3PendingPayload?, replacement: M3PendingPayload,
                                        owner: UUID, creation: Bool, command: M3NativeSessionCommand) throws {
            guard globalPolicy != nil, command.expectedPolicyGeneration == policyGeneration,
                  command.domain == "isolated", command.isGlobalEpisode || command.isAuthoredSettings
                    || command.operation == .lifecycle || command.operation == .cleanExit else { throw M3NativeSessionError.invalidAuthority }
            if let expected {
                if let indexed = askEpisodes[expected.generationID] { guard indexed.pending == expected else { throw M3NativeSessionError.invalidAuthority } }
                else { guard expected.askFirst == nil else { throw M3NativeSessionError.invalidAuthority } }
            }
            if creation {
                guard askEpisodes[replacement.generationID] == nil, replacement.status == .awaitingDecision,
                      replacement.askFirst != nil else { throw M3NativeSessionError.invalidAuthority }
                askEpisodes[replacement.generationID] = .init(creationOwner: owner, pending: replacement)
            } else {
                guard var indexed = askEpisodes[replacement.generationID], expected?.generationID == replacement.generationID else { throw M3NativeSessionError.invalidAuthority }
                indexed.pending = replacement; askEpisodes[replacement.generationID] = indexed
            }
        }
        func requireAskEpisode(_ pending: M3PendingPayload) throws {
            guard let indexed = askEpisodes[pending.generationID], indexed.pending == pending,
                  pending.askFirst != nil else { throw M3NativeSessionError.invalidAuthority }
        }
        private(set) var effectiveProtection: M3NativeEffectiveProtectedAuthority? {
            get { storage.effectiveProtection }
            set { ensureUniqueStorage(); storage.effectiveProtection = newValue }
        }
        var settingsGeneration: UUID? { effectiveProtection?.settingsGeneration }
        private var configurationSuccessors: [String: String] {
            get { storage.configurationSuccessors }
            set { ensureUniqueStorage(); storage.configurationSuccessors = newValue }
        }
        func allowsConfigurationContinuation(from old: String, to new: String) -> Bool {
            var cursor = old, seen = Set<String>()
            while cursor != new {
                guard seen.insert(cursor).inserted, let next = configurationSuccessors[cursor] else { return false }
                cursor = next
            }
            return true
        }
        private(set) var protection: M3NativeProtectedState? {
            get { storage.protection }
            set { ensureUniqueStorage(); storage.protection = newValue }
        }
        private(set) var protectedCoverage: M3NativeCoverage? {
            get { storage.protectedCoverage }
            set { ensureUniqueStorage(); storage.protectedCoverage = newValue }
        }
        private init() {}
        static var empty: Self { .init() }
        fileprivate static func initial(_ origin: M3NativeSessionOrigin, configuration: Data) throws -> Self {
            var value = Self.empty
            if let enrollment = origin.protectedEnrollment {
                value.protectedCoverage = origin.coverage
                value.effectiveProtection = try .init(origin: origin, configuration: configuration, mode: enrollment.mode, generation: nil)
            }
            return value
        }
        func opening(_ id: UUID) -> CanonicalOpening? { openings[id] }
        func progress(_ id: UUID) -> M3NativeRestExtension? { extensions[id] }
        func active(_ s: M3DataSnapshot) -> M3NativeRestExtension? {
            guard let a = M3NativeAskEpisode.current(s), a.kind == .rest else { return nil }
            return extensions[a.executionID]
        }
        func allows(_ claim: M3NativeDeliveryClaim, in s: M3DataSnapshot) -> Bool {
            guard claim.expectedSettingsGeneration == settingsGeneration, claim.expectedPolicyGeneration == policyGeneration, !fenced.contains(claim.claimID), active(s) == nil else { return false }
            guard let protection else { return claim.protectedEpisodeGenerationID == nil && claim.protectedCycle == nil && claim.protectedRevision == nil }
            guard !protection.waiting, protection.source?.category != .unavailable else { return false }
            if claim.channel == .delayed || claim.channel == .card {
                guard let episode = protection.episode, episode.generationID == claim.protectedEpisodeGenerationID,
                      episode.cycle == claim.protectedCycle, episode.revision == claim.protectedRevision,
                      episode.occurrence.occurrenceID == claim.occurrenceID else { return false }
                return claim.channel == .delayed ? !episode.asking : episode.asking && protection.source?.latch == nil
            }
            return protection.source?.latch == nil || claim.channel == .headsUp || claim.channel == .started
        }
        func restTrackingEnded(_ s: M3DataSnapshot, at now: Date, coverage: M3NativeCoverage) -> Bool {
            guard M3NativeAskEpisode.current(s) == nil, coverage.workday(at: now) == nil else { return false }
            return closed.contains { id, cut in
                extensions[id] != nil && openings[id]?.actual.workdaySnapshot?.endsAt == cut && now >= cut
            }
        }
        func closureCut(for occurrence: M3PlannedOccurrence) -> Date? {
            closed.compactMap { id, at in
                guard openings[id]?.actual.workdaySnapshot?.localDayKey == occurrence.dateKey else { return nil }
                return at
            }.max()
        }
        func requireEvents(_ s: M3DataSnapshot) throws {
            let events = s.actionEvents.filter { $0.kind == M3NativeRestExtension.eventKind }
            guard Set(events.map(\.eventID)) == extensionEventIDs, events.count == extensionEventIDs.count else { throw M3NativeSessionError.invalidAuthority }
            for event in events {
                guard let record = records[event.eventID], event.idempotencyKey == record.eventID,
                      event.occurredAt == record.at, event.payload == (try M3NativeWire.encode(record)) else { throw M3NativeSessionError.invalidAuthority }
            }
            if let actual = M3NativeAskEpisode.current(s), extensions[actual.executionID] != nil {
                guard openings[actual.executionID]?.actual == actual else { throw M3NativeSessionError.invalidAuthority }
            }
        }
        func requirePrefix(_ s: M3DataSnapshot, prior: M3NativeSessionCommit?) throws {
            try requireEvents(s)
            if commitID != nil {
                guard commitID == prior?.command.frameID else { throw M3NativeSessionError.invalidAuthority }
                if globalPolicy != nil, acceptedSnapshot == s { return }
                let digest = try M3NativeReceiptAuthority.stateDigest(s)
                guard acceptedStateDigest == digest else { throw M3NativeSessionError.invalidAuthority }
            }
        }
        func requireExpectedPrefix(_ snapshot: M3DataSnapshot, prior: M3NativeSessionCommit, expectedDigest: String) throws {
            try requirePrefix(snapshot, prior: prior)
            guard acceptedStateDigest == expectedDigest else { throw M3NativeSessionError.invalidAuthority }
        }
        fileprivate mutating func accept(_ d: Derivation, before: M3DataSnapshot) throws {
            // Match the same qualified branch against the untouched ordered
            // prefix. A completed gap sync keeps its canonical Idle, but still
            // consumes the recovery permission; an unavailable source does not.
            let synchronizedRecovery: Bool
            if let prior = d.prior, let result = d.protectedResult ?? d.globalResult?.protected,
               !result.effects.state.waiting, protection?.episode == nil,
               recoverySync(in: before, prior: prior, origin: d.origin) {
                synchronizedRecovery = try M3NativeAskEpisode.permitsCurrentSync(command: d.commit.command,
                    origin: d.origin, before: before, prior: prior, context: self)
            } else { synchronizedRecovery = false }
            if let change = d.receipt.effects.protectedSettings?.child {
                let mode = try M3NativeProtectedSettings.mode(d.origin, prior: d.prior!)
                effectiveProtection = try .init(origin: d.origin, configuration: change.afterConfiguration,
                    mode: mode, generation: d.commit.command.operationID)
                protectedCoverage = d.origin.coverage
                hasAuthoredConfiguration = true
                guard configurationSuccessors.updateValue(change.afterDigest, forKey: change.beforeDigest) == nil else { throw M3NativeSessionError.invalidJournal }
                fenced.formUnion(try M3NativeAskEpisode.claims(before).map(\.claimID))
            }
            if let change = d.receipt.effects.executionPolicy?.child {
                // R2-F2-F1: the first adoption alone fixes
                // the tracking end: the end of the first Workday not yet over at the
                // policy child's reading. Later saves never move it; with no
                // Workday left, the coverage end remains the only bound.
                if globalPolicy == nil {
                    let at = d.commit.command.reading.wallTime
                    globalTrackingEnd = d.origin.coverage.days.compactMap(\.workday).first { $0.endsAt > at }?.endsAt
                }
                globalPolicy = change.state
                hasAuthoredConfiguration = true
                guard configurationSuccessors.updateValue(change.afterDigest, forKey: change.beforeDigest) == nil else { throw M3NativeSessionError.invalidJournal }
                if let old = effectiveProtection {
                    effectiveProtection = try .init(origin: d.origin, configuration: change.afterConfiguration,
                        mode: change.state.mode == .automatic ? .automatic : .ask, generation: old.settingsGeneration)
                }
                fenced.formUnion(try M3NativeAskEpisode.claims(before).map(\.claimID))
            }
            guard d.commit.globalPolicy == globalPolicy else { throw M3NativeSessionError.invalidJournal }
            if let pending = try M3NativeAskEpisode.pending(d.snapshot), pending.askFirst != nil {
                if var indexed = askEpisodes[pending.generationID] {
                    guard indexed.pending.occurrenceID == pending.occurrenceID,
                          indexed.pending.createdAt == pending.createdAt else { throw M3NativeSessionError.invalidJournal }
                    indexed.pending = pending; askEpisodes[pending.generationID] = indexed
                } else {
                    guard let creation = d.receipt.effects.children.first(where: { child in
                        if let ask = try? M3NativeWire.decode(M3AskFirstTransitionCommand.self, child.requestData) {
                            return ask.replacementPending == pending && (ask.effect == .offer || ask.effect == .replaceAdjacentRest)
                        }
                        if let restored = try? M3NativeWire.decode(M3NativeProtectedPending.self, child.requestData) {
                            return restored.replacement == pending && restored.reason == .restored && restored.expected.generationID != pending.generationID
                        }
                        return false
                    }) else { throw M3NativeSessionError.invalidJournal }
                    askEpisodes[pending.generationID] = .init(creationOwner: creation.operationID, pending: pending)
                }
            }
            let facts = try M3NativeReceiptAuthority.openingFacts(d.receipt.effects)
            for a in d.receipt.effects.newActuals where a.kind == .focus || a.kind == .rest || a.kind == .idle {
                let fact = facts.first { $0.actual.executionID == a.executionID }
                let owner = d.receipt.effects.children.first { child in
                    if let t = try? M3NativeWire.decode(M3ActualTransition.self, child.requestData) { return t.start?.executionID == a.executionID }
                    if let t = try? M3NativeWire.decode(M3AskFirstTransitionCommand.self, child.requestData) { return t.openingActual?.executionID == a.executionID }
                    return false
                }?.operationID ?? d.commit.command.operationID
                guard openings[a.executionID] == nil else { throw M3NativeSessionError.invalidJournal }
                openings[a.executionID] = .init(actual: a, operationID: owner, temporaryEnd: fact?.temporaryEnd)
            }
            if let extensionRecord = try d.extensionRecord() {
                guard extensionEventIDs.insert(extensionRecord.eventID).inserted else { throw M3NativeSessionError.invalidJournal }
                extensions[extensionRecord.executionID] = extensionRecord
                records[extensionRecord.eventID] = extensionRecord
                fenced.formUnion(try M3NativeAskEpisode.claims(before).map(\.claimID))
            }
            for a in d.receipt.effects.closedActuals where extensions[a.executionID] != nil {
                guard let end = a.endedAt else { throw M3NativeSessionError.invalidJournal }
                closed[a.executionID] = end
            }
            for point in d.receipt.effects.retiredPoints where extensions[point.original.executionID] != nil { closed[point.original.executionID] = point.at }
            if let protected = d.receipt.effects.protectedRest {
                if let sync = pendingRecoverySync, protection?.episode == nil,
                   M3NativeAskEpisode.current(before)?.executionID == sync.executionID,
                   let episode = protected.state.episode, episode.origin.executionID == sync.executionID,
                   episode.firstDelayedAt == d.commit.command.reading.wallTime,
                   sync.lineageID == d.origin.lineageID, sync.sessionID == d.commit.marker.sessionID {
                    switch d.commit.command.operation {
                    case .protectedEpisode(.observe), .protectedEpisode(.reconcile), .protectedSettings, .executionPolicy, .globalEpisode(.reconcile): recoveryEpisodes.insert(episode.generationID)
                    default: throw M3NativeSessionError.invalidJournal
                    }
                }
                if let episode = protected.state.episode, recoveryEpisodes.contains(episode.generationID),
                   let pending = episode.pendingGenerationID { recoveryPendingScopes[pending] = episode.generationID }
                if protection?.episode != protected.state.episode || protection?.source?.category != protected.state.source?.category || protected.state.waiting {
                    fenced.formUnion(try M3NativeAskEpisode.claims(before).filter { $0.channel != .headsUp }.map(\.claimID))
                }
                protection = protected.state
            }
            let c = d.commit.command
            let recoveryRoot = (c.operation == .beginOrRecover && commitID != nil)
                || (c.operation == .lifecycle && c.lifecycleRequest?.facts.last?.interactivity == .confirmed)
            if (effectiveProtection?.mode == .ask || globalPolicy != nil), recoveryRoot,
               d.commit.lifecycleState?.mode == .interactive,
               let raw = try d.origin.coverage.startup(at: c.reading.wallTime, executionID: c.executionID, skipping: c.skippedOccurrenceID ?? startupSkippedOccurrenceID, enteringByPolicy: c.policyEntryOccurrenceID), raw.kind == .rest,
               let wait = M3NativeProtectedRest.qualificationWait(raw), M3NativeAskEpisode.current(d.snapshot) == wait,
               d.receipt.effects.newActuals.contains(wait), let opening = openings[wait.executionID],
               let w = wait.workdaySnapshot {
                pendingRecoverySync = .init(executionID: wait.executionID, openingOperationID: opening.operationID,
                    lineageID: d.origin.lineageID, sessionID: d.commit.marker.sessionID, workday: w)
            } else if let sync = pendingRecoverySync {
                let awaiting = try M3NativeAskEpisode.pending(d.snapshot)?.status == .awaitingDecision
                if synchronizedRecovery || M3NativeAskEpisode.current(d.snapshot)?.executionID != sync.executionID
                    || d.commit.marker.sessionID != sync.sessionID || d.commit.lifecycleState?.mode != .interactive
                    || protection?.episode != nil || awaiting
                    || c.operation == .lifecycle || c.operation == .cleanExit || c.operation == .beginOrRecover {
                    pendingRecoverySync = nil
                }
            }
            if let skipped = c.skippedOccurrenceID, c.skipHoldsAcrossReturns == true { startupSkippedOccurrenceID = skipped }
            commitID = d.commit.command.frameID
            acceptedStateDigest = try M3NativeReceiptAuthority.stateDigest(d.snapshot)
            acceptedSnapshot = d.snapshot
        }
    }
    static func validateExtensionPrefix(_ snapshot: M3DataSnapshot, derivation: Derivation,
                                        prior: ReplayContext) throws {
        guard let record = try derivation.extensionRecord() else { return }
        let candidate = try M3NativeRestExtension.prepare(seconds: record.addedSeconds,
            command: derivation.commit.command, origin: derivation.origin,
            snapshot: derivation.before, context: prior)
        guard candidate == record, snapshot.actionEvents.contains(where: {
            $0.eventID == record.eventID && $0.payload == (try? M3NativeWire.encode(record))
        }) else { throw M3NativeSessionError.invalidJournal }
    }
    func restNumbers(for executionID: UUID) throws -> M3NativeRestNumbers? {
        guard let opening = context.opening(executionID), opening.actual.kind == .rest,
              let w = opening.actual.workdaySnapshot else { return nil }
        let base = opening.actual.plannedOccurrenceID.flatMap { id in origin.coverage.days.flatMap(\.occurrences).first { $0.occurrenceID == id }?.endsAt } ?? opening.temporaryEnd
        guard let base else { throw M3NativeSessionError.unsupportedMutation }
        let progress = context.progress(executionID)
        return .init(executionID: executionID, baseEndAt: base, totalSeconds: progress?.totalSeconds ?? 0, effectiveEndAt: progress?.effectiveEndAt ?? min(base, w.endsAt))
    }

    /// Equal family copies are one fact; conflicting copies never select a winner.
    static func openingFacts(_ effects: M3NativeSessionEffects) throws -> [M3NativeValidatedOpening] {
        var byID: [UUID: M3NativeValidatedOpening] = [:]
        for fact in (effects.automatic?.openings ?? []) + (effects.askEpisode?.openings ?? []) + (effects.protectedRest?.openings ?? []) + (effects.globalEpisode?.openings ?? []) {
            if let existing = byID[fact.actual.executionID], existing != fact { throw M3NativeSessionError.invalidJournal }
            byID[fact.actual.executionID] = fact
        }
        return byID.values.sorted { $0.actual.executionID.uuidString < $1.actual.executionID.uuidString }
    }
    /// A frozen, pure result graph, not an execution authority. Heap ownership
    /// bounds stack use when replay nests root and protected/global builders.
    final class Derivation: Sendable {
        let origin: M3NativeSessionOrigin
        let before: M3DataSnapshot
        let prior: M3NativeSessionCommit?
        let receipt: M3NativeSessionReceipt
        let commit: M3NativeSessionCommit
        let snapshot: M3DataSnapshot
        let actualChild: M3ActualTransition?
        let boundaryChild: M3DayBoundaryCommand?
        let lifecycleChild: M3NativeLifecycleChild?
        let askResult: M3NativeAskEpisode.Result?
        let automaticResult: M3NativeAutomaticEpisode.Result?
        let protectedResult: M3NativeProtectedRest.Result?
        let globalResult: M3NativeGlobalEpisode.Result?
        init(origin: M3NativeSessionOrigin, before: M3DataSnapshot, prior: M3NativeSessionCommit?,
             receipt: M3NativeSessionReceipt, commit: M3NativeSessionCommit, snapshot: M3DataSnapshot,
             actualChild: M3ActualTransition?, boundaryChild: M3DayBoundaryCommand?,
             lifecycleChild: M3NativeLifecycleChild? = nil, askResult: M3NativeAskEpisode.Result? = nil,
             automaticResult: M3NativeAutomaticEpisode.Result? = nil,
             protectedResult: M3NativeProtectedRest.Result? = nil,
             globalResult: M3NativeGlobalEpisode.Result? = nil) {
            self.origin = origin; self.before = before; self.prior = prior
            self.receipt = receipt; self.commit = commit; self.snapshot = snapshot
            self.actualChild = actualChild; self.boundaryChild = boundaryChild
            self.lifecycleChild = lifecycleChild; self.askResult = askResult
            self.automaticResult = automaticResult; self.protectedResult = protectedResult
            self.globalResult = globalResult
        }
        var batch: M3NativeCompositionBatch? { globalResult?.batch ?? protectedResult?.batch ?? askResult?.batch ?? automaticResult?.batch }
        func extensionRecord() throws -> M3NativeRestExtension? {
            if let globalResult {
                guard askResult == nil, automaticResult == nil, protectedResult == nil else { throw M3NativeSessionError.invalidJournal }
                if let record = globalResult.extensionRecord {
                    guard case let .globalEpisode(.restAction(.extend(_, seconds))) = commit.command.operation,
                          seconds == record.addedSeconds else { throw M3NativeSessionError.invalidJournal }
                }
                return globalResult.extensionRecord
            }
            let families = [askResult != nil, automaticResult != nil, protectedResult != nil].filter { $0 }.count
            guard families <= 1 else { throw M3NativeSessionError.invalidJournal }
            let records = [askResult?.extensionRecord, automaticResult?.extensionRecord, protectedResult?.extensionRecord].compactMap { $0 }
            guard records.count <= 1 else { throw M3NativeSessionError.invalidJournal }
            if let record = records.first {
                switch commit.command.operation {
                case let .askEpisode(.restAction(.extend(_, seconds))):
                    guard askResult?.extensionRecord == record, before.runtime?.configuration == snapshot.runtime?.configuration,
                          seconds == record.addedSeconds else { throw M3NativeSessionError.invalidJournal }
                case let .protectedEpisode(.restAction(.extend(_, seconds))):
                    guard protectedResult?.extensionRecord == record, commit.askProfile == M3NativeAskEpisode.profile,
                          seconds == record.addedSeconds else { throw M3NativeSessionError.invalidJournal }
                case let .automaticEpisode(.extendRest(seconds)):
                    guard automaticResult?.extensionRecord == record, seconds == record.addedSeconds else { throw M3NativeSessionError.invalidJournal }
                default: throw M3NativeSessionError.invalidJournal
                }
            }
            return records.first
        }
    }
    private struct GapEvidence: Codable, Equatable, Sendable {
        let version: Int; let priorCommitID: UUID; let operationID: UUID
        let checkpointAt: Date; let recoveredAt: Date; let classification: A17EvidenceClass
    }
    private struct State: Codable {
        let configuration: Data; let revision: Int; let active: UUID?
        let plans: [SelectedDayPlan]; let occurrences: [M3PlannedOccurrence]
        let actuals: [M3ActualInterval]; let lifecycle: [M3LifecycleInterval]
        let devices: [M3DeviceIdentity]
        var ownedAskEvents: [M3ActionEvent]? = nil
        var ownedRestExtensionEvents: [M3ActionEvent]? = nil
        var ownedProtectedEvents: [M3ActionEvent]? = nil
        var ownedProtectedSettingsEvents: [M3ActionEvent]? = nil
        var ownedExecutionPolicyEvents: [M3ActionEvent]? = nil
    }
    static func plans(_ snapshot: M3DataSnapshot, keepingLocks: Bool) throws -> [SelectedDayPlan] {
        try snapshot.planDocuments.sorted { $0.dateKey < $1.dateKey }.map { d in
            let p = try ReplayDecodes.plans.decode(d.payload)
            guard p.date.storageKey == d.dateKey else { throw M3NativeSessionError.invalidJournal }
            if keepingLocks { return p }
            return .init(date: p.date, revision: p.revision, blocks: p.blocks,
                         tombstonedBlockIDs: p.tombstonedBlockIDs, immutableBlockIDs: [], resolutionEvidence: p.resolutionEvidence)
        }
    }
    static func planDigest(_ snapshot: M3DataSnapshot, keepingLocks: Bool) throws -> String {
        struct Plans: Encodable { let plans: [SelectedDayPlan]; let occurrences: [M3PlannedOccurrence] }
        return try M3NativeWire.digest(Plans(plans: plans(snapshot, keepingLocks: keepingLocks),
            occurrences: snapshot.plannedOccurrences.sorted { $0.occurrenceID.uuidString < $1.occurrenceID.uuidString }))
    }
    static func stateDigest(_ s: M3DataSnapshot) throws -> String {
        guard let r = s.runtime else { throw M3NativeSessionError.unsupportedInput }
        return try M3NativeWire.digest(State(configuration: r.configuration, revision: r.sessionRevision, active: r.activeExecutionID,
            plans: plans(s, keepingLocks: true), occurrences: s.plannedOccurrences.sorted { $0.occurrenceID.uuidString < $1.occurrenceID.uuidString },
            actuals: s.actualIntervals.sorted { $0.executionID.uuidString < $1.executionID.uuidString },
            lifecycle: s.lifecycleIntervals.sorted { $0.intervalID.uuidString < $1.intervalID.uuidString },
            devices: s.deviceIdentities.sorted { $0.deviceID.uuidString < $1.deviceID.uuidString },
            ownedAskEvents: s.actionEvents.contains(where: { M3NativeAskEpisode.eventKinds.contains($0.kind) })
                ? s.actionEvents.filter { M3NativeAskEpisode.eventKinds.contains($0.kind) }.sorted { $0.eventID.uuidString < $1.eventID.uuidString } : nil,
            ownedRestExtensionEvents: s.actionEvents.contains(where: { $0.kind == M3NativeRestExtension.eventKind })
                ? s.actionEvents.filter { $0.kind == M3NativeRestExtension.eventKind }.sorted { $0.eventID.uuidString < $1.eventID.uuidString } : nil,
            ownedProtectedEvents: s.actionEvents.contains(where: { M3NativeProtectedRest.eventKinds.contains($0.kind) })
                ? s.actionEvents.filter { M3NativeProtectedRest.eventKinds.contains($0.kind) }.sorted { $0.eventID.uuidString < $1.eventID.uuidString } : nil,
            ownedProtectedSettingsEvents: s.actionEvents.contains(where: { $0.kind == M3NativeProtectedSettingsChild.eventKind })
                ? s.actionEvents.filter { $0.kind == M3NativeProtectedSettingsChild.eventKind }.sorted { $0.eventID.uuidString < $1.eventID.uuidString } : nil,
            ownedExecutionPolicyEvents: s.actionEvents.contains(where: { $0.kind == M3NativeExecutionPolicyChild.eventKind })
                ? s.actionEvents.filter { $0.kind == M3NativeExecutionPolicyChild.eventKind }.sorted { $0.eventID.uuidString < $1.eventID.uuidString } : nil))
    }
    static func requireSupported(_ s: M3DataSnapshot, enrollment: M3NativeProtectedEnrollment? = nil, effective: M3NativeEffectiveProtectedAuthority? = nil) throws {
        guard let r = s.runtime, r.session == nil, r.onboarding == nil,
              r.sessionRevision >= 0, r.sessionRevision < Int.max - 3,
              s.quarantine.isEmpty, s.retentionState == nil, s.reminderDocuments.isEmpty,
              s.planProposals.isEmpty, s.deviceIdentities.contains(where: { $0.deviceID == r.deviceID }) else {
            throw M3NativeSessionError.unsupportedInput
        }
        let c = try ReplayDecodes.configurations.decode(r.configuration)
        try c.validate()
        if let effective {
            guard effective.deviceID == r.deviceID, effective.configurationRevision == c.revision,
                  effective.configurationDigest == M3NativeWire.digest(r.configuration),
                  effective.selectedIDs == c.protectedApplications.map(\.id).sorted(),
                  effective.selectedDigest == (try M3NativeWire.digest(effective.selectedIDs)) else { throw M3NativeSessionError.invalidAuthority }
        } else if let enrollment { try enrollment.require(s, root: enrollment.root, scope: enrollment.executorScope) }
        else { guard c.protectedApplications.isEmpty else { throw M3NativeSessionError.unsupportedInput } }
        _ = try plans(s, keepingLocks: true)
    }
    static func makeOrigin(_ s: M3DataSnapshot, command c: M3NativeSessionCommand) throws -> M3NativeSessionOrigin {
        try requireSupported(s, enrollment: c.protectedEnrollment)
        if let enrollment = c.protectedEnrollment {
            guard c.domain == "isolated", c.operationID == enrollment.originOperationID, !s.plannedOccurrences.contains(where: { $0.kind == .rest && $0.startsAt <= c.reading.wallTime && c.reading.wallTime < $0.endsAt }) else { throw M3NativeSessionError.unsupportedInput }
            try M3NativeProtectedRest.qualifyPolicies(s, enrollment: enrollment, from: c.reading.wallTime, through: c.reading.wallTime)
        }
        guard s.runtime?.sessionRevision == 0, s.actualIntervals.isEmpty, s.lifecycleIntervals.isEmpty,
              s.actionEvents.isEmpty, s.actionReceipts.isEmpty, s.runtime?.activeExecutionID == nil,
              c.operation == .beginOrRecover else { throw M3NativeSessionError.unsupportedInput }
        guard try M3NativeWire.decode(GentleLoopConfiguration.self, s.runtime!.configuration).executionPolicy == nil else { throw M3NativeSessionError.unsupportedInput }
        let locks = try Dictionary(uniqueKeysWithValues: plans(s, keepingLocks: true).map { ($0.date.storageKey, $0.immutableBlockIDs) })
        return .init(version: 1, lineageID: M3NativeWire.id(c.operationID, "lineage"), operationID: c.operationID,
            eventID: M3NativeWire.id(c.operationID, "origin"), root: c.root, deviceID: c.deviceID,
            domain: c.domain, executorScope: c.executorScope, configurationDigest: M3NativeWire.digest(s.runtime!.configuration),
            planDigest: try planDigest(s, keepingLocks: false), deviceDigest: try M3NativeWire.digest(s.deviceIdentities.sorted { $0.deviceID.uuidString < $1.deviceID.uuidString }),
            initialPlanLocks: locks, coverage: try (c.protectedEnrollment == nil ? M3NativeCoverage.capture(s, at: c.reading.wallTime) : M3NativeCoverage.chronology(s, at: c.reading.wallTime)), protectedEnrollment: c.protectedEnrollment)
    }
    /// A replay depends only on the snapshot and on the system time zone
    /// database that coverage chronology reads. A single pass of the producer,
    /// owner and repository asks about the same unchanged journal many times,
    /// and each full replay re-decodes and re-derives every commit. A journal
    /// whose exact encoding and database version both match an accepted replay
    /// reuses that result. Any other byte or version replays in full; an
    /// unavailable database bypasses reuse; failures are never remembered.
    static func audit(_ snapshot: M3DataSnapshot) throws -> Self? {
        #if DEBUG
        auditProbeForTesting?.record(replay: false)
        #endif
        guard let database = M3SelectedDayResolutionDatabase.system.sample() else { return try replay(snapshot) }
        var key: AcceptedAuditMemo.Key?
        if let accepted = AcceptedAuditMemo.shared.accepted(for: snapshot, database: database, key: &key) { return accepted }
        let value = try replay(snapshot)
        // Remember only when the database did not change during the replay.
        if let value, M3SelectedDayResolutionDatabase.system.sample() == database,
           let key = key ?? AcceptedAuditMemo.Key(snapshot, database: database) {
            AcceptedAuditMemo.shared.remember(value, key: key)
        }
        return value
    }

    #if DEBUG
    /// Counts audits and full replays made by the current task, for tests and
    /// timing probes only. It has no effect on any audit result.
    final class AuditProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = (calls: 0, replays: 0)
        var calls: Int { lock.withLock { counts.calls } }
        var replays: Int { lock.withLock { counts.replays } }
        func record(replay: Bool) { lock.withLock { if replay { counts.replays += 1 } else { counts.calls += 1 } } }
    }
    @TaskLocal static var auditProbeForTesting: AuditProbe?
    /// The full replay without reuse, as every audit ran before reuse existed.
    static func uncachedAuditForTesting(_ snapshot: M3DataSnapshot) throws -> Self? { try replay(snapshot) }
    /// The exact representation reuse compares; nil when it cannot be encoded.
    static func reuseRepresentationForTesting(_ snapshot: M3DataSnapshot) -> Data? { AcceptedAuditMemo.Key.representation(snapshot) }
    #endif

    private static func replay(_ snapshot: M3DataSnapshot) throws -> Self? {
        #if DEBUG
        auditProbeForTesting?.record(replay: true)
        #endif
        guard M3NativeWire.contains(snapshot) else { return nil }
        guard snapshot.actionEvents.allSatisfy({ ([M3NativeWire.originKind, M3NativeWire.commitKind, M3NativeRestExtension.eventKind] + M3NativeAskEpisode.eventKinds + M3NativeProtectedRest.eventKinds + [M3NativeProtectedSettingsChild.eventKind, M3NativeExecutionPolicyChild.eventKind]).contains($0.kind) }),
              Set(snapshot.actionEvents.map(\.eventID)).count == snapshot.actionEvents.count,
              Set(snapshot.actionReceipts.map(\.operationID)).count == snapshot.actionReceipts.count else {
            throw M3NativeSessionError.invalidJournal
        }
        let origins = snapshot.actionEvents.filter { $0.kind == M3NativeWire.originKind }
        guard origins.count == 1, let payload = origins[0].payload else { throw M3NativeSessionError.invalidJournal }
        let origin = try M3NativeWire.decode(M3NativeSessionOrigin.self, payload)
        // Decode and structurally order every frame before selecting a baseline.
        // The first settings candidate alone supplies the original bytes.
        let entries = try snapshot.actionEvents.filter { $0.kind == M3NativeWire.commitKind }.map { e -> (M3ActionEvent, M3NativeSessionCommit) in
            guard let data = e.payload else { throw M3NativeSessionError.invalidJournal }
            return (e, try ReplayDecodes.commits.decode(data))
        }.sorted { $0.1.ordinal < $1.1.ordinal }
        guard !entries.isEmpty else { throw M3NativeSessionError.invalidJournal }
        var envelopeDigest: String?
        for (index, entry) in entries.enumerated() {
            let (event, frame) = entry, c = frame.command
            guard frame.version == 1, frame.ordinal == index, frame.lineageID == origin.lineageID,
                  event.eventID == c.frameID, event.idempotencyKey == c.frameID,
                  event.occurredAt == c.reading.wallTime, event.payload == (try M3NativeWire.encode(frame)),
                  c.previousCommitDigest == envelopeDigest else { throw M3NativeSessionError.invalidJournal }
            envelopeDigest = M3NativeWire.digest(event.payload!)
        }
        let firstSettings = entries.first { $0.1.command.isAuthoredSettings }
        let baselineConfiguration: Data
        if let firstSettings {
            switch firstSettings.1.command.operation {
            case let .protectedSettings(change):
                guard let baseline = change.baselineConfiguration else { throw M3NativeSessionError.invalidJournal }
                baselineConfiguration = baseline
            case let .executionPolicy(change):
                guard let baseline = change.baselineConfiguration else { throw M3NativeSessionError.invalidJournal }
                baselineConfiguration = baseline
            default: throw M3NativeSessionError.invalidJournal
            }
        } else {
            guard let configuration = snapshot.runtime?.configuration else { throw M3NativeSessionError.invalidJournal }
            baselineConfiguration = configuration
        }
        let baselineSnapshot = changing(snapshot, configuration: baselineConfiguration)
        try requireSupported(baselineSnapshot, enrollment: origin.protectedEnrollment)
        if let enrollment = origin.protectedEnrollment {
            guard origin.domain == "isolated", enrollment.originOperationID == origin.operationID,
                  enrollment.lineageID == origin.lineageID, enrollment.coverageEndsAt == origin.coverage.endsAt else { throw M3NativeSessionError.invalidJournal }
        }
        guard origin.version == 1, payload == (try M3NativeWire.encode(origin)), origin.eventID == origins[0].eventID,
              origins[0].idempotencyKey == origin.eventID, origins[0].occurredAt == origin.coverage.startsAt,
              origin.lineageID == M3NativeWire.id(origin.operationID, "lineage"),
              origin.eventID == M3NativeWire.id(origin.operationID, "origin"),
              ["production", "isolated"].contains(origin.domain), !origin.executorScope.isEmpty,
              origin.root.epoch > 0, origin.root.generation > 0,
              origin.deviceID == snapshot.runtime?.deviceID,
              origin.configurationDigest == M3NativeWire.digest(baselineConfiguration),
              origin.planDigest == (try planDigest(snapshot, keepingLocks: false)),
              origin.deviceDigest == (try M3NativeWire.digest(snapshot.deviceIdentities.sorted { $0.deviceID.uuidString < $1.deviceID.uuidString })),
              snapshot.deviceIdentities.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite && $0.createdAt <= origin.coverage.startsAt }),
              origin.coverage == (try (origin.protectedEnrollment == nil ? M3NativeCoverage.capture(baselineSnapshot, at: origin.coverage.startsAt) : M3NativeCoverage.chronology(baselineSnapshot, at: origin.coverage.startsAt))) else {
            throw M3NativeSessionError.invalidJournal
        }
        let basePlans = try plans(snapshot, keepingLocks: false)
        guard Set(origin.initialPlanLocks.keys) == Set(basePlans.map { $0.date.storageKey }) else {
            throw M3NativeSessionError.invalidJournal
        }
        let documents = try basePlans.map { p -> M3PlanDocument in
            let locks = origin.initialPlanLocks[p.date.storageKey]!
            guard Set(locks).count == locks.count, Set(locks).isSubset(of: Set(p.blocks.map(\.id))) else {
                throw M3NativeSessionError.invalidJournal
            }
            return .init(dateKey: p.date.storageKey, payload: try M3NativeWire.encode(SelectedDayPlan(date: p.date,
                revision: p.revision, blocks: p.blocks, tombstonedBlockIDs: p.tombstonedBlockIDs,
                immutableBlockIDs: locks, resolutionEvidence: p.resolutionEvidence)))
        }
        let r = snapshot.runtime!
        var replay = M3DataSnapshot(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: [],
            runtime: .init(deviceID: r.deviceID, configuration: baselineConfiguration, session: nil, onboarding: nil,
                activeExecutionID: nil, sessionRevision: 0), quarantine: [], planDocuments: documents,
            deviceIdentities: snapshot.deviceIdentities)
        var prior: M3NativeSessionCommit?, priorDigest: String?
        var roots: [UUID: M3NativeSessionReceipt] = [:], points: [UUID: M3NativeRetiredPoint] = [:]
        var slots: [Int: UUID] = [:], openings: [UUID: UUID] = [:]
        var lifecyclePoints: [UUID: M3NativeRetiredLifecyclePoint] = [:]
        var cleanups: [UUID: M3NativePendingCleanup] = [:]
        var globalPendingCloses: [UUID: M3NativeGlobalPendingClose] = [:]
        var reserved = Set<UUID>()
        var context = try ReplayContext.initial(origin, configuration: baselineConfiguration)
        var protectedPending: [UUID: M3NativeProtectedPending] = [:]
        var protectedOutcomes: [UUID: M3NativeProtectedOutcome] = [:]
        var validatedOpenings: [UUID: M3NativeValidatedOpening] = [:]
        for (index, entry) in entries.enumerated() {
            let (event, frame) = entry, c = frame.command
            guard frame.version == 1, frame.ordinal == index, frame.lineageID == origin.lineageID,
                  event.eventID == c.frameID, event.idempotencyKey == event.eventID,
                  event.occurredAt == c.reading.wallTime, event.payload == (try M3NativeWire.encode(frame)),
                  c.previousCommitDigest == priorDigest,
                  roots[c.operationID] == nil, (index != 0 || c.operationID == origin.operationID) else {
                throw M3NativeSessionError.invalidJournal
            }
            let d = try derive(c, origin: origin, before: replay, prior: prior, openings: openings, context: context)
            guard d.commit == frame,
                  let rootReceipt = snapshot.actionReceipts.first(where: { $0.operationID == c.operationID }),
                  rootReceipt.requestData == (try M3NativeWire.encode(c)),
                  rootReceipt.resultData == (try M3NativeWire.encode(d.receipt)) else {
                throw M3NativeSessionError.invalidJournal
            }
            for (offset, owner) in d.receipt.effects.revisionOwners.enumerated() {
                let revision = c.expectedRevision + offset + 1
                guard slots.updateValue(owner, forKey: revision) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            var createdIDs = [c.operationID, c.frameID, frame.checkpoint.id]
                + d.receipt.effects.children.map(\.operationID)
                + d.receipt.effects.newActuals.map(\.executionID)
                + d.receipt.effects.newLifecycle.map(\.intervalID)
                + (d.receipt.effects.askEpisode?.events.map(\.eventID) ?? [])
                + (d.receipt.effects.automatic?.events.map(\.eventID) ?? [])
                + (d.receipt.effects.globalEpisode?.events.map(\.eventID) ?? [])
            for child in d.receipt.effects.children {
                if let ask = try? M3NativeWire.decode(M3AskFirstTransitionCommand.self, child.requestData) {
                    if ask.effect == .offer || ask.effect == .replaceAdjacentRest { createdIDs.append(ask.replacementPending.generationID) }
                    createdIDs += (ask.observedMissedRestOccurrences ?? []).map(\.generationID)
                }
            }
            if frame.marker.sessionID != prior?.marker.sessionID { createdIDs.append(frame.marker.sessionID) }
            if let request = c.lifecycleRequest {
                createdIDs += request.facts.map(\.eventID)
                if c.isLifecycleBaseline { createdIDs += [request.registration.id, request.registration.incarnation] }
            }
            let existingEventIDs = Set((d.receipt.effects.askEpisode?.events ?? []).map(\.eventID) + (d.receipt.effects.automatic?.events ?? []).map(\.eventID) + (d.receipt.effects.globalEpisode?.events ?? []).map(\.eventID))
            createdIDs += (d.receipt.effects.protectedRest?.events ?? []).filter { !existingEventIDs.contains($0.eventID) }.map(\.eventID)
            if let request = c.frontmostRequest {
                createdIDs += request.facts.map(\.eventID)
                if request.facts.first?.baseline == true { createdIDs += [request.registration.id, request.registration.incarnation] }
            }
            if let child = d.receipt.effects.protectedSettings?.child {
                createdIDs += [child.handover.registration.id, child.handover.registration.incarnation, child.handover.baseline.eventID]
            }
            if index == 0 { createdIDs += [origin.eventID, origin.lineageID] }
            guard Set(createdIDs).count == createdIDs.count,
                  createdIDs.allSatisfy({ reserved.insert($0).inserted }) else { throw M3NativeSessionError.invalidJournal }
            for a in d.receipt.effects.newActuals {
                openings[a.executionID] = d.receipt.effects.children.first(where: { child in
                    if let t = try? M3NativeWire.decode(M3ActualTransition.self, child.requestData) { return t.start?.executionID == a.executionID }
                    if let t = try? M3NativeWire.decode(M3AskFirstTransitionCommand.self, child.requestData) { return t.openingActual?.executionID == a.executionID }
                    return false
                })?.operationID ?? c.operationID
            }
            for fact in try openingFacts(d.receipt.effects) {
                guard validatedOpenings.updateValue(fact, forKey: fact.actual.executionID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            for point in d.receipt.effects.retiredPoints {
                guard points.updateValue(point, forKey: point.original.executionID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            for point in d.receipt.effects.lifecycle?.retiredLifecyclePoints ?? [] {
                guard lifecyclePoints.updateValue(point, forKey: point.original.intervalID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            if let cleanup = d.receipt.effects.pendingCleanup {
                guard cleanups.updateValue(cleanup, forKey: cleanup.eventID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            for change in d.receipt.effects.globalEpisode?.pendingCloses ?? [] {
                guard globalPendingCloses.updateValue(change, forKey: change.eventID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            for (event, value) in try M3NativeProtectedRest.outcomes(d.receipt.effects.protectedRest?.events ?? []) {
                guard protectedOutcomes.updateValue(value, forKey: event.eventID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            for change in d.receipt.effects.protectedRest?.pendingChanges ?? [] {
                guard protectedPending.updateValue(change, forKey: change.eventID) == nil else { throw M3NativeSessionError.invalidJournal }
            }
            for child in d.receipt.effects.children {
                guard snapshot.actionReceipts.first(where: { $0.operationID == child.operationID }) == child else {
                    throw M3NativeSessionError.invalidJournal
                }
            }
            for owned in d.receipt.effects.runtimeEvents where owned.kind == M3NativeRestExtension.eventKind {
                guard snapshot.actionEvents.first(where: { $0.eventID == owned.eventID }) == owned else { throw M3NativeSessionError.invalidJournal }
            }
            try context.accept(d, before: replay)
            roots[c.operationID] = d.receipt; replay = d.snapshot
            prior = frame; priorDigest = M3NativeWire.digest(event.payload!)
        }
        guard let latest = prior, let digest = priorDigest,
              Set(replay.actionReceipts.map(\.operationID)) == Set(snapshot.actionReceipts.map(\.operationID)),
              Set(replay.actionEvents.map(\.eventID)) == Set(snapshot.actionEvents.map(\.eventID)),
              try stateDigest(replay) == stateDigest(snapshot) else { throw M3NativeSessionError.invalidJournal }
        if context.effectiveProtection != nil { try M3NativeProtectedRest.requireWinners(snapshot, context: context) }
        return .init(origin: origin, latest: latest, latestDigest: digest, receipts: roots,
            retiredPoints: points, revisionOwners: slots, retiredLifecyclePoints: lifecyclePoints, pendingCleanups: cleanups, globalPendingCloses: globalPendingCloses, validatedOpenings: validatedOpenings, protectedPending: protectedPending, protectedOutcomes: protectedOutcomes, context: context)
    }

    static func derive(_ c: M3NativeSessionCommand, origin: M3NativeSessionOrigin, before: M3DataSnapshot,
                       prior: M3NativeSessionCommit?, openings: [UUID: UUID]? = nil, context: ReplayContext = .empty) throws -> Derivation {
        try context.requirePrefix(before, prior: prior)
        try requireSupported(before, enrollment: origin.protectedEnrollment, effective: context.effectiveProtection)
        guard c.protectedEnrollment == origin.protectedEnrollment, c.expectedSettingsGeneration == context.settingsGeneration,
              c.expectedPolicyGeneration == context.policyGeneration,
              c.isProtectedSettings || c.settingsHandover == nil else { throw M3NativeSessionError.invalidAuthority }
        guard (c.skippedOccurrenceID == nil && c.policyEntryOccurrenceID == nil)
                || c.operation == .beginOrRecover || c.isLifecycleBaseline,
              c.skippedOccurrenceID == nil || c.policyEntryOccurrenceID == nil,
              c.skipHoldsAcrossReturns == nil || (c.skipHoldsAcrossReturns == true && c.skippedOccurrenceID != nil) else {
            throw M3NativeSessionError.invalidAuthority
        }
        guard c.format == M3NativeWire.requestFormat, c.version == 1, M3NativeWire.valid(c.reading),
              c.root == origin.root, c.domain == origin.domain, c.executorScope == origin.executorScope,
              c.deviceID == origin.deviceID, validProcess(c.process),
              c.expectedRevision == before.runtime?.sessionRevision,
              c.expectedStateDigest == (try stateDigest(before)),
              c.expectedRevision >= 0, c.expectedRevision < Int.max - 3,
              c.reading.wallTime >= origin.coverage.startsAt, c.reading.wallTime <= origin.coverage.endsAt else {
            throw M3NativeSessionError.invalidAuthority
        }
        if let prior {
            guard c.reading.wallTime >= prior.checkpoint.at,
                  c.previousCommitDigest == (try M3NativeWire.digest(prior)) else { throw M3NativeSessionError.clockBeforeEvidence }
            if c.operation != .beginOrRecover && !c.isLifecycleBaseline {
                guard prior.marker.state == .running, prior.command.process == c.process,
                      prior.command.reading.continuousTime.scopeID == c.reading.continuousTime.scopeID,
                      c.reading.continuousTime.seconds >= prior.command.reading.continuousTime.seconds else {
                    throw M3NativeSessionError.invalidAuthority
                }
            }
        } else {
            guard c.previousCommitDigest == nil, c.operation == .beginOrRecover,
                  c.operationID == origin.operationID else { throw M3NativeSessionError.invalidAuthority }
        }
        try M3NativeLifecycleKernel.requireContinuation(c, origin: origin, prior: prior)
        let savedPolicy = try ReplayDecodes.configurations.decode(before.runtime!.configuration).executionPolicy
        if let policy = context.globalPolicy {
            guard prior?.globalPolicy == policy, savedPolicy == GentleLoopExecutionPolicy(mode: policy.mode) else { throw M3NativeSessionError.invalidAuthority }
            switch c.operation {
            case .askEpisode, .automaticEpisode, .protectedEpisode, .actual, .automaticBoundary: throw M3NativeSessionError.unsupportedMutation
            default: break
            }
        } else { guard prior?.globalPolicy == nil, savedPolicy == nil, !c.isGlobalEpisode else { throw M3NativeSessionError.invalidAuthority } }
        if context.globalPolicy == nil, prior?.askProfile != nil && context.effectiveProtection == nil {
            switch c.operation {
            case .actual, .automaticBoundary, .cleanExit:
                guard try M3NativeAskEpisode.normalIsCurrent(before, at: c.reading.wallTime, context: context) else {
                    throw M3NativeSessionError.expiredCommand
                }
                if case .actual = c.operation, context.active(before) != nil { throw M3NativeSessionError.unsupportedMutation }
                if case .actual = c.operation, try M3NativeAskEpisode.pending(before)?.status == .awaitingDecision {
                    throw M3NativeSessionError.unsupportedMutation
                }
            default: break
            }
        }
        if context.globalPolicy == nil, prior?.automaticProfile != nil {
            guard prior?.automaticProfile == M3NativeAutomaticEpisode.profile, prior?.askProfile == nil, origin.domain == "isolated" else { throw M3NativeSessionError.invalidAuthority }
            switch c.operation {
            case .actual, .askEpisode: throw M3NativeSessionError.unsupportedMutation
            case .cleanExit where context.effectiveProtection == nil:
                guard try M3NativeAutomaticEpisode.normalIsCurrent(before, at: c.reading.wallTime, context: context) else { throw M3NativeSessionError.expiredCommand }
            default: break
            }
        }
        if context.effectiveProtection != nil {
            switch c.operation {
            case .askEpisode(.reconcile), .askEpisode(.action), .askEpisode(.restAction),
                 .automaticEpisode(.reconcile), .automaticBoundary:
                throw M3NativeSessionError.unsupportedMutation
            default: break
            }
        }
        // A clean exit normally closes the open actual at its own reading. One
        // that reaches the exact end of the block in progress (its planned end,
        // or the end of its Rest extension) before that block was reconciled
        // closes it there instead, and enters nothing after it: a run can hand
        // off at a block's exact end even when its wake is observed late. Any
        // other owed transition still refuses the exit.
        var cleanExitAt = c.reading.wallTime
        if context.globalPolicy != nil, c.operation == .cleanExit,
           prior?.lifecycleState?.mode == .interactive, context.effectiveProtection == nil {
            guard let prior else { throw M3NativeSessionError.expiredCommand }
            if try !M3NativeTemporalFrontier.current(before, prior: prior, at: c.reading.wallTime, context: context) {
                guard let end = try Self.cleanExitBoundary(before, prior: prior, context: context),
                      end <= c.reading.wallTime else { throw M3NativeSessionError.expiredCommand }
                cleanExitAt = end
            }
        }
        let now = c.reading.wallTime
        var actual = before.actualIntervals, life = before.lifecycleIntervals
        let open = actual.filter { $0.endedAt == nil }
        guard open.count <= 1, before.runtime?.activeExecutionID == open.first?.executionID else { throw M3NativeSessionError.invalidJournal }
        var fresh: [M3ActualInterval] = [], closed: [M3ActualInterval] = [], retired: [M3NativeRetiredPoint] = []
        var newLife: [M3LifecycleInterval] = [], children: [M3ActionReceipt] = [], owners: [UUID] = []
        var childActual: M3ActualTransition?, childBoundary: M3DayBoundaryCommand?
        var lifecycleEffects: M3NativeLifecycleEffects?, lifecycleChild: M3NativeLifecycleChild?
        var askResult: M3NativeAskEpisode.Result?, askEffects: M3NativeAskEffects?
        var ownedEvents: [M3ActionEvent] = []
        var automaticResult: M3NativeAutomaticEpisode.Result?, automaticEffects: M3NativeAutomaticEffects?
        var protectedResult: M3NativeProtectedRest.Result?, protectedEffects: M3NativeProtectedEffects?
        var settingsEffects: M3NativeProtectedSettingsEffects?
        var policyEffects: M3NativeExecutionPolicyEffects?, globalEffects: M3NativeGlobalEffects?
        var globalResult: M3NativeGlobalEpisode.Result?
        var configuration = before.runtime!.configuration
        var session = prior?.marker.sessionID ?? M3NativeWire.id(c.operationID, "session")
        var markerState: A17LifecycleMarker.State = .running
        func close(_ at: Date, allowPoint: Bool) throws {
            guard let a = actual.first(where: { $0.endedAt == nil }) else { return }
            guard at >= a.startedAt else { throw M3NativeSessionError.clockBeforeEvidence }
            // An outstanding predecessor must be closed at its own tracked end
            // by B02 before a later manual/clean operation can proceed. This
            // bound also participates in every historical frame reconstruction.
            guard let workday = a.workdaySnapshot, at <= workday.endsAt else {
                throw M3NativeSessionError.unsupportedMutation
            }
            actual.removeAll { $0.executionID == a.executionID }
            if at == a.startedAt {
                guard allowPoint, let prior, prior.checkpoint.openExecutionID == a.executionID,
                      prior.checkpoint.at == a.startedAt,
                      let opening = openings?[a.executionID] ?? openingOwner(a.executionID, in: before) else {
                    throw M3NativeSessionError.invalidJournal
                }
                retired.append(.init(original: a, openingOperationID: opening,
                    checkpointCommitID: prior.command.frameID, at: at))
            } else {
                let row = closing(a, at: at); closed.append(row); actual.append(row)
            }
        }
        func apply(_ t: M3ActualTransition) throws -> M3ActionReceipt {
            try validateTransition(t, snapshot: changing(before, actual: actual, lifecycle: life,
                revision: c.expectedRevision + owners.count, active: actual.first(where: { $0.endedAt == nil })?.executionID), coverage: origin.coverage)
            let ended = actual.first { $0.endedAt == nil }?.executionID
            try close(t.at, allowPoint: false)
            if let start = t.start {
                let ctx = t.runtimeContext!
                let a = M3ActualInterval(executionID: start.executionID, kind: start.kind, startedAt: t.at,
                    endedAt: nil, plannedOccurrenceID: start.plannedOccurrenceID, reasonCode: "nativeTransition",
                    workdaySnapshot: .init(ruleID: ctx.coverageRuleID, ruleRevision: ctx.coverageRuleRevision,
                        localDayKey: ctx.coverageLocalDayKey, startsAt: ctx.coverageStartAt, endsAt: ctx.coverageEndAt,
                        timeZoneIdentifier: ctx.coverageTimeZoneIdentifier))
                actual.append(a); fresh.append(a)
            }
            owners.append(t.operationID)
            return .init(operationID: t.operationID, requestData: try M3NativeWire.encode(t),
                resultData: try M3NativeWire.encode(M3ActualTransitionResult(endedExecutionID: ended, activeExecutionID: t.start?.executionID)))
        }
        switch c.operation {
        case .lifecycle:
            guard let prior else { throw M3NativeSessionError.invalidAuthority }
            let d = try M3NativeLifecycleKernel.derive(c, origin: origin, before: before, prior: prior, context: context)
            actual = d.actual; life = d.lifecycle; fresh = d.fresh; closed = d.closed
            retired = d.points; newLife = d.newLifecycle; lifecycleEffects = d.effects; session = d.effects.state.sessionID
            let child = M3NativeLifecycleChild(format: "m3-native-session-lifecycle-child", version: 1,
                operationID: M3NativeWire.id(c.operationID, "lifecycle-child"), parentOperationID: c.operationID,
                requestDigest: try M3NativeWire.digest(c), beforeDigest: c.expectedStateDigest,
                afterDigest: try stateDigest(changing(before, actual: actual, lifecycle: life, revision: c.expectedRevision + 1)))
            lifecycleChild = child; owners = [child.operationID]
            children = [.init(operationID: child.operationID, requestData: try M3NativeWire.encode(child),
                resultData: try M3NativeWire.encode(M3NativeLifecycleChildResult(revision: c.expectedRevision + 1,
                    state: d.effects.state, activeExecutionID: actual.first { $0.endedAt == nil }?.executionID)))]
        case .beginOrRecover:
            session = M3NativeWire.id(c.operationID, "session")
            if let prior {
                guard prior.checkpoint.openExecutionID == open.first?.executionID,
                      prior.checkpoint.openKind == open.first?.kind else { throw M3NativeSessionError.invalidJournal }
                try close(prior.checkpoint.at, allowPoint: true)
                let classification: A17EvidenceClass = prior.marker.state == .cleanExit ? .unavailable : .unknown
                let evidence = try M3NativeWire.encode(GapEvidence(version: 1, priorCommitID: prior.command.frameID,
                    operationID: c.operationID, checkpointAt: prior.checkpoint.at, recoveredAt: now, classification: classification))
                for day in origin.coverage.days {
                    guard let w = day.workday else { continue }
                    let start = max(prior.checkpoint.at, max(w.startsAt, origin.coverage.startsAt)), end = min(now, w.endsAt)
                    guard start < end else { continue }
                    let i = newLife.count, id = M3NativeWire.id(c.operationID, "gap-\(i)")
                    let a = M3ActualInterval(executionID: id, kind: classification == .unknown ? .unknown : .unavailable,
                        startedAt: start, endedAt: end, plannedOccurrenceID: nil, reasonCode: "nativeSessionRecovery",
                        evidencePayload: evidence, workdaySnapshot: w)
                    let l = M3LifecycleInterval(intervalID: M3NativeWire.id(c.operationID, "lifecycle-\(i)"),
                        kind: classification == .unknown ? .unknown : .unavailable, startedAt: start, endedAt: end,
                        reasonCode: "nativeSessionRecovery", evidencePayload: evidence)
                    fresh.append(a); actual.append(a); newLife.append(l); life.append(l)
                }
            }
            if let raw = try origin.coverage.startup(at: now, executionID: c.executionID, skipping: c.skippedOccurrenceID ?? context.startupSkippedOccurrenceID, enteringByPolicy: c.policyEntryOccurrenceID), let a = context.effectiveProtection != nil && prior != nil ? M3NativeProtectedRest.qualificationWait(raw) : raw { fresh.append(a); actual.append(a) }
            owners = [c.operationID]
        case .cleanExit:
            try close(cleanExitAt, allowPoint: true); owners = [c.operationID]; markerState = .cleanExit
        case let .actual(intent):
            let t = try transition(intent, command: c, snapshot: before, coverage: origin.coverage)
            childActual = t; children = [try apply(t)]
        case .automaticBoundary where prior?.automaticProfile != nil:
            guard let prior else { throw M3NativeSessionError.invalidAuthority }
            let d = try M3NativeAutomaticEpisode.derive(.reconcile, command: c, origin: origin, before: before, prior: prior, context: context)
            guard !d.revisionOwners.isEmpty else { throw M3NativeSessionError.unsupportedMutation }
            automaticResult = d; automaticEffects = d.effects; ownedEvents = d.effects.events
            actual = d.snapshot.actualIntervals; life = d.snapshot.lifecycleIntervals
            let beforeIDs = Set(before.actualIntervals.map(\.executionID))
            fresh = actual.filter { !beforeIDs.contains($0.executionID) }
            closed = actual.filter { a in before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0 != a }) }
            retired = d.points; owners = d.revisionOwners; children = d.batch.children
        case .automaticBoundary:
            let intent: M3DayBoundaryIntent = now == origin.coverage.endsAt ? .closePredecessorOnly : .full
            guard let b = try M3DayBoundaryService.prepare(snapshot: before, reading: c.reading, globalPolicy: .automatic,
                topology: .asymmetric, retryDelay: .oneMinute, identities: c.boundaryIDs, intent: intent) else {
                throw M3NativeSessionError.unsupportedMutation
            }
            for step in b.steps {
                guard case let .actual(t) = step else { throw M3NativeSessionError.unsupportedMutation }
                if let planned = t.start?.plannedOccurrenceID {
                    let persisted = try plans(before, keepingLocks: true).flatMap(\.blocks).first { $0.id == planned }
                    guard persisted?.startPolicyOverride == .automatic else { throw M3NativeSessionError.unsupportedMutation }
                }
                children.append(try M3DayBoundaryAuthority.tagging(apply(t), owner: b.identities.boundary))
            }
            let authority = M3DayBoundaryAuthority(command: b)
            let result = try authority.result(from: children)
            children.append(.init(operationID: b.identities.boundary, requestData: try authority.encodedRequest(), resultData: try M3NativeWire.encode(result)))
            childBoundary = b
        case .executionPolicy, .globalEpisode:
            guard let prior else { throw M3NativeSessionError.invalidAuthority }
            let d: M3NativeGlobalEpisode.Result
            if case let .globalEpisode(operation) = c.operation {
                d = try M3NativeGlobalEpisode.derive(operation, command: c, origin: origin, before: before, prior: prior, context: context)
            } else { d = try M3NativeExecutionPolicy.derive(command: c, origin: origin, before: before, prior: prior, context: context) }
            guard !d.owners.isEmpty else { throw M3NativeSessionError.unsupportedMutation }
            globalResult = d; globalEffects = d.effects; policyEffects = d.policy
            protectedEffects = d.protected?.effects; lifecycleChild = d.lifecycleChild; lifecycleEffects = d.lifecycle
            configuration = d.snapshot.runtime!.configuration
            ownedEvents = d.effects.events; actual = d.snapshot.actualIntervals; life = d.snapshot.lifecycleIntervals
            newLife = life.filter { a in !before.lifecycleIntervals.contains(where: { $0.intervalID == a.intervalID }) }
            let beforeIDs = Set(before.actualIntervals.map(\.executionID))
            fresh = actual.filter { !beforeIDs.contains($0.executionID) }
            closed = actual.filter { a in before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0 != a }) }
            retired = d.points; owners = d.owners; children = d.batch.children
        case .protectedSettings:
            guard let prior else { throw M3NativeSessionError.invalidAuthority }
            let settings = try M3NativeProtectedSettings.derive(command: c, origin: origin, before: before, prior: prior, context: context)
            let d = settings.protected
            protectedResult = d; protectedEffects = d.effects; automaticEffects = d.automatic; askEffects = d.ask
            settingsEffects = .init(child: settings.child); configuration = settings.child.afterConfiguration
            lifecycleChild = settings.lifecycleChild; lifecycleEffects = settings.lifecycle
            newLife = d.snapshot.lifecycleIntervals.filter { a in !before.lifecycleIntervals.contains(where: { $0.intervalID == a.intervalID }) }
            ownedEvents = d.effects.events; actual = d.snapshot.actualIntervals; life = d.snapshot.lifecycleIntervals
            let beforeIDs = Set(before.actualIntervals.map(\.executionID))
            fresh = actual.filter { !beforeIDs.contains($0.executionID) }
            closed = actual.filter { a in before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0 != a }) }
            retired = d.points; owners = d.owners; children = d.batch.children
        case let .protectedEpisode(operation):
            guard let prior, context.effectiveProtection != nil else { throw M3NativeSessionError.invalidAuthority }
            let d = try M3NativeProtectedRest.derive(operation, command: c, origin: origin, before: before, prior: prior, context: context)
            guard !d.owners.isEmpty else { throw M3NativeSessionError.unsupportedMutation }
            protectedResult = d; protectedEffects = d.effects; automaticEffects = d.automatic; askEffects = d.ask
            ownedEvents = d.effects.events; actual = d.snapshot.actualIntervals; life = d.snapshot.lifecycleIntervals
            let beforeIDs = Set(before.actualIntervals.map(\.executionID))
            fresh = actual.filter { !beforeIDs.contains($0.executionID) }
            closed = actual.filter { a in before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0 != a }) }
            retired = d.points; owners = d.owners; children = d.batch.children
        case let .automaticEpisode(operation):
            guard let prior else { throw M3NativeSessionError.invalidAuthority }
            let d = try M3NativeAutomaticEpisode.derive(operation, command: c, origin: origin, before: before, prior: prior, context: context)
            guard !d.revisionOwners.isEmpty else { throw M3NativeSessionError.unsupportedMutation }
            automaticResult = d; automaticEffects = d.effects; ownedEvents = d.effects.events
            actual = d.snapshot.actualIntervals; life = d.snapshot.lifecycleIntervals
            let beforeIDs = Set(before.actualIntervals.map(\.executionID))
            fresh = actual.filter { !beforeIDs.contains($0.executionID) }
            closed = actual.filter { a in before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0 != a }) }
            retired = d.points; owners = d.revisionOwners; children = d.batch.children
        case let .askEpisode(operation):
            guard let prior else { throw M3NativeSessionError.invalidAuthority }
            let d = try M3NativeAskEpisode.derive(operation, command: c, origin: origin, before: before, prior: prior, context: context)
            guard !d.revisionOwners.isEmpty else { throw M3NativeSessionError.unsupportedMutation }
            askResult = d; askEffects = d.effects; ownedEvents = d.effects.events
            actual = d.snapshot.actualIntervals; life = d.snapshot.lifecycleIntervals
            let beforeIDs = Set(before.actualIntervals.map(\.executionID))
            fresh = actual.filter { !beforeIDs.contains($0.executionID) }
            closed = actual.filter { a in before.actualIntervals.contains(where: { $0.executionID == a.executionID && $0 != a }) }
            retired = d.points; owners = d.revisionOwners; children = d.children
        }
        if context.effectiveProtection != nil || (origin.protectedEnrollment != nil && prior == nil) {
            if prior == nil {
                protectedEffects = M3NativeProtectedRest.initial(origin: origin,
                    snapshot: changing(before, actual: actual, lifecycle: life, revision: c.expectedRevision + owners.count))
            } else if c.operation == .lifecycle || c.operation == .cleanExit || c.operation == .beginOrRecover {
                let after = changing(before, actual: actual, lifecycle: life, revision: c.expectedRevision + owners.count)
                let d = try M3NativeProtectedRest.structural(command: c, origin: origin, before: before, after: after,
                    prior: prior!, context: context, points: retired, lifecycleChild: lifecycleChild,
                    lifecycleReceipt: children.first(where: { $0.operationID == lifecycleChild?.operationID }))
                protectedResult = d; protectedEffects = d.effects; ownedEvents = d.effects.events
                askEffects = d.ask; automaticEffects = d.automatic
                owners = d.owners; children = d.batch.children
            } else if protectedEffects == nil {
                guard let state = context.protection, !state.waiting, let request = c.frontmostRequest, request.facts.isEmpty,
                      request.registration == state.source?.registration, request.epoch == state.source?.epoch else {
                    throw M3NativeSessionError.invalidAuthority
                }
                if state.source?.latch != nil && fresh.contains(where: { $0.kind == .rest }) {
                    throw M3NativeSessionError.unsupportedMutation
                }
                protectedEffects = .init(state: state, events: [])
            }
        }
        if let prior, context.effectiveProtection == nil, !c.isAuthoredSettings, let cleanup = try M3NativeAskEpisode.cleanup(command: c, prior: prior,
            snapshot: changing(before, actual: actual, lifecycle: life, revision: c.expectedRevision + owners.count)) {
            guard origin.domain == "isolated", prior.askProfile == M3NativeAskEpisode.profile || context.globalPolicy != nil else { throw M3NativeSessionError.invalidAuthority }
            let event = M3ActionEvent(eventID: cleanup.eventID, idempotencyKey: cleanup.eventID,
                occurredAt: cleanup.boundary, kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(cleanup.replacement))
            ownedEvents.append(event); owners.append(cleanup.operationID)
            children.append(.init(operationID: cleanup.operationID, requestData: try M3NativeWire.encode(cleanup),
                resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: cleanup.sessionRevision, eventID: cleanup.eventID))))
            askEffects = .init(profile: M3NativeAskEpisode.profile, events: ownedEvents, cleanup: cleanup)
        }
        if context.globalPolicy != nil, !c.isGlobalEpisode, !c.isExecutionPolicy {
            globalEffects = .init(profile: M3NativeGlobalEffects.profile, events: ownedEvents,
                openings: try openingFacts(.init(newActuals: [], closedActuals: [], retiredPoints: [], newLifecycle: [], children: [], revisionOwners: [], askEpisode: askEffects, automatic: automaticEffects, protectedRest: protectedEffects)),
                cleanup: protectedResult?.cleanup ?? askEffects?.cleanup, lightConfirmation: askEffects?.lightConfirmation, pendingCloses: protectedResult?.globalPendingCloses)
            askEffects = nil; automaticEffects = nil
        }
        let finalRevision = c.expectedRevision + owners.count
        let active = actual.first { $0.endedAt == nil }?.executionID
        var changed = changing(before, actual: actual, lifecycle: life, revision: finalRevision, active: active,
            events: before.actionEvents + ownedEvents, configuration: configuration)
        changed = try latching(changed, at: now, bound: Set(fresh.compactMap(\.plannedOccurrenceID)))
        if lifecycleEffects == nil, let state = prior?.lifecycleState {
            lifecycleEffects = .init(state: state, updatedLifecycle: [], retiredLifecyclePoints: [])
        }
        let effects = M3NativeSessionEffects(newActuals: fresh, closedActuals: closed, retiredPoints: retired,
            newLifecycle: newLife, children: children, revisionOwners: owners, lifecycle: lifecycleEffects, askEpisode: askEffects, automatic: automaticEffects, protectedRest: protectedEffects, protectedSettings: settingsEffects, executionPolicy: policyEffects, globalEpisode: globalEffects)
        let result = M3NativeSessionReceipt(format: M3NativeWire.resultFormat, version: 1, operationID: c.operationID,
            commitID: c.frameID, sessionID: session, revision: finalRevision, activeExecutionID: active, effects: effects)
        let commit = M3NativeSessionCommit(version: 1, ordinal: (prior?.ordinal ?? -1) + 1, lineageID: origin.lineageID,
            command: c, marker: .init(sessionID: session, state: markerState, changedAt: now),
            checkpoint: .init(id: M3NativeWire.id(c.operationID, "checkpoint"), sessionID: session, storeRevision: finalRevision,
                at: now, openExecutionID: active, openKind: actual.first(where: { $0.endedAt == nil })?.kind,
                historicalDays: origin.coverage.historicalDays), requestDigest: try M3NativeWire.digest(c),
            resultDigest: try M3NativeWire.digest(result), planDigest: try planDigest(changed, keepingLocks: true), lifecycleState: lifecycleEffects?.state,
            askProfile: context.globalPolicy == nil && !c.isExecutionPolicy ? askEffects?.profile ?? prior?.askProfile : prior?.askProfile,
            automaticProfile: context.globalPolicy == nil && !c.isExecutionPolicy ? automaticEffects?.profile ?? prior?.automaticProfile : prior?.automaticProfile,
            globalPolicy: policyEffects?.child.state ?? context.globalPolicy)
        var events = changed.actionEvents
        if prior == nil { events.append(.init(eventID: origin.eventID, idempotencyKey: origin.eventID,
            occurredAt: origin.coverage.startsAt, kind: M3NativeWire.originKind, payload: try M3NativeWire.encode(origin))) }
        events.append(.init(eventID: c.frameID, idempotencyKey: c.frameID, occurredAt: now,
            kind: M3NativeWire.commitKind, payload: try M3NativeWire.encode(commit)))
        let rootReceipt = M3ActionReceipt(operationID: c.operationID, requestData: try M3NativeWire.encode(c), resultData: try M3NativeWire.encode(result))
        changed = changing(changed, events: events, receipts: before.actionReceipts + children + [rootReceipt])
        return .init(origin: origin, before: before, prior: prior, receipt: result, commit: commit, snapshot: changed, actualChild: childActual, boundaryChild: childBoundary,
            lifecycleChild: lifecycleChild, askResult: askResult, automaticResult: automaticResult, protectedResult: protectedResult, globalResult: globalResult)
    }

    private static func validProcess(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let pid = Int32(parts[0]), pid > 0,
              let seconds = UInt64(parts[1]), seconds > 0,
              let micros = UInt64(parts[2]), micros < 1_000_000 else { return false }
        return true
    }
    static func openingOwner(_ id: UUID, in s: M3DataSnapshot) -> UUID? {
        for receipt in s.actionReceipts where M3NativeWire.isRoot(receipt.requestData) {
            guard let result = try? M3NativeWire.decode(M3NativeSessionReceipt.self, receipt.resultData),
                  result.effects.newActuals.contains(where: { $0.executionID == id }) else { continue }
            for child in result.effects.children {
                if let t = try? JSONDecoder().decode(M3ActualTransition.self, from: child.requestData), t.start?.executionID == id { return t.operationID }
                if let a = try? JSONDecoder().decode(M3AskFirstTransitionCommand.self, from: child.requestData), a.openingActual?.executionID == id { return a.operationID }
            }
            return receipt.operationID
        }
        return nil
    }
    /// The exact end of the block in progress, when that end is the only
    /// transition the run owes: the open actual executes a planned block (or a
    /// Rest extension) and no Ask waits or continues. A clean exit observed at
    /// or after it closes the block there.
    static func cleanExitBoundary(_ snapshot: M3DataSnapshot, prior: M3NativeSessionCommit,
                                  context: ReplayContext) throws -> Date? {
        guard context.globalPolicy != nil,
              let end = try M3NativeTemporalFrontier.boundary(snapshot, prior: prior, context: context),
              end >= prior.checkpoint.at,
              try M3NativeAskEpisode.pending(snapshot)?.status != .awaitingDecision,
              try M3NativeAskEpisode.skippedContinuation(snapshot) == nil,
              let actual = M3NativeAskEpisode.current(snapshot), let workday = actual.workdaySnapshot,
              end > actual.startedAt, end <= workday.endsAt else { return nil }
        if let ext = context.active(snapshot) { return ext.effectiveEndAt == end ? end : nil }
        guard let id = actual.plannedOccurrenceID,
              let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == id }),
              (occurrence.kind == .focus ? M3ActualKind.focus : .rest) == actual.kind,
              min(occurrence.endsAt, workday.endsAt) == end else { return nil }
        return end
    }
    static func closing(_ a: M3ActualInterval, at: Date) -> M3ActualInterval {
        .init(executionID: a.executionID, kind: a.kind, startedAt: a.startedAt, endedAt: at,
            plannedOccurrenceID: a.plannedOccurrenceID, provenanceKind: a.provenanceKind, provenancePayload: a.provenancePayload,
            reasonCode: a.reasonCode, evidencePayload: a.evidencePayload, workdaySnapshot: a.workdaySnapshot)
    }
    static func changing(_ s: M3DataSnapshot, actual: [M3ActualInterval]? = nil, lifecycle: [M3LifecycleInterval]? = nil,
                         revision: Int? = nil, active: UUID? = nil, plans: [M3PlanDocument]? = nil,
                         events: [M3ActionEvent]? = nil, receipts: [M3ActionReceipt]? = nil, configuration: Data? = nil) -> M3DataSnapshot {
        let r = s.runtime!
        let rows = actual ?? s.actualIntervals
        return .init(plannedOccurrences: s.plannedOccurrences, actualIntervals: rows,
            runtime: .init(deviceID: r.deviceID, configuration: configuration ?? r.configuration, session: nil, onboarding: nil,
                activeExecutionID: rows.first(where: { $0.endedAt == nil })?.executionID, sessionRevision: revision ?? r.sessionRevision),
            quarantine: s.quarantine, planDocuments: plans ?? s.planDocuments, reminderDocuments: s.reminderDocuments,
            actionReceipts: receipts ?? s.actionReceipts, lifecycleIntervals: lifecycle ?? s.lifecycleIntervals,
            actionEvents: events ?? s.actionEvents, deviceIdentities: s.deviceIdentities, retentionState: s.retentionState, planProposals: s.planProposals)
    }
    private static func latching(_ s: M3DataSnapshot, at: Date, bound: Set<UUID>) throws -> M3DataSnapshot {
        let documents = try plans(s, keepingLocks: true).map { p -> M3PlanDocument in
            let elapsed = Set(s.plannedOccurrences.filter { $0.startsAt <= at }.map(\.occurrenceID))
            let allBound = Set(s.actualIntervals.compactMap(\.plannedOccurrenceID)).union(bound)
            let locks = Set(p.immutableBlockIDs).union(elapsed.union(allBound).intersection(p.blocks.map(\.id)))
            let p = SelectedDayPlan(date: p.date, revision: p.revision, blocks: p.blocks, tombstonedBlockIDs: p.tombstonedBlockIDs,
                immutableBlockIDs: locks.sorted { $0.uuidString < $1.uuidString }, resolutionEvidence: p.resolutionEvidence)
            return .init(dateKey: p.date.storageKey, payload: try M3NativeWire.encode(p))
        }
        return changing(s, plans: documents)
    }
    private static func transition(_ intent: M3NativeActualIntent, command c: M3NativeSessionCommand,
                                   snapshot s: M3DataSnapshot, coverage: M3NativeCoverage) throws -> M3ActualTransition {
        let open = s.actualIntervals.first { $0.endedAt == nil }
        let now = c.reading.wallTime
        let w: M3WorkdaySnapshot
        let kind: M3ActualKind?, request: M3RuntimeRequestKind
        switch intent {
        case .manualFocus: kind = .focus; request = .manualSwitch
        case .manualRest: kind = .rest; request = .manualSwitch
        case .endTemporary:
            guard let open, [.focus, .rest].contains(open.kind), open.plannedOccurrenceID == nil else { throw M3NativeSessionError.unsupportedMutation }
            kind = .idle; request = .endTemporary
        case .leaveTracking: kind = nil; request = .leaveTracking
        }
        if intent == .leaveTracking {
            guard let old = open?.workdaySnapshot, old.endsAt == now else { throw M3NativeSessionError.unsupportedMutation }; w = old
        } else {
            guard let current = coverage.workday(at: now) else { throw M3NativeSessionError.missingCoverage }; w = current
        }
        let context = M3RuntimeTransitionContext(requestKind: request, targetKind: kind, plannedOccurrenceID: nil,
            expectedPredecessor: open.map { .execution($0.executionID) } ?? .noOpenActual, deviceID: c.deviceID,
            configurationToken: s.runtime!.configuration.base64EncodedString(), dateKey: w.localDayKey,
            coverageStartAt: w.startsAt, coverageEndAt: w.endsAt, coverageRuleID: w.ruleID, coverageRuleRevision: w.ruleRevision,
            coverageLocalDayKey: w.localDayKey, coverageTimeZoneIdentifier: w.timeZoneIdentifier,
            coverageUTCOffsetAtStart: TimeZone(identifier: w.timeZoneIdentifier)!.secondsFromGMT(for: w.startsAt), boundOccurrence: nil)
        return .init(operationID: M3NativeWire.id(c.operationID, "actual"), at: now,
            start: kind.map { .init(executionID: c.executionID, kind: $0, plannedOccurrenceID: nil) }, runtimeContext: context)
    }
    private static func validateTransition(_ t: M3ActualTransition, snapshot s: M3DataSnapshot, coverage: M3NativeCoverage) throws {
        guard let ctx = t.runtimeContext, ctx.deviceID == s.runtime?.deviceID,
              ctx.configurationToken == s.runtime?.configuration.base64EncodedString(),
              ctx.expectedPredecessor == (s.actualIntervals.first(where: { $0.endedAt == nil }).map { .execution($0.executionID) } ?? .noOpenActual),
              let w = coverage.days.compactMap(\.workday).first(where: { $0.localDayKey == ctx.dateKey }),
              w.ruleID == ctx.coverageRuleID, w.ruleRevision == ctx.coverageRuleRevision,
              w.startsAt == ctx.coverageStartAt, w.endsAt == ctx.coverageEndAt,
              w.localDayKey == ctx.coverageLocalDayKey, w.timeZoneIdentifier == ctx.coverageTimeZoneIdentifier,
              ctx.coverageUTCOffsetAtStart == TimeZone(identifier: w.timeZoneIdentifier)!.secondsFromGMT(for: w.startsAt),
              ctx.boundOccurrenceIsEligible(at: t.at),
              (ctx.requestKind == .leaveTracking ? t.at == w.endsAt : (t.at >= w.startsAt && t.at < w.endsAt)) else {
            throw M3NativeSessionError.invalidAuthority
        }
        try ctx.validateShape(for: t)
        if let occurrence = ctx.boundOccurrence {
            guard s.plannedOccurrences.contains(occurrence) else { throw M3NativeSessionError.invalidAuthority }
        }
        guard t.start.map({ [.focus, .rest, .idle].contains($0.kind) }) ?? true else { throw M3NativeSessionError.unsupportedMutation }
    }
}

/// Journal payloads decoded from exact bytes. A replay re-derives every
/// commit, and for each one decodes the same commit, configuration and plan
/// documents again with the strict decoder, which inspects the whole payload
/// each time: past a day of blocks that kept the main thread for seconds
/// after an Ask First click. A strict decode is a pure function of the bytes
/// and these are value types, so identical bytes reuse the decoded value.
/// Any other byte decodes in full, and a failed decode is never remembered.
final class M3ExactDecodeMemo<Value: Codable & Sendable>: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var values: [Data: Value] = [:]
    private var order: [Data] = []

    init(capacity: Int) { self.capacity = capacity }

    #if DEBUG
    private var misses = 0
    var countForTesting: Int { lock.withLock { values.count } }
    /// Strict decodes actually run (hits excluded), for tests only.
    var decodesForTesting: Int { lock.withLock { misses } }
    #endif

    func decode(_ payload: Data) throws -> Value {
        if let hit = lock.withLock({ values[payload] }) { return hit }
        #if DEBUG
        lock.withLock { misses += 1 }
        #endif
        let value = try M3NativeWire.decode(Value.self, payload)
        lock.withLock {
            guard values.updateValue(value, forKey: payload) == nil else { return }
            order.append(payload)
            if order.count > capacity {
                let evicted = order.count - capacity
                for key in order.prefix(evicted) { values[key] = nil }
                order.removeFirst(evicted)
            }
        }
        return value
    }
}

enum ReplayDecodes {
    /// Every replay reads the plan of every date the run's store holds, in
    /// date order. Eviction is first-in first-out, so a capacity below that
    /// count would miss on every read; this one is far above years of daily
    /// plans (a few KB each).
    static let planCapacity = 1024
    static let plans = M3ExactDecodeMemo<SelectedDayPlan>(capacity: planCapacity)
    /// Each block's own start policy saves a new configuration revision, so
    /// one day can hold dozens; the same first-in first-out reasoning applies.
    static let configurations = M3ExactDecodeMemo<GentleLoopConfiguration>(capacity: 128)
    /// Comfortably more commits than one day's journal holds.
    static let commits = M3ExactDecodeMemo<M3NativeSessionCommit>(capacity: 2048)
}

/// A small, process-local record of journals that already passed a full
/// replay. The witness is the snapshot's encoding under the same sorted-key
/// JSON encoder the audit uses for its digests: strings keep their exact
/// scalars (no canonical-equivalence folding, unlike String ==), and data,
/// dates and numbers keep their encoded values. The database version is part
/// of the key. Cheap counts only skip entries that cannot match, so a lookup
/// that has no candidate never encodes. Results are values whose replay
/// context copies its storage before any mutation, so sharing one is safe.
private final class AcceptedAuditMemo: @unchecked Sendable {
    static let shared = AcceptedAuditMemo()
    struct Shape: Equatable {
        let revision: Int?, events: Int, receipts: Int, actuals: Int, lifecycle: Int, occurrences: Int, plans: Int
        init(_ s: M3DataSnapshot) {
            revision = s.runtime?.sessionRevision; events = s.actionEvents.count
            receipts = s.actionReceipts.count; actuals = s.actualIntervals.count; lifecycle = s.lifecycleIntervals.count
            occurrences = s.plannedOccurrences.count; plans = s.planDocuments.count
        }
    }
    struct Key {
        let shape: Shape, database: String, representation: Data
        init?(_ snapshot: M3DataSnapshot, database: String, shape: Shape? = nil) {
            guard let representation = Self.representation(snapshot) else { return nil }
            self.shape = shape ?? Shape(snapshot); self.database = database; self.representation = representation
        }
        /// The journal's bulk is its payload bytes (events, receipts, plan
        /// and reminder documents), which JSON would base64-encode on every
        /// lookup. They are taken out of the encoded snapshot and appended
        /// raw instead, each with a presence flag and its length, in a fixed
        /// order. Equal representations still mean equal encodings: every
        /// other field is encoded exactly as before, and the payloads are the
        /// same bytes.
        static func representation(_ snapshot: M3DataSnapshot) -> Data? {
            var blobs = Data()
            func take(_ payload: Data?) -> Data? {
                guard let payload else { blobs.append(0); return nil }
                blobs.append(1)
                withUnsafeBytes(of: UInt64(payload.count).littleEndian) { blobs.append(contentsOf: $0) }
                blobs.append(payload)
                return Data()
            }
            let skeleton = M3DataSnapshot(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
                runtime: snapshot.runtime, quarantine: snapshot.quarantine,
                planDocuments: snapshot.planDocuments.map { .init(dateKey: $0.dateKey, payload: take($0.payload)!) },
                reminderDocuments: snapshot.reminderDocuments.map { .init(dateKey: $0.dateKey, payload: take($0.payload)!) },
                actionReceipts: snapshot.actionReceipts.map {
                    .init(operationID: $0.operationID, requestData: take($0.requestData)!, resultData: take($0.resultData)!)
                },
                lifecycleIntervals: snapshot.lifecycleIntervals,
                actionEvents: snapshot.actionEvents.map {
                    .init(eventID: $0.eventID, idempotencyKey: $0.idempotencyKey, occurredAt: $0.occurredAt, kind: $0.kind, payload: take($0.payload))
                },
                deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState, planProposals: snapshot.planProposals)
            guard let encoded = try? M3NativeWire.encode(skeleton) else { return nil }
            var value = Data(capacity: 8 + encoded.count + blobs.count)
            withUnsafeBytes(of: UInt64(encoded.count).littleEndian) { value.append(contentsOf: $0) }
            value.append(encoded)
            value.append(blobs)
            return value
        }
    }
    private struct Entry { let key: Key; let audit: M3NativeReceiptAuthority }
    private static let capacity = 8
    private let lock = NSLock()
    private var entries: [Entry] = []

    /// `key` is filled when a candidate made encoding necessary, for reuse by `remember`.
    func accepted(for snapshot: M3DataSnapshot, database: String, key: inout Key?) -> M3NativeReceiptAuthority? {
        let shape = Shape(snapshot)
        let candidates = lock.withLock { entries.contains { $0.key.shape == shape && $0.key.database == database } }
        guard candidates, let probe = Key(snapshot, database: database, shape: shape) else { return nil }
        key = probe
        return lock.withLock {
            guard let index = entries.lastIndex(where: {
                $0.key.shape == shape && $0.key.database == database && $0.key.representation == probe.representation
            }) else { return nil }
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.audit
        }
    }

    func remember(_ audit: M3NativeReceiptAuthority, key: Key) {
        lock.withLock {
            entries.removeAll { $0.key.database == key.database && $0.key.shape == key.shape && $0.key.representation == key.representation }
            entries.append(.init(key: key, audit: audit))
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        }
    }
}
