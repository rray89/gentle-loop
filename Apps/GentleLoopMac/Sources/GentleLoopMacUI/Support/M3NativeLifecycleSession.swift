import Foundation
import GentleLoopCore

/// Persisted facts are diagnostic history, never a decoded source capability.
enum M3NativeInteractivity: String, Codable, Equatable, Sendable { case confirmed, unproved }
enum M3NativeLifecycleMode: String, Codable, Equatable, Sendable { case interactive, away, unproved }
struct M3NativeLifecycleRegistration: Codable, Equatable, Sendable {
    let id: UUID; let incarnation: UUID; let root: M3NativeRootIdentity
    let executorScope: String; let process: String; let clockScopeID: UUID
    let provenance: String
}
struct M3NativeLifecycleFact: Codable, Equatable, Sendable {
    let eventID: UUID; let sequence: UInt64; let observed: ClockReading
    let baseline: Bool; let added: [M3AwayReason]; let removed: [M3AwayReason]
    let interactivity: M3NativeInteractivity
    fileprivate init(eventID: UUID, sequence: UInt64, observed: ClockReading, baseline: Bool,
                     added: [M3AwayReason], removed: [M3AwayReason], interactivity: M3NativeInteractivity) {
        self.eventID = eventID; self.sequence = sequence; self.observed = observed; self.baseline = baseline
        self.added = added.sorted { $0.rawValue < $1.rawValue }
        self.removed = removed.sorted { $0.rawValue < $1.rawValue }; self.interactivity = interactivity
    }
}
struct M3NativeLifecycleRequest: Codable, Equatable, Sendable {
    let registration: M3NativeLifecycleRegistration
    let expectedSessionID: UUID; let epoch: UInt64; let facts: [M3NativeLifecycleFact]
}
struct M3NativeLifecycleState: Codable, Equatable, Sendable {
    let registration: M3NativeLifecycleRegistration; let sessionID: UUID
    let epoch: UInt64; let sequence: UInt64; let eventID: UUID
    let mode: M3NativeLifecycleMode; let activeReasons: [M3AwayReason]
    let lifecycleIntervalID: UUID?; let reliableCauseEnd: Date?
}
struct M3NativeRetiredLifecyclePoint: Codable, Equatable, Sendable {
    let original: M3LifecycleInterval; let openingOperationID: UUID
    let checkpointCommitID: UUID; let at: Date
}
struct M3NativeLifecycleEffects: Codable, Equatable, Sendable {
    let state: M3NativeLifecycleState
    let updatedLifecycle: [M3LifecycleInterval]
    let retiredLifecyclePoints: [M3NativeRetiredLifecyclePoint]
}
struct M3NativeLifecycleChild: Codable, Equatable, Sendable {
    let format: String; let version: Int; let operationID: UUID; let parentOperationID: UUID
    let requestDigest: String; let beforeDigest: String; let afterDigest: String
}
struct M3NativeLifecycleChildResult: Codable, Equatable, Sendable {
    let revision: Int; let state: M3NativeLifecycleState; let activeExecutionID: UUID?
}

/// The only constructor is the DEBUG isolated factory below. No production OS
/// factory, public enum adapter, callback or Codable issuer exists in Release.
final class M3NativeLifecycleSource: @unchecked Sendable {
    let registration: M3NativeLifecycleRegistration
    private let repository: CoreDataM3DataRepository
    private let lock = NSLock()
    private var sessionID: UUID
    private var epoch: UInt64 = 1
    private var revoked = false
    private var nextSequence: UInt64 = 0
    private var queue: [M3NativeLifecycleFact] = []
    private var acknowledgedState: M3NativeLifecycleState?
    var rawEpochForProtection: UInt64 { lock.withLock { epoch } }
    private init(binding: M3NativeExecutorBinding, repository: CoreDataM3DataRepository,
                 sessionID: UUID, clockScopeID: UUID) {
        registration = .init(id: UUID(), incarnation: UUID(), root: binding.root,
            executorScope: binding.executorScope, process: binding.process,
            clockScopeID: clockScopeID, provenance: "isolated-debug-facts")
        self.repository = repository; self.sessionID = sessionID
    }
    static func makeScheduled(binding: M3NativeExecutorBinding, repository: CoreDataM3DataRepository,
                                      sessionID: UUID, reading: ClockReading, reasons: [M3AwayReason],
                                      interactivity: M3NativeInteractivity) throws -> M3NativeLifecycleSource {
        try binding.require(repository)
        guard binding.domain == "isolated", M3NativeWire.valid(reading) else { throw M3NativeSessionError.invalidAuthority }
        let source = M3NativeLifecycleSource(binding: binding, repository: repository,
            sessionID: sessionID, clockScopeID: reading.continuousTime.scopeID)
        source.enqueue(added: reasons, removed: [], interactivity: interactivity, reading: reading, baseline: true)
        return source
    }
    private func enqueue(added: [M3AwayReason], removed: [M3AwayReason],
                                   interactivity: M3NativeInteractivity, reading: ClockReading, baseline: Bool) {
        lock.withLock {
            nextSequence += 1; epoch += 1
            queue.append(.init(eventID: UUID(), sequence: nextSequence, observed: reading,
                baseline: baseline, added: added, removed: removed, interactivity: interactivity))
        }
    }
    /// Queues one observed presence change for the next lifecycle command.
    func emit(added: [M3AwayReason] = [], removed: [M3AwayReason] = [],
              interactivity: M3NativeInteractivity, reading: ClockReading) {
        enqueue(added: added, removed: removed, interactivity: interactivity, reading: reading, baseline: false)
    }
    #if DEBUG
    static func makeIsolatedForTesting(binding: M3NativeExecutorBinding, repository: CoreDataM3DataRepository,
                                      sessionID: UUID, reading: ClockReading, reasons: [M3AwayReason],
                                      interactivity: M3NativeInteractivity) throws -> M3NativeLifecycleSource {
        try makeScheduled(binding: binding, repository: repository, sessionID: sessionID, reading: reading,
                          reasons: reasons, interactivity: interactivity)
    }
    func emitForTesting(added: [M3AwayReason] = [], removed: [M3AwayReason] = [],
                        interactivity: M3NativeInteractivity, reading: ClockReading) {
        emit(added: added, removed: removed, interactivity: interactivity, reading: reading)
    }
    func revokeForTesting() { lock.withLock { revoked = true; epoch += 1 } }
    var queuedFactsForTesting: [M3NativeLifecycleFact] { lock.withLock { queue } }
    #endif
    func freeze(includeFacts: Bool) throws -> M3NativeLifecycleRequest {
        try lock.withLock {
            guard !revoked, includeFacts || queue.isEmpty else { throw M3NativeSessionError.invalidAuthority }
            return .init(registration: registration, expectedSessionID: sessionID, epoch: epoch,
                facts: includeFacts ? queue : [])
        }
    }
    func admission(for request: M3NativeLifecycleRequest) -> M3NativeLifecycleAdmission {
        .init(source: self, request: request)
    }
    fileprivate func require(_ request: M3NativeLifecycleRequest, command: M3NativeSessionCommand,
                             repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding) throws {
        try lock.withLock {
            guard !revoked, self.repository === repository, registration == request.registration,
                  binding.domain == "isolated", binding.root == registration.root,
                  binding.executorScope == registration.executorScope, binding.process == registration.process,
                  command.lifecycleRequest == request, request.expectedSessionID == sessionID,
                  request.epoch == epoch,
                  (request.facts.isEmpty ? queue.isEmpty : request.facts == queue) else {
                throw M3NativeSessionError.invalidAuthority
            }
        }
    }
    func acknowledge(_ command: M3NativeSessionCommand, receipt: M3NativeSessionReceipt) {
        guard let request = command.lifecycleRequest,
              let state = receipt.effects.lifecycle?.state else { return }
        lock.withLock {
            guard registration == request.registration,
                  request.facts == Array(queue.prefix(request.facts.count)) else { return }
            queue.removeFirst(request.facts.count)
            sessionID = state.sessionID; acknowledgedState = state
        }
    }
    fileprivate func admits(_ state: M3NativeLifecycleState) -> Bool {
        lock.withLock {
            !revoked && queue.isEmpty && registration == state.registration && sessionID == state.sessionID
                && epoch == state.epoch && acknowledgedState == state && state.mode == .interactive
        }
    }
    func normalLease(for state: M3NativeLifecycleState) -> M3NativeLifecycleLease? {
        admits(state) ? .init(source: self, state: state) : nil
    }
}
final class M3NativeLifecycleAdmission: @unchecked Sendable {
    private let source: M3NativeLifecycleSource
    private let request: M3NativeLifecycleRequest
    fileprivate init(source: M3NativeLifecycleSource, request: M3NativeLifecycleRequest) {
        self.source = source; self.request = request
    }
    func require(command: M3NativeSessionCommand, repository: CoreDataM3DataRepository,
                 binding: M3NativeExecutorBinding) throws {
        try source.require(request, command: command, repository: repository, binding: binding)
    }
}
final class M3NativeLifecycleLease: @unchecked Sendable {
    private let source: M3NativeLifecycleSource; private let state: M3NativeLifecycleState
    fileprivate init(source: M3NativeLifecycleSource, state: M3NativeLifecycleState) { self.source = source; self.state = state }
    func admits(_ state: M3NativeLifecycleState) -> Bool { self.state == state && source.admits(state) }
}
