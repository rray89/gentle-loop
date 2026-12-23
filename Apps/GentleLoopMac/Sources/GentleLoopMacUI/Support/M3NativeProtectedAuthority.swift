import Foundation
import GentleLoopCore

/// An engineering profile is recorded provenance, never a global preference.
enum M3NativeProtectedMode: String, Codable, Equatable, Sendable {
    case automatic, ask
    var profile: String { self == .automatic ? M3NativeAutomaticEpisode.profile : M3NativeAskEpisode.profile }
}
protocol M3NativeProtectedSelectionAuthority: Sendable {
    var selectedIDs: [String] { get }
    var selectedDigest: String { get }
}
struct M3NativeProtectedEnrollment: Codable, Equatable, Sendable, M3NativeProtectedSelectionAuthority {
    let version: Int
    let provenance: String
    let mode: M3NativeProtectedMode
    let profile: String
    let configurationDigest: String
    let selectedIDs: [String]
    let selectedDigest: String
    let root: M3NativeRootIdentity
    let originOperationID: UUID
    let lineageID: UUID
    let coverageEndsAt: Date
    let deviceID: UUID
    let executorScope: String
    func require(_ snapshot: M3DataSnapshot, root: M3NativeRootIdentity, scope: String) throws {
        guard let runtime = snapshot.runtime else { throw M3NativeSessionError.invalidAuthority }
        let configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        try configuration.validate()
        let ids = configuration.protectedApplications.map(\.id).sorted()
        guard version == 1, provenance == "isolated-debug-protected-rest", profile == mode.profile,
              self.root == root, executorScope == scope, deviceID == runtime.deviceID,
              lineageID == M3NativeWire.id(originOperationID, "lineage"), coverageEndsAt.timeIntervalSinceReferenceDate.isFinite,
              configurationDigest == M3NativeWire.digest(runtime.configuration), !ids.isEmpty,
              selectedIDs == ids, selectedDigest == (try M3NativeWire.digest(ids)) else {
            throw M3NativeSessionError.invalidAuthority
        }
    }
}

/// The only issuer is DEBUG, bound to the existing isolated executor lease.
final class M3NativeProtectedAdmission: @unchecked Sendable {
    let enrollment: M3NativeProtectedEnrollment
    private let repository: CoreDataM3DataRepository
    private let binding: M3NativeExecutorBinding
    private init(enrollment: M3NativeProtectedEnrollment, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding) {
        self.enrollment = enrollment; self.repository = repository; self.binding = binding
    }
    #if DEBUG
    static func makeForTesting(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                               mode: M3NativeProtectedMode, reading: ClockReading) throws -> M3NativeProtectedAdmission {
        try binding.require(repository)
        guard binding.domain == "isolated" else { throw M3NativeSessionError.invalidAuthority }
        let snapshot = try repository.loadSnapshot()
        guard let runtime = snapshot.runtime else { throw M3NativeSessionError.unsupportedInput }
        let configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        try configuration.validate()
        let ids = configuration.protectedApplications.map(\.id).sorted()
        guard !ids.isEmpty else { throw M3NativeSessionError.unsupportedInput }
        let originID = UUID(), coverage = try M3NativeCoverage.chronology(snapshot, at: reading.wallTime)
        let enrollment = M3NativeProtectedEnrollment(version: 1, provenance: "isolated-debug-protected-rest",
            mode: mode, profile: mode.profile, configurationDigest: M3NativeWire.digest(runtime.configuration),
            selectedIDs: ids, selectedDigest: try M3NativeWire.digest(ids), root: binding.root,
            originOperationID: originID, lineageID: M3NativeWire.id(originID, "lineage"), coverageEndsAt: coverage.endsAt,
            deviceID: runtime.deviceID, executorScope: binding.executorScope)
        return .init(enrollment: enrollment, repository: repository, binding: binding)
    }
    #endif
    func require(command: M3NativeSessionCommand, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding) throws {
        try self.binding.require(repository)
        guard self.repository === repository, self.binding === binding, binding.domain == "isolated",
              command.protectedEnrollment == enrollment, command.root == enrollment.root,
              command.operationID == enrollment.originOperationID, command.reading.wallTime < enrollment.coverageEndsAt,
              command.executorScope == enrollment.executorScope else { throw M3NativeSessionError.invalidAuthority }
        try enrollment.require(repository.loadSnapshot(), root: binding.root, scope: binding.executorScope)
    }
}

enum M3NativeFrontmostCategory: String, Codable, Equatable, Sendable {
    case protected, neutral, other, unavailable
    static func classify(_ identifier: String?, enrollment: M3NativeProtectedEnrollment) -> Self {
        classify(identifier, selectedIDs: enrollment.selectedIDs)
    }
    static func classify(_ identifier: String?, enrollment: some M3NativeProtectedSelectionAuthority) -> Self {
        classify(identifier, selectedIDs: enrollment.selectedIDs)
    }
    static func classify(_ identifier: String?, selectedIDs: [String]) -> Self {
        guard let identifier, ProtectedApplicationSelection.isValidBundleIdentifier(identifier) else { return .unavailable }
        let canonical = ProtectedApplicationSelection.canonicalIdentity(identifier)
        if ProtectedApplicationSelection.isGentleLoop(canonical) { return .neutral }
        return selectedIDs.contains(canonical) ? .protected : .other
    }
}
struct M3NativeFrontmostRegistration: Codable, Equatable, Sendable {
    let id: UUID; let incarnation: UUID; let root: M3NativeRootIdentity
    let executorScope: String; let process: String; let sessionID: UUID
    let clockScopeID: UUID; let selectedDigest: String; let provenance: String
}
/// A compact span is compiled only after the issuer classifies every item as other.
struct M3NativeFrontmostFact: Codable, Equatable, Sendable {
    let eventID: UUID; let firstSequence: UInt64; let sequence: UInt64
    let firstObserved: ClockReading; let observed: ClockReading
    let firstBundleID: String?; let bundleID: String?; let baseline: Bool
    fileprivate init(eventID: UUID, firstSequence: UInt64, sequence: UInt64,
                     firstObserved: ClockReading, observed: ClockReading,
                     firstBundleID: String?, bundleID: String?, baseline: Bool) {
        self.eventID = eventID; self.firstSequence = firstSequence; self.sequence = sequence
        self.firstObserved = firstObserved; self.observed = observed
        self.firstBundleID = firstBundleID; self.bundleID = bundleID; self.baseline = baseline
    }
}
struct M3NativeFrontmostRequest: Codable, Equatable, Sendable {
    let registration: M3NativeFrontmostRegistration
    let epoch: UInt64
    let facts: [M3NativeFrontmostFact]
}
struct M3NativeOtherRun: Codable, Equatable, Sendable {
    let id: UUID; let precedingFactID: UUID?
    let start: ClockReading; var tail: ClockReading
    let firstSequence: UInt64; var sequence: UInt64
    let firstEpoch: UInt64; var epoch: UInt64
    func elapsed() -> Bool { tail.continuousTime.seconds - start.continuousTime.seconds >= 5 }
}
struct M3NativeFrontmostState: Codable, Equatable, Sendable {
    let registration: M3NativeFrontmostRegistration
    var sequence: UInt64; var epoch: UInt64
    var eventID: UUID; var observed: ClockReading
    var category: M3NativeFrontmostCategory; var bundleID: String?
    var latch: String?; var causalFactID: UUID?
    var latchAt: ClockReading?
    var run: M3NativeOtherRun?
}

final class M3NativeFrontmostSource: @unchecked Sendable {
    private var activeRegistration: M3NativeFrontmostRegistration
    var registration: M3NativeFrontmostRegistration { lock.withLock { activeRegistration } }
    private let repository: CoreDataM3DataRepository
    private var selectedIDs: [String]
    private let lifecycleSource: M3NativeLifecycleSource
    private var lifecycleEpoch: UInt64
    private let lock = NSLock()
    private var epoch: UInt64 = 1
    private var sequence: UInt64 = 0
    private var revoked = false
    private var datum: String?
    private var queue: [M3NativeFrontmostFact] = []
    private var acknowledged: M3NativeFrontmostState?
    private var frozenThrough: UInt64 = 0
    private struct Stage {
        let operationID: UUID
        let old: M3NativeFrontmostRequest?
        let handover: M3NativeProtectedSettingsHandover
        let selectedIDs: [String]
        let lifecycleEpoch: UInt64
        var sequence: UInt64 = 1
        var epoch: UInt64 = 2
        var queue: [M3NativeFrontmostFact]
    }
    private var stage: Stage?
    private var acknowledgedSettingsOperation: UUID?
    private init(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                 selectedIDs: [String], selectedDigest: String, lifecycleSource: M3NativeLifecycleSource,
                 sessionID: UUID, reading: ClockReading) {
        self.repository = repository; self.selectedIDs = selectedIDs
        self.lifecycleSource = lifecycleSource; lifecycleEpoch = lifecycleSource.rawEpochForProtection
        activeRegistration = .init(id: UUID(), incarnation: UUID(), root: binding.root, executorScope: binding.executorScope,
            process: binding.process, sessionID: sessionID, clockScopeID: reading.continuousTime.scopeID,
            selectedDigest: selectedDigest, provenance: "isolated-debug-frontmost")
    }
    #if DEBUG
    static func makeForTesting(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                               enrollment: M3NativeProtectedEnrollment, lifecycleSource: M3NativeLifecycleSource, sessionID: UUID,
                               reading: ClockReading, bundleIdentifier: String?) throws -> M3NativeFrontmostSource {
        try make(repository: repository, binding: binding, selectedIDs: enrollment.selectedIDs, selectedDigest: enrollment.selectedDigest,
            lifecycleSource: lifecycleSource, sessionID: sessionID, reading: reading, bundleIdentifier: bundleIdentifier, baseline: true)
    }
    static func makeForTesting(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                               authority: M3NativeEffectiveProtectedAuthority?, lifecycleSource: M3NativeLifecycleSource, sessionID: UUID,
                               reading: ClockReading, bundleIdentifier: String?) throws -> M3NativeFrontmostSource {
        try make(repository: repository, binding: binding, selectedIDs: authority?.selectedIDs ?? [],
            selectedDigest: authority?.selectedDigest ?? M3NativeWire.digest([String]()), lifecycleSource: lifecycleSource,
            sessionID: sessionID, reading: reading, bundleIdentifier: bundleIdentifier, baseline: authority != nil)
    }
    private static func make(repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding,
                             selectedIDs: [String], selectedDigest: String, lifecycleSource: M3NativeLifecycleSource,
                             sessionID: UUID, reading: ClockReading, bundleIdentifier: String?, baseline: Bool) throws -> M3NativeFrontmostSource {
        try binding.require(repository)
        guard binding.domain == "isolated", M3NativeWire.valid(reading) else { throw M3NativeSessionError.invalidAuthority }
        let source = M3NativeFrontmostSource(repository: repository, binding: binding, selectedIDs: selectedIDs,
            selectedDigest: selectedDigest, lifecycleSource: lifecycleSource, sessionID: sessionID, reading: reading)
        source.lock.withLock {
            source.datum = bundleIdentifier.map(ProtectedApplicationSelection.canonicalIdentity)
            if baseline { source.sample(bundleIdentifier, at: reading, baseline: true) }
        }
        return source
    }
    func emitForTesting(bundleIdentifier: String?, reading: ClockReading) {
        lock.withLock { sample(bundleIdentifier, at: reading, baseline: false) }
    }
    func revokeForTesting() { lock.withLock { revoked = true; epoch += 1 } }
    var queuedFactsForTesting: [M3NativeFrontmostFact] { lock.withLock { stage?.queue ?? queue } }
    var oldFrozenFactsForTesting: [M3NativeFrontmostFact] { lock.withLock { queue } }
    #endif
    private func sample(_ bundleID: String?, at reading: ClockReading, baseline: Bool) {
        let nextLifecycleEpoch = lifecycleSource.rawEpochForProtection
        let lifecycleBarrier = nextLifecycleEpoch != lifecycleEpoch
        lifecycleEpoch = nextLifecycleEpoch
        datum = bundleID.map(ProtectedApplicationSelection.canonicalIdentity)
        if var staged = stage {
            guard staged.sequence < UInt64.max, staged.epoch < UInt64.max else { revoked = true; return }
            staged.sequence += 1; staged.epoch += 1
            // No compaction spans the frozen cut. Later items retain their IDs.
            staged.queue.append(.init(eventID: UUID(), firstSequence: staged.sequence, sequence: staged.sequence,
                firstObserved: reading, observed: reading, firstBundleID: datum, bundleID: datum, baseline: false))
            stage = staged; return
        }
        if !baseline, queue.isEmpty, let acknowledged, !lifecycleBarrier,
           M3NativeWire.valid(reading), reading.continuousTime.scopeID == activeRegistration.clockScopeID,
           reading.wallTime >= acknowledged.observed.wallTime,
           reading.continuousTime.seconds >= acknowledged.observed.continuousTime.seconds,
           M3NativeFrontmostCategory.classify(datum, selectedIDs: selectedIDs) == acknowledged.category,
           (acknowledged.category == .other && acknowledged.latch == nil
             || acknowledged.category != .other && acknowledged.category != .unavailable && datum == acknowledged.bundleID && acknowledged.run == nil) {
            return
        }
        guard sequence < UInt64.max, epoch < UInt64.max else { revoked = true; return }
        sequence += 1; epoch += 1
        let next = M3NativeFrontmostFact(eventID: UUID(), firstSequence: sequence, sequence: sequence,
            firstObserved: reading, observed: reading, firstBundleID: datum, bundleID: datum, baseline: baseline)
        if let previous = queue.last, !lifecycleBarrier, previous.firstSequence > frozenThrough, !previous.baseline, !baseline,
           M3NativeFrontmostCategory.classify(previous.bundleID, selectedIDs: selectedIDs) == .other,
           M3NativeFrontmostCategory.classify(datum, selectedIDs: selectedIDs) == .other,
           previous.observed.continuousTime.scopeID == reading.continuousTime.scopeID,
           previous.observed.continuousTime.seconds <= reading.continuousTime.seconds,
           previous.observed.wallTime <= reading.wallTime {
            queue[queue.count - 1] = .init(eventID: previous.eventID, firstSequence: previous.firstSequence,
                sequence: sequence, firstObserved: previous.firstObserved, observed: reading,
                firstBundleID: previous.firstBundleID, bundleID: datum, baseline: false)
        } else { queue.append(next) }
    }
    func freeze(includeFacts: Bool, sampleAt reading: ClockReading? = nil) throws -> M3NativeFrontmostRequest {
        try lock.withLock {
            guard !revoked, stage == nil, includeFacts || queue.isEmpty else { throw M3NativeSessionError.invalidAuthority }
            if includeFacts, let reading, acknowledged?.category == .unavailable || (acknowledged?.latch != nil
               && M3NativeFrontmostCategory.classify(datum, selectedIDs: selectedIDs) == .other) {
                sample(datum, at: reading, baseline: false)
            }
            if includeFacts { frozenThrough = queue.last?.sequence ?? frozenThrough }
            return .init(registration: activeRegistration, epoch: epoch, facts: includeFacts ? queue : [])
        }
    }
    /// Stage once at the final owner reading. No source lease can be issued
    /// until this exact packet has a durable root receipt.
    func stageSettings(operationID: UUID, reading: ClockReading, successor: M3NativeEffectiveProtectedAuthority,
                       adopting: Bool) throws -> (M3NativeFrontmostRequest?, M3NativeProtectedSettingsHandover) {
        try lock.withLock {
            guard !revoked, stage == nil, M3NativeWire.valid(reading),
                  reading.continuousTime.scopeID == activeRegistration.clockScopeID,
                  successor.root == activeRegistration.root, successor.executorScope == activeRegistration.executorScope else {
                throw M3NativeSessionError.invalidAuthority
            }
            let old: M3NativeFrontmostRequest?
            if adopting {
                guard acknowledged == nil, queue.isEmpty else { throw M3NativeSessionError.invalidAuthority }
                old = nil
            } else {
                if let acknowledged {
                    guard reading.wallTime >= acknowledged.observed.wallTime,
                          reading.continuousTime.seconds >= acknowledged.observed.continuousTime.seconds else { throw M3NativeSessionError.invalidAuthority }
                }
                frozenThrough = queue.last?.sequence ?? frozenThrough
                old = .init(registration: activeRegistration, epoch: epoch, facts: queue)
            }
            let registration = M3NativeProtectedSettingsHandover.registration(operationID: operationID,
                root: activeRegistration.root, scope: activeRegistration.executorScope, process: activeRegistration.process,
                session: activeRegistration.sessionID, clockScope: reading.continuousTime.scopeID, digest: successor.selectedDigest)
            let baseline = M3NativeFrontmostFact(eventID: M3NativeWire.id(operationID, "protected-settings-baseline"),
                firstSequence: 1, sequence: 1, firstObserved: reading, observed: reading,
                firstBundleID: datum, bundleID: datum, baseline: true)
            let handover = M3NativeProtectedSettingsHandover(registration: registration, baseline: baseline)
            stage = .init(operationID: operationID, old: old, handover: handover,
                selectedIDs: successor.selectedIDs, lifecycleEpoch: lifecycleSource.rawEpochForProtection, queue: [baseline])
            return (old, handover)
        }
    }
    func settingsAdmission(for handover: M3NativeProtectedSettingsHandover) -> M3NativeProtectedHandoverAdmission {
        .init(source: self, handover: handover)
    }
    fileprivate func requireHandover(_ handover: M3NativeProtectedSettingsHandover, command: M3NativeSessionCommand,
                                    repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding) throws {
        try lock.withLock {
            guard !revoked, self.repository === repository, let stage,
                  command.isProtectedSettings, command.operationID == stage.operationID,
                  command.settingsHandover == handover, stage.handover == handover,
                  command.frontmostRequest == stage.old,
                  stage.old.map({ $0.registration == activeRegistration && $0.epoch == epoch && $0.facts == queue }) ?? queue.isEmpty,
                  stage.queue.first == handover.baseline,
                  stage.lifecycleEpoch == lifecycleSource.rawEpochForProtection,
                  command.lifecycleRequest?.registration == lifecycleSource.registration,
                  binding.root == activeRegistration.root, binding.domain == "isolated",
                  binding.executorScope == activeRegistration.executorScope, binding.process == activeRegistration.process else {
                throw M3NativeSessionError.invalidAuthority
            }
        }
    }
    func admission(for request: M3NativeFrontmostRequest) -> M3NativeFrontmostAdmission { .init(source: self, request: request) }
    fileprivate func require(_ request: M3NativeFrontmostRequest, command: M3NativeSessionCommand,
                             repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding) throws {
        try lock.withLock {
            guard !revoked, stage == nil, self.repository === repository, binding.root == activeRegistration.root,
                  binding.domain == "isolated", binding.executorScope == activeRegistration.executorScope,
                  binding.process == activeRegistration.process, request.registration == activeRegistration,
                  command.frontmostRequest == request, request.epoch == epoch,
                  request.facts == queue else { throw M3NativeSessionError.invalidAuthority }
        }
    }
    func acknowledge(_ command: M3NativeSessionCommand, receipt: M3NativeSessionReceipt) {
        lock.withLock {
            if let handover = command.settingsHandover {
                if acknowledgedSettingsOperation == command.operationID { return }
                guard let stage, stage.operationID == command.operationID, stage.handover == handover,
                      receipt.operationID == command.operationID, receipt.commitID == command.frameID,
                      receipt.effects.protectedSettings?.child.handover == handover,
                      let state = receipt.effects.protectedRest?.state.source, state.registration == handover.registration,
                      stage.queue.first == handover.baseline,
                      stage.old.map({ $0.facts == queue }) ?? queue.isEmpty else { return }
                activeRegistration = handover.registration; selectedIDs = stage.selectedIDs
                queue = Array(stage.queue.dropFirst()); epoch = stage.epoch; sequence = stage.sequence
                frozenThrough = 1; acknowledged = state; acknowledgedSettingsOperation = command.operationID
                self.stage = nil; return
            }
            guard stage == nil, let state = receipt.effects.protectedRest?.state.source,
                  state.registration == activeRegistration else { return }
            if let request = command.frontmostRequest {
                guard request.registration == activeRegistration, request.facts == Array(queue.prefix(request.facts.count)) else { return }
                queue.removeFirst(request.facts.count)
            }
            acknowledged = state
        }
    }
    fileprivate func admits(_ state: M3NativeFrontmostState) -> Bool {
        lock.withLock { !revoked && stage == nil && queue.isEmpty && state.registration == activeRegistration && state.epoch == epoch
            && acknowledged == state && state.category != .unavailable
            && M3NativeFrontmostCategory.classify(datum, selectedIDs: selectedIDs) == state.category }
    }
    func lease(for state: M3NativeFrontmostState) -> M3NativeFrontmostLease? {
        admits(state) ? .init(source: self, state: state) : nil
    }
}
final class M3NativeProtectedHandoverAdmission: @unchecked Sendable {
    private let source: M3NativeFrontmostSource
    private let handover: M3NativeProtectedSettingsHandover
    fileprivate init(source: M3NativeFrontmostSource, handover: M3NativeProtectedSettingsHandover) {
        self.source = source; self.handover = handover
    }
    func require(command: M3NativeSessionCommand, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding) throws {
        try source.requireHandover(handover, command: command, repository: repository, binding: binding)
    }
}
final class M3NativeFrontmostAdmission: @unchecked Sendable {
    private let source: M3NativeFrontmostSource; private let request: M3NativeFrontmostRequest
    fileprivate init(source: M3NativeFrontmostSource, request: M3NativeFrontmostRequest) { self.source = source; self.request = request }
    func require(command: M3NativeSessionCommand, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding) throws { try source.require(request, command: command, repository: repository, binding: binding) }
}
final class M3NativeFrontmostLease: @unchecked Sendable {
    private let source: M3NativeFrontmostSource; private let state: M3NativeFrontmostState
    fileprivate init(source: M3NativeFrontmostSource, state: M3NativeFrontmostState) { self.source = source; self.state = state }
    func admits(_ state: M3NativeFrontmostState) -> Bool { self.state == state && source.admits(state) }
}
