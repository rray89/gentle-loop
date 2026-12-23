import Foundation
import GentleLoopCore

/// An authored list operation. It grants no policy, UI or process authority.
enum M3NativeProtectedSettingsMutation: Codable, Equatable, Sendable {
    case add(ProtectedApplicationSelection)
    case remove(String)
}
struct M3NativeProtectedSettingsChange: Codable, Equatable, Sendable {
    let mutation: M3NativeProtectedSettingsMutation
    let expectedConfigurationRevision: Int
    let expectedConfigurationDigest: String
    let expectedSettingsGeneration: UUID?
    var baselineConfiguration: Data? = nil
}
struct M3NativeProtectedSettingsVersion: Equatable, Sendable {
    let configurationRevision: Int
    let configurationDigest: String
    let settingsGeneration: UUID?
}
enum M3NativeProtectedSettingsResult {
    case unchanged(M3NativeProtectedSettingsVersion)
    case changed(M3NativeSessionOwner.Publication)
}
struct M3NativeProtectedSettingsHandover: Codable, Equatable, Sendable {
    let registration: M3NativeFrontmostRegistration
    let baseline: M3NativeFrontmostFact
    static func registration(operationID: UUID, root: M3NativeRootIdentity, scope: String,
                             process: String, session: UUID, clockScope: UUID, digest: String) -> M3NativeFrontmostRegistration {
        .init(id: M3NativeWire.id(operationID, "protected-settings-registration"),
            incarnation: M3NativeWire.id(operationID, "protected-settings-incarnation"), root: root,
            executorScope: scope, process: process, sessionID: session, clockScopeID: clockScope,
            selectedDigest: digest, provenance: "isolated-debug-frontmost")
    }
    var request: M3NativeFrontmostRequest { .init(registration: registration, epoch: 2, facts: [baseline]) }
}
struct M3NativeProtectedSettingsChild: Codable, Equatable, Sendable {
    static let eventKind = "m3.native-protected-rest.settings.v1"
    let format: String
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
    let handover: M3NativeProtectedSettingsHandover
    var sessionRevision: Int { expectedSessionRevision + 1 }
}
struct M3NativeProtectedSettingsEffects: Codable, Equatable, Sendable {
    let child: M3NativeProtectedSettingsChild
}

/// This immutable value is derived by ordered replay. It is never an issuer,
/// and never substitutes a new enrollment for the original admission bytes.
struct M3NativeEffectiveProtectedAuthority: Equatable, Sendable, M3NativeProtectedSelectionAuthority {
    let root: M3NativeRootIdentity
    let lineageID: UUID
    let deviceID: UUID
    let executorScope: String
    let coverage: M3NativeCoverage
    let mode: M3NativeProtectedMode
    var profile: String { mode.profile }
    let configurationRevision: Int
    let configurationDigest: String
    let selectedIDs: [String]
    let selectedDigest: String
    let settingsGeneration: UUID?
    init(origin: M3NativeSessionOrigin, configuration: Data, mode: M3NativeProtectedMode, generation: UUID?) throws {
        let c = try M3NativeWire.decode(GentleLoopConfiguration.self, configuration)
        try c.validate()
        root = origin.root; lineageID = origin.lineageID; deviceID = origin.deviceID
        executorScope = origin.executorScope; coverage = origin.coverage; self.mode = mode
        configurationRevision = c.revision; configurationDigest = M3NativeWire.digest(configuration)
        selectedIDs = c.protectedApplications.map(\.id).sorted()
        selectedDigest = try M3NativeWire.digest(selectedIDs); settingsGeneration = generation
    }
}

enum M3NativeProtectedSettings {
    static func successor(_ change: M3NativeProtectedSettingsChange, configuration bytes: Data,
                          generation: UUID?) throws -> Data? {
        let c: GentleLoopConfiguration
        do { c = try M3NativeWire.decode(GentleLoopConfiguration.self, bytes); try c.validate() }
        catch { throw M3NativeSessionError.unsupportedInput }
        guard change.expectedConfigurationRevision == c.revision,
              change.expectedConfigurationDigest == M3NativeWire.digest(bytes),
              change.expectedSettingsGeneration == generation else { throw M3NativeSessionError.expiredCommand }
        // Decoding schema 1/2 normalizes it. A mutation requires the complete
        // canonical schema 3 bytes, including all values outside this list.
        guard bytes == (try M3NativeWire.encode(c)), c.schemaVersion == 3, c.revision < Int.max else {
            throw M3NativeSessionError.unsupportedInput
        }
        let selections: [ProtectedApplicationSelection]
        switch change.mutation {
        case let .add(selection): selections = try ProtectedApplicationSelectionEditor.adding(selection, to: c.protectedApplications)
        case let .remove(identity):
            guard ProtectedApplicationSelection.isValidBundleIdentifier(identity),
                  identity == ProtectedApplicationSelection.canonicalIdentity(identity),
                  !ProtectedApplicationSelection.isGentleLoop(identity) else {
                throw ProtectedApplicationSelectionError.invalidApplication
            }
            selections = ProtectedApplicationSelectionEditor.removing(bundleIdentifier: identity, from: c.protectedApplications)
            if selections == c.protectedApplications { return nil }
        }
        let next = GentleLoopConfiguration(revision: c.revision + 1, workdayRules: c.workdayRules,
            routineCadence: c.routineCadence, scheduleRules: c.scheduleRules,
            interruptionProtection: c.interruptionProtection, breakExperience: c.breakExperience,
            protectedApplications: selections, workdayCalendar: c.workdayCalendar,
            appearance: c.appearance, iconPalette: c.iconPalette, executionPolicy: c.executionPolicy)
        try next.validate(); return try M3NativeWire.encode(next)
    }
    static func mode(_ origin: M3NativeSessionOrigin, prior: M3NativeSessionCommit) throws -> M3NativeProtectedMode {
        if let global = prior.globalPolicy {
            guard origin.domain == "isolated", prior.lifecycleState != nil else { throw M3NativeSessionError.invalidAuthority }
            return global.mode == .automatic ? .automatic : .ask
        }
        guard origin.domain == "isolated", prior.lifecycleState != nil,
              (prior.askProfile == M3NativeAskEpisode.profile && prior.automaticProfile == nil)
                || (prior.automaticProfile == M3NativeAutomaticEpisode.profile && prior.askProfile == nil) else {
            throw M3NativeSessionError.invalidAuthority
        }
        let mode: M3NativeProtectedMode = prior.askProfile == nil ? .automatic : .ask
        guard origin.protectedEnrollment == nil || origin.protectedEnrollment?.mode == mode else { throw M3NativeSessionError.invalidAuthority }
        return mode
    }
}

final class M3NativeSettingsOwnerEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    func revoke() { lock.withLock { generation &+= 1 } }
    func sample() -> UInt64 { lock.withLock { generation } }
}

/// Distinct sealed DEBUG authority, retained by one execution owner. Decoded
/// changes, children and effects cannot construct this capability.
final class M3NativeProtectedSettingsAdmission: @unchecked Sendable {
    private let repository: CoreDataM3DataRepository
    private let binding: M3NativeExecutorBinding
    private let origin: M3NativeSessionOrigin
    private let mode: M3NativeProtectedMode
    private let sessionID: UUID
    private let lifecycleSource: M3NativeLifecycleSource
    private let ownerEpoch: M3NativeSettingsOwnerEpoch
    private let lock = NSLock()
    private var frozen: (UUID, UInt64)?
    private init(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                 origin: M3NativeSessionOrigin, mode: M3NativeProtectedMode, sessionID: UUID,
                 lifecycleSource: M3NativeLifecycleSource, ownerEpoch: M3NativeSettingsOwnerEpoch) {
        self.repository = repository; self.binding = binding; self.origin = origin; self.mode = mode
        self.sessionID = sessionID; self.lifecycleSource = lifecycleSource; self.ownerEpoch = ownerEpoch
    }
    #if DEBUG
    static func makeForTesting(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                               audit: M3NativeReceiptAuthority, lifecycleSource: M3NativeLifecycleSource, ownerEpoch: M3NativeSettingsOwnerEpoch) throws -> M3NativeProtectedSettingsAdmission {
        try binding.require(repository)
        guard binding.domain == "isolated", audit.origin.root == binding.root,
              audit.origin.executorScope == binding.executorScope,
              audit.latest.command.process == binding.process,
              audit.latest.lifecycleState?.registration == lifecycleSource.registration,
              audit.latest.marker.state == .running else { throw M3NativeSessionError.invalidAuthority }
        let mode = try M3NativeProtectedSettings.mode(audit.origin, prior: audit.latest)
        return .init(repository: repository, binding: binding, origin: audit.origin, mode: mode,
            sessionID: audit.latest.marker.sessionID, lifecycleSource: lifecycleSource, ownerEpoch: ownerEpoch)
    }
    #endif
    func freeze(operationID: UUID) throws {
        try lock.withLock {
            guard frozen == nil else { throw M3NativeSessionError.expiredCommand }
            frozen = (operationID, ownerEpoch.sample())
        }
    }
    func acknowledge(operationID: UUID) { lock.withLock { if frozen?.0 == operationID { frozen = nil } } }
    func require(command: M3NativeSessionCommand, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding, audit: M3NativeReceiptAuthority) throws {
        try self.binding.require(repository)
        guard lock.withLock({ frozen?.0 == command.operationID && frozen?.1 == ownerEpoch.sample() }) else { throw M3NativeSessionError.invalidAuthority }
        guard self.repository === repository, self.binding === binding, binding.domain == "isolated",
              audit.origin == origin, command.process == binding.process,
              command.root == origin.root, command.executorScope == origin.executorScope,
              audit.latest.marker.sessionID == sessionID,
              command.lifecycleRequest?.registration == lifecycleSource.registration,
              command.reading.wallTime < origin.coverage.endsAt,
              try (audit.latest.globalPolicy != nil || mode == M3NativeProtectedSettings.mode(origin, prior: audit.latest)),
              command.isProtectedSettings else { throw M3NativeSessionError.invalidAuthority }
    }
}
