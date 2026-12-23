import Foundation
import GentleLoopCore

struct M3NativeExecutionPolicyChange: Codable, Equatable, Sendable {
    let mode: SelectedDayPlanStartPolicy
    let expectedConfigurationRevision: Int
    let expectedConfigurationDigest: String
    let expectedPolicyGeneration: UUID?
    let expectedSettingsGeneration: UUID?
    var baselineConfiguration: Data? = nil
}
struct M3NativeGlobalPolicyState: Codable, Equatable, Sendable {
    let version: Int
    let mode: SelectedDayPlanStartPolicy
    let generation: UUID
    let provenance: String
    static let authoredProvenance = "isolated-engineering-policy-intent"
    init(mode: SelectedDayPlanStartPolicy, generation: UUID) {
        version = 1; self.mode = mode; self.generation = generation; provenance = Self.authoredProvenance
    }
}
struct M3NativeExecutionPolicyVersion: Equatable, Sendable {
    let configurationRevision: Int
    let configurationDigest: String
    let policyGeneration: UUID?
    let settingsGeneration: UUID?
    let savedPolicy: GentleLoopExecutionPolicy?
}
enum M3NativeExecutionPolicyResult {
    case unchanged(M3NativeExecutionPolicyVersion)
    case changed(M3NativeSessionOwner.Publication)
}
struct M3NativeExecutionPolicyChild: Codable, Equatable, Sendable {
    static let eventKind = "m3.native-session.execution-policy.v1"
    let format: String
    let version: Int
    let operationID: UUID
    let parentOperationID: UUID
    let frameID: UUID
    let eventID: UUID
    let expectedSessionRevision: Int
    let expectedConfigurationRevision: Int
    let beforeConfiguration: Data
    let afterConfiguration: Data
    let beforeDigest: String
    let afterDigest: String
    let reading: ClockReading
    let state: M3NativeGlobalPolicyState
    var sessionRevision: Int { expectedSessionRevision + 1 }
}
struct M3NativeExecutionPolicyEffects: Codable, Equatable, Sendable { let child: M3NativeExecutionPolicyChild }
enum M3NativeGlobalOperation: Codable, Equatable, Sendable {
    case reconcile
    case action(M3NativePendingAction)
    case restAction(M3NativeAskRestAction)
    case manual(M3NativeActualIntent)
    case restNow(M3NativeProtectedToken)
    case headsUp(M3NativeReminderToken)
    case deliveryResult(M3NativeDeliveryResult)
}
struct M3NativeGlobalEffects: Codable, Equatable, Sendable {
    static let profile = "isolated-authored-global-policy-v1"
    let profile: String
    let events: [M3ActionEvent]
    let openings: [M3NativeValidatedOpening]
    var cleanup: M3NativePendingCleanup? = nil
    var lightConfirmation: M3NativeLightConfirmation? = nil
    var pendingCloses: [M3NativeGlobalPendingClose]? = nil
    var recoveryRestExecutionID: UUID? = nil
}

/// Shared pure selection. An audited Ask episode is a decision provenance,
/// never a product per-block override. Old private paths retain their old gates.
enum M3NativeDecisionPolicy {
    static func requireOccurrence(_ occurrence: M3PlannedOccurrence, in snapshot: M3DataSnapshot) throws {
        guard snapshot.plannedOccurrences.contains(occurrence),
              let plan = try M3NativeReceiptAuthority.plans(snapshot, keepingLocks: true).first(where: { $0.date.storageKey == occurrence.dateKey }),
              plan.revision == occurrence.planRevision,
              plan.blocks.contains(where: { $0.id == occurrence.occurrenceID }) else { throw M3NativeSessionError.invalidAuthority }
    }
    static func requireAsk(_ occurrence: M3PlannedOccurrence, in snapshot: M3DataSnapshot,
                           context: M3NativeReceiptAuthority.ReplayContext) throws {
        if context.globalPolicy != nil { try requireOccurrence(occurrence, in: snapshot) }
        else { try M3NativeAskEpisode.requireAsk(occurrence, in: snapshot) }
    }
    static func requireAutomatic(_ occurrence: M3PlannedOccurrence, in snapshot: M3DataSnapshot,
                                 context: M3NativeReceiptAuthority.ReplayContext) throws {
        if context.globalPolicy != nil { try requireOccurrence(occurrence, in: snapshot) }
        else { try M3NativeAutomaticEpisode.requireAutomatic(occurrence, in: snapshot) }
    }
    static func mode(in snapshot: M3DataSnapshot, context: M3NativeReceiptAuthority.ReplayContext,
                     legacy: M3NativeProtectedMode) throws -> M3NativeProtectedMode {
        guard let policy = context.globalPolicy else { return legacy }
        if let pending = try M3NativeAskEpisode.pending(snapshot), pending.status == .awaitingDecision {
            try context.requireAskEpisode(pending)
            return .ask
        }
        if let pending = try M3NativeAskEpisode.pending(snapshot), try M3NativeAskEpisode.skippedContinuation(snapshot) != nil {
            try context.requireAskEpisode(pending); return .ask
        }
        return policy.mode == .automatic ? .automatic : .ask
    }
    static func decision(from actual: M3ActualKind?, to occurrence: M3PlannedOccurrence,
                         context: M3NativeReceiptAuthority.ReplayContext) -> M3AskFirstDecision {
        if context.globalPolicy?.mode == .automatic { return .autoStart }
        return M3AskFirstPolicy.decision(from: actual, to: occurrence.kind, topology: .asymmetric)
    }
}

enum M3NativeExecutionPolicy {
    static func successor(_ change: M3NativeExecutionPolicyChange, configuration bytes: Data,
                          context: M3NativeReceiptAuthority.ReplayContext) throws -> Data? {
        let old = try M3NativeWire.decode(GentleLoopConfiguration.self, bytes)
        try old.validate()
        guard bytes == (try M3NativeWire.encode(old)), old.schemaVersion == 3,
              old.revision == change.expectedConfigurationRevision,
              M3NativeWire.digest(bytes) == change.expectedConfigurationDigest,
              change.expectedPolicyGeneration == context.policyGeneration,
              change.expectedSettingsGeneration == context.settingsGeneration else { throw M3NativeSessionError.expiredCommand }
        let value = GentleLoopExecutionPolicy(mode: change.mode)
        if old.executionPolicy == value { return nil }
        guard old.revision < Int.max - 1 else { throw M3NativeSessionError.unsupportedInput }
        let next = GentleLoopConfiguration(revision: old.revision + 1, workdayRules: old.workdayRules,
            routineCadence: old.routineCadence, scheduleRules: old.scheduleRules,
            interruptionProtection: old.interruptionProtection, breakExperience: old.breakExperience,
            protectedApplications: old.protectedApplications, workdayCalendar: old.workdayCalendar,
            appearance: old.appearance, iconPalette: old.iconPalette, executionPolicy: value)
        try next.validate(); return try M3NativeWire.encode(next)
    }
}

/// Separate sealed administrative intent. Its only issuer is private DEBUG;
/// saved data and receipts cannot recreate this process/owner capability.
final class M3NativeExecutionPolicyAdmission: @unchecked Sendable {
    private let repository: CoreDataM3DataRepository
    private let binding: M3NativeExecutorBinding
    private let origin: M3NativeSessionOrigin
    private let sessionID: UUID
    private let lifecycleSource: M3NativeLifecycleSource
    private let ownerEpoch: M3NativeSettingsOwnerEpoch
    private let lock = NSLock()
    private var frozen: (M3NativeSessionCommand, UInt64)?
    private init(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                 audit: M3NativeReceiptAuthority, source: M3NativeLifecycleSource, epoch: M3NativeSettingsOwnerEpoch) {
        self.repository = repository; self.binding = binding; origin = audit.origin
        sessionID = audit.latest.marker.sessionID; lifecycleSource = source; ownerEpoch = epoch
    }
    static func make(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                     audit: M3NativeReceiptAuthority, source: M3NativeLifecycleSource,
                     epoch: M3NativeSettingsOwnerEpoch) throws -> M3NativeExecutionPolicyAdmission {
        try binding.require(repository)
        guard binding.domain == "isolated", audit.origin.root == binding.root,
              audit.origin.executorScope == binding.executorScope,
              audit.latest.command.process == binding.process,
              audit.latest.lifecycleState?.registration == source.registration,
              audit.latest.marker.state == .running else { throw M3NativeSessionError.invalidAuthority }
        return .init(repository: repository, binding: binding, audit: audit, source: source, epoch: epoch)
    }
    #if DEBUG
    static func makeForTesting(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                               audit: M3NativeReceiptAuthority, source: M3NativeLifecycleSource,
                               epoch: M3NativeSettingsOwnerEpoch) throws -> M3NativeExecutionPolicyAdmission {
        try make(repository: repository, binding: binding, audit: audit, source: source, epoch: epoch)
    }
    #endif
    func freeze(_ command: M3NativeSessionCommand) throws {
        try lock.withLock {
            guard frozen == nil, command.isExecutionPolicy else { throw M3NativeSessionError.expiredCommand }
            frozen = (command, ownerEpoch.sample())
        }
    }
    func acknowledge(_ operationID: UUID) { lock.withLock { if frozen?.0.operationID == operationID { frozen = nil } } }
    func require(command: M3NativeSessionCommand, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding, audit: M3NativeReceiptAuthority) throws {
        try self.binding.require(repository)
        guard lock.withLock({ frozen?.0 == command && frozen?.1 == ownerEpoch.sample() }),
              self.repository === repository, self.binding === binding, binding.domain == "isolated",
              audit.origin == origin, command.root == origin.root,
              command.process == binding.process, command.executorScope == origin.executorScope,
              audit.latest.marker.sessionID == sessionID,
              command.lifecycleRequest?.registration == lifecycleSource.registration,
              command.reading.wallTime < origin.coverage.endsAt, command.isExecutionPolicy else {
            throw M3NativeSessionError.invalidAuthority
        }
    }
}

/// The old Ask episode's D2 winner, without manufacturing an Ask decision for
/// the successor which is governed by global Auto. Only exact root derivation
/// can authorize this child; it has no standalone writer.
struct M3NativeGlobalPendingClose: Codable, Equatable, Sendable {
    let format: String
    let operationID: UUID
    let parentOperationID: UUID
    let eventID: UUID
    let outcomeEventID: UUID
    let expected: M3PendingPayload
    let replacement: M3PendingPayload
    let outcome: M3AskFirstOutcomeEvent
    let expectedSessionRevision: Int
    var sessionRevision: Int { expectedSessionRevision + 1 }
}
