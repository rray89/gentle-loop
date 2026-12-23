import Foundation
import GentleLoopCore

/// Ephemeral process capability. A reader, persisted marker, raw enum or old
/// operation receipt has no initializer with which to recreate this value.
private final class M3NativeProofEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    func revoke() { lock.withLock { generation &+= 1 } }
    func sample() -> UInt64 { lock.withLock { generation } }
}

final class M3NativeRunningProof: @unchecked Sendable {
    private let binding: M3NativeExecutorBinding
    private let repository: CoreDataM3DataRepository
    private let commitID: UUID
    private let epoch: M3NativeProofEpoch
    private let issuedGeneration: UInt64
    private let lifecycleLease: M3NativeLifecycleLease?
    private let frontmostLease: M3NativeFrontmostLease?
    private let readClock: @MainActor () -> ClockReading
    fileprivate init(binding: M3NativeExecutorBinding, repository: CoreDataM3DataRepository, commitID: UUID, epoch: M3NativeProofEpoch,
                     lifecycleLease: M3NativeLifecycleLease? = nil, frontmostLease: M3NativeFrontmostLease? = nil, readClock: @escaping @MainActor () -> ClockReading) {
        self.binding = binding; self.repository = repository; self.commitID = commitID
        self.epoch = epoch; issuedGeneration = epoch.sample(); self.lifecycleLease = lifecycleLease
        self.frontmostLease = frontmostLease; self.readClock = readClock
    }
    @MainActor func admits(snapshot: M3DataSnapshot, storeURL: URL) throws -> Bool {
        try admission(snapshot: snapshot, storeURL: storeURL, claim: nil)
    }
    /// A clean exit is also admitted once the current block has ended: the
    /// kernel then closes the run at that exact block end.
    @MainActor fileprivate func admitsCleanExit(snapshot: M3DataSnapshot, storeURL: URL) throws -> Bool {
        try admission(snapshot: snapshot, storeURL: storeURL, claim: nil, cleanExit: true)
    }
    @MainActor fileprivate func admitsDelivery(snapshot: M3DataSnapshot, storeURL: URL,
                                               claim: M3NativeDeliveryClaim) throws -> Bool {
        try admission(snapshot: snapshot, storeURL: storeURL, claim: claim)
    }
    @MainActor private func admission(snapshot: M3DataSnapshot, storeURL: URL,
                                      claim: M3NativeDeliveryClaim?, cleanExit: Bool = false) throws -> Bool {
        try binding.withCurrentCalendar {
            try admitCurrentCalendar(snapshot: snapshot, storeURL: storeURL, claim: claim, cleanExit: cleanExit)
        }
    }
    @MainActor private func admitCurrentCalendar(snapshot: M3DataSnapshot, storeURL: URL,
                                                claim: M3NativeDeliveryClaim?, cleanExit: Bool) throws -> Bool {
        guard epoch.sample() == issuedGeneration else { return false }
        try binding.require(repository)
        guard repository.storeURL == storeURL, let audit = try M3NativeReceiptAuthority.audit(snapshot),
              audit.latest.command.frameID == commitID,
              audit.latest.command.process == binding.process, audit.origin.root == binding.root,
              audit.origin.domain == binding.domain, audit.origin.executorScope == binding.executorScope,
              audit.latest.marker.state == .running,
              audit.latest.checkpoint.at < audit.origin.coverage.endsAt else { return false }
        if let state = audit.latest.lifecycleState {
            guard state.mode == .interactive, lifecycleLease?.admits(state) == true else { return false }
        } else if lifecycleLease != nil { return false }
        if audit.context.effectiveProtection != nil {
            guard let protected = audit.context.protection, !protected.waiting,
                  let source = protected.source, frontmostLease?.admits(source) == true else { return false }
        }
        let live = try repository.sampleNativeRecoveryAuthority()
        guard live.snapshot == snapshot else { return false }
        if audit.context.globalPolicy != nil || audit.latest.askProfile != nil || audit.latest.automaticProfile != nil || audit.context.effectiveProtection != nil {
            // The final observation follows the last store sample. Normal
            // execution and the shorter claim window use this same reading.
            let current = readClock()
            guard M3NativeWire.valid(current), current.wallTime >= audit.latest.checkpoint.at,
                  current.wallTime < audit.origin.coverage.endsAt,
                  current.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
                  current.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds,
                  try M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: current.wallTime, context: audit.context)
                    || (cleanExit && claim == nil && audit.context.effectiveProtection == nil
                        && (try M3NativeReceiptAuthority.cleanExitBoundary(snapshot, prior: audit.latest, context: audit.context))
                            .map { $0 <= current.wallTime } == true),
                  epoch.sample() == issuedGeneration,
                  audit.latest.lifecycleState.map({ lifecycleLease?.admits($0) == true }) ?? false else { return false }
            try binding.require(repository)
            if audit.context.effectiveProtection != nil {
                guard let source = audit.context.protection?.source, frontmostLease?.admits(source) == true else { return false }
            }
            if let source = audit.context.protection?.source, source.latch != nil, source.category == .other,
               let run = source.run, audit.context.active(snapshot) == nil,
               current.continuousTime.seconds - run.start.continuousTime.seconds >= 5 { return false }
            if let claim {
                guard audit.context.allows(claim, in: snapshot), current.wallTime >= claim.at, current.wallTime < claim.eligibleUntil,
                      audit.latest.lifecycleState?.epoch == claim.lifecycleEpoch,
                      audit.latest.lifecycleState?.registration.id == claim.lifecycleRegistrationID else { return false }
            }
        } else if claim != nil { return false }
        return true
    }
}

@MainActor
final class M3NativeSessionOwner {
    struct Publication {
        let snapshot: M3DataSnapshot
        let proof: M3NativeRunningProof?
        let receipt: M3NativeSessionReceipt?
        let coverageExhausted: Bool
        var lifecycleState: M3NativeLifecycleState? = nil
        /// A value directive for a future consumer; no window is created here.
        var onScreenRestExecutionID: UUID? = nil
        var newScheduledBreakScreenID: UUID? = nil
        var lightConfirmation: M3NativeLightConfirmation? = nil
    }
    private let repository: CoreDataM3DataRepository
    private let binding: M3NativeExecutorBinding
    private let readOwnerClock: @MainActor () -> ClockReading
    private var proof: M3NativeRunningProof?
    private var ownedSessionID: UUID?
    private var lifecycleSource: M3NativeLifecycleSource?
    private var frontmostSource: M3NativeFrontmostSource?
    private var protectedAdmission: M3NativeProtectedAdmission?
    private var settingsAdmission: M3NativeProtectedSettingsAdmission?
    private var policyAdmission: M3NativeExecutionPolicyAdmission?
    private let settingsOwnerEpoch = M3NativeSettingsOwnerEpoch()
    private let proofEpoch = M3NativeProofEpoch()
    private(set) var unacknowledgedCommand: M3NativeSessionCommand?
    private var executing = false
    private var dispatching = false
    private var deliveryGeneration: UInt64 = 0
    private var eligibleClaims: Set<UUID> = []
    private var completedCallbacks: Set<UUID> = []
    private var startedAcceptCommitID: UUID?
    private var freshAutomaticACKCommitID: UUID?
    private var producerAttachment: (id: UUID, automatic: Bool)?
    func attachProducer(automatic: Bool) throws -> UUID {
        guard producerAttachment == nil else { throw M3NativeSessionError.unsupportedMutation }
        guard let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()),
              audit.context.globalPolicy != nil || (automatic ? audit.latest.askProfile == nil : audit.latest.automaticProfile == nil) else { throw M3NativeSessionError.unsupportedMutation }
        if audit.context.effectiveProtection != nil {
            guard audit.context.globalPolicy != nil || audit.context.effectiveProtection?.mode == (automatic ? .automatic : .ask),
                  !((audit.context.protection?.waiting) ?? true),
                  let source = audit.context.protection?.source,
                  frontmostSource?.lease(for: source)?.admits(source) == true,
                  let lifecycle = audit.latest.lifecycleState,
                  lifecycleSource?.normalLease(for: lifecycle)?.admits(lifecycle) == true else { throw M3NativeSessionError.invalidAuthority }
        }
        let id = UUID(); producerAttachment = (id, automatic); return id
    }
    func detachProducer(_ id: UUID) {
        if producerAttachment?.id == id { settingsOwnerEpoch.revoke(); revokeProof(); deliveryGeneration &+= 1; producerAttachment = nil; freshAutomaticACKCommitID = nil; startedAcceptCommitID = nil; eligibleClaims.removeAll(); completedCallbacks.removeAll(); commitPreviewObserver = nil; commitPersistedObserver = nil }
    }
    /// What a global command about to be recorded does to the block in
    /// progress, as just derived from the command's own reading. Nothing is
    /// durable yet. A presentation may act on it ahead of the write, and must
    /// then follow the publication, or the failure, the write returns.
    struct CommitPreview {
        /// The command's reading: the instant its record will carry.
        let reading: ClockReading
        let before: M3ActualInterval?
        let after: M3ActualInterval?
        /// The planned block `after` executes, if any.
        let occurrence: M3PlannedOccurrence?
        /// A Rest the publication will ask to keep On-screen, with no cover.
        let recoveryRestExecutionID: UUID?
    }
    /// Called between a global command's derivation and its write, with the
    /// command already frozen. The owner is executing, so the observer cannot
    /// call back into it. It decides nothing: the command, its reading and
    /// its write are the same whether or not anyone observes.
    var commitPreviewObserver: (@MainActor (CommitPreview) -> Void)?
    /// Called as soon as a command's durable write returns, with its commit,
    /// before the snapshot read, audit and publication that follow it. For
    /// timing only: nothing depends on whether anyone observes.
    var commitPersistedObserver: (@MainActor (UUID) -> Void)?
    /// The attachment token and fresh ACK are consumed by one synchronous
    /// producer acceptance. A later owner call cannot turn time-window validity
    /// into authority to record an old started claim.
    func acceptAutomaticACK(_ receipt: M3NativeSessionReceipt, attachmentID: UUID, body: () throws -> Void) throws -> Bool {
        guard producerAttachment?.id == attachmentID, (producerAttachment?.automatic == true || hasGlobalPolicy),
              startedAcceptCommitID == nil else { throw M3NativeSessionError.invalidAuthority }
        guard freshAutomaticACKCommitID == receipt.commitID else { return false }
        freshAutomaticACKCommitID = nil; startedAcceptCommitID = receipt.commitID
        defer { startedAcceptCommitID = nil }
        try body(); return true
    }
    struct AutomaticObservation {
        let snapshot: M3DataSnapshot
        let audit: M3NativeReceiptAuthority
        let reading: ClockReading
    }
    /// Source-qualified observation can retain the first/gap wake without
    /// inventing a running proof. Final clock is followed by lease admission.
    func automaticObservation() throws -> AutomaticObservation { try qualifiedObservation(allowAsk: false) }
    func askObservation() throws -> AutomaticObservation { try qualifiedObservation(allowAsk: true) }
    private func qualifiedObservation(allowAsk: Bool) throws -> AutomaticObservation {
        guard !executing, !dispatching, unacknowledgedCommand == nil else { throw M3NativeSessionError.invalidAuthority }
        // The injected final clock may synchronously call this owner. Hold
        // its serialization reservation until the qualified values return.
        executing = true; defer { executing = false }
        try binding.require(repository)
        let snapshot = try repository.sampleNativeRecoveryAuthority().snapshot
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), audit.origin.domain == "isolated",
              audit.origin.root == binding.root, audit.origin.executorScope == binding.executorScope,
              (audit.context.globalPolicy != nil || audit.latest.askProfile == nil || audit.context.effectiveProtection != nil || (allowAsk && audit.latest.askProfile == M3NativeAskEpisode.profile)), audit.latest.marker.state == .running,
              audit.latest.marker.sessionID == ownedSessionID, audit.latest.command.process == binding.process,
              let state = audit.latest.lifecycleState, let source = lifecycleSource,
              let lease = source.normalLease(for: state) else { throw M3NativeSessionError.invalidAuthority }
        let reading = read()
        try binding.require(repository)
        guard M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
              reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
              reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds,
              lifecycleSource === source, source.registration == state.registration,
              lease.admits(state) else { throw M3NativeSessionError.invalidAuthority }
        if audit.context.effectiveProtection != nil {
            guard let protected = audit.context.protection, !protected.waiting, let state = protected.source,
                  frontmostSource?.lease(for: state)?.admits(state) == true else { throw M3NativeSessionError.invalidAuthority }
        }
        // R2-F2-C7 (L1): on a global lineage, an otherwise valid observation
        // whose own reading is past the coverage horizon is the terminal
        // refusal (missingCoverage), not an authority failure. Every check
        // above still fails first as invalidAuthority, and exactly the
        // horizon is still admitted. Read-only: no packet, no write. Legacy
        // lineages are unchanged.
        guard reading.wallTime <= audit.origin.coverage.endsAt else {
            throw audit.context.globalPolicy != nil ? M3NativeSessionError.missingCoverage : M3NativeSessionError.invalidAuthority
        }
        return .init(snapshot: snapshot, audit: audit, reading: reading)
    }
    func reconcileAutomaticEpisode() throws -> Publication {
        try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : isProtected ? .protectedEpisode(.reconcile) : .automaticEpisode(.reconcile))
    }
    private var hasGlobalPolicy: Bool { (try? M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.context.globalPolicy != nil }
    private var isProtected: Bool { (try? M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.context.effectiveProtection != nil }
    func reconcileProtectedRest() throws -> Publication { try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : .protectedEpisode(.reconcile)) }
    /// Whether the lifecycle source holds facts no receipt has acknowledged.
    /// Read-only: a lifecycle freeze takes a copy and changes nothing.
    func hasPendingLifecycleFacts() throws -> Bool { try lifecycleSource?.freeze(includeFacts: true).facts.isEmpty == false }
    func receiveProtectionSources() throws -> Publication {
        if try hasPendingLifecycleFacts() { return try receiveLifecycle() }
        return try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : .protectedEpisode(.observe))
    }
    func protectedRestNow(_ token: M3NativeProtectedToken) throws -> Publication { try guardedPerform(hasGlobalPolicy ? .globalEpisode(.restNow(token)) : .protectedEpisode(.restNow(token))) }
    func protectedRestToken() throws -> M3NativeProtectedToken? {
        let publication = try currentPublication()
        guard let audit = try M3NativeReceiptAuthority.audit(publication.snapshot) else { return nil }
        return audit.context.protection?.episode.map { .init($0, settingsGeneration: audit.context.settingsGeneration, policyGeneration: audit.context.policyGeneration) }
    }
    func automaticManual(_ intent: M3NativeActualIntent, expectedSettingsGeneration: UUID? = nil, expectedPolicyGeneration: UUID? = nil) throws -> Publication {
        guard expectedSettingsGeneration == (try M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.context.settingsGeneration else { throw M3NativeSessionError.expiredCommand }
        if hasGlobalPolicy {
            guard expectedPolicyGeneration == (try M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.context.policyGeneration else { throw M3NativeSessionError.expiredCommand }
            return try guardedPerform(.globalEpisode(.manual(intent)))
        }
        return try guardedPerform(.automaticEpisode(.manual(intent)))
    }
    func automaticExtendRest(by seconds: Int, expectedSettingsGeneration: UUID? = nil, expectedPolicyGeneration: UUID? = nil) throws -> Publication {
        if hasGlobalPolicy {
            guard let controls = try askRestControls(), controls.token.expectedSettingsGeneration == expectedSettingsGeneration,
                  controls.token.expectedPolicyGeneration == expectedPolicyGeneration else { throw M3NativeSessionError.expiredCommand }
            return try guardedPerform(.globalEpisode(.restAction(.extend(token: controls.token, seconds: seconds))))
        }
        guard producerAttachment?.automatic == true else { throw M3NativeSessionError.unsupportedMutation }
        guard expectedSettingsGeneration == (try M3NativeReceiptAuthority.audit(repository.loadSnapshot()))?.context.settingsGeneration else { throw M3NativeSessionError.expiredCommand }
        return try guardedPerform(.automaticEpisode(.extendRest(seconds)))
    }
    /// Historical C/U is not a live permission. This uses the same serialized
    /// final source/clock/binding qualification as automatic observation.
    func restControls() throws -> M3NativeRestControls? {
        if hasGlobalPolicy {
            guard let controls = try askRestControls() else { return nil }
            return .init(numbers: controls.numbers, availableSeconds: controls.availableSeconds,
                expectedSettingsGeneration: controls.token.expectedSettingsGeneration, expectedPolicyGeneration: controls.token.expectedPolicyGeneration)
        }
        guard producerAttachment?.automatic == true else { return nil }
        let observation = try automaticObservation()
        guard producerAttachment?.automatic == true,
              observation.audit.latest.automaticProfile == M3NativeAutomaticEpisode.profile,
              let actual = M3NativeAskEpisode.current(observation.snapshot), actual.kind == .rest,
              let numbers = try observation.audit.restNumbers(for: actual.executionID),
              observation.reading.wallTime < numbers.effectiveEndAt else { return nil }
        let available = Set([60, 300].filter { seconds in
            guard numbers.totalSeconds >= 0, numbers.totalSeconds <= 900 - seconds,
                  let w = actual.workdaySnapshot else { return false }
            let next = numbers.baseEndAt.addingTimeInterval(TimeInterval(numbers.totalSeconds + seconds))
            guard next.timeIntervalSinceReferenceDate.isFinite, next <= w.endsAt, next <= observation.audit.origin.coverage.endsAt else { return false }
            return (try? M3NativeAutomaticEpisode.qualifyPrefix(observation.snapshot, prior: observation.audit.latest,
                at: observation.reading.wallTime, through: next)) != nil
        })
        return .init(numbers: numbers, availableSeconds: available, expectedSettingsGeneration: observation.audit.context.settingsGeneration)
    }
    func askRestControls() throws -> M3NativeAskRestControls? {
        guard producerAttachment?.automatic == false || hasGlobalPolicy else { return nil }
        let observation = try askObservation()
        guard (producerAttachment?.automatic == false || observation.audit.context.globalPolicy != nil),
              (observation.audit.context.globalPolicy != nil || (observation.audit.latest.askProfile == M3NativeAskEpisode.profile && observation.audit.latest.automaticProfile == nil)),
              try M3NativeAskEpisode.pending(observation.snapshot)?.status != .awaitingDecision,
              let token = M3NativeAskEpisode.restToken(observation.snapshot, context: observation.audit.context),
              let numbers = try observation.audit.restNumbers(for: token.executionID),
              observation.reading.wallTime < numbers.effectiveEndAt else { return nil }
        try M3NativeAskEpisode.qualifyRestPrefix(observation.snapshot, prior: observation.audit.latest, through: observation.reading.wallTime, context: observation.audit.context)
        let available = Set([60, 300].filter { seconds in
            guard numbers.totalSeconds <= 900 - seconds,
                  let w = M3NativeAskEpisode.current(observation.snapshot)?.workdaySnapshot else { return false }
            let end = numbers.baseEndAt.addingTimeInterval(TimeInterval(numbers.totalSeconds + seconds))
            guard end <= w.endsAt, end <= observation.audit.origin.coverage.endsAt else { return false }
            return (try? M3NativeAskEpisode.qualifyRestPrefix(observation.snapshot, prior: observation.audit.latest, through: end, context: observation.audit.context)) != nil
        })
        return .init(token: token, numbers: numbers, availableSeconds: available)
    }
    func askRestAction(_ action: M3NativeAskRestAction) throws -> Publication {
        guard producerAttachment?.automatic == false || hasGlobalPolicy else { throw M3NativeSessionError.unsupportedMutation }
        return try guardedPerform(hasGlobalPolicy ? .globalEpisode(.restAction(action)) : isProtected ? .protectedEpisode(.restAction(action)) : .askEpisode(.restAction(action)))
    }
    func claimAutomaticHeadsUp(_ token: M3NativeReminderToken) throws -> Publication { try guardedPerform(hasGlobalPolicy ? .globalEpisode(.headsUp(token)) : .automaticEpisode(.headsUp(token))) }

    #if DEBUG
    func beginProtectedForTesting(mode: M3NativeProtectedMode) throws -> Publication {
        guard !executing, !dispatching, unacknowledgedCommand == nil else { throw M3NativeSessionError.invalidAuthority }
        protectedAdmission = try M3NativeProtectedAdmission.makeForTesting(repository: repository, binding: binding, mode: mode, reading: read())
        return try beginOrRecover()
    }
    func makeFrontmostSourceForTesting(bundleIdentifier: String?) throws -> M3NativeFrontmostSource {
        guard !executing, !dispatching, unacknowledgedCommand == nil else { throw M3NativeSessionError.invalidAuthority }
        guard let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()),
              let enrollment = audit.context.effectiveProtection, let lifecycle = audit.latest.lifecycleState,
              lifecycle.sessionID == ownedSessionID,
              lifecycleSource?.normalLease(for: lifecycle)?.admits(lifecycle) == true else { throw M3NativeSessionError.invalidAuthority }
        let source = try M3NativeFrontmostSource.makeForTesting(repository: repository, binding: binding,
            authority: enrollment, lifecycleSource: lifecycleSource!, sessionID: lifecycle.sessionID, reading: read(), bundleIdentifier: bundleIdentifier)
        frontmostSource = source; revokeProof(); return source
    }
    /// A private retained service can be prepared before empty-origin adoption.
    /// Preparing it supplies no source evidence or normal permission.
    @discardableResult
    func prepareProtectedSettingsForTesting(bundleIdentifier: String?) throws -> M3NativeFrontmostSource {
        guard !executing, !dispatching, unacknowledgedCommand == nil,
              let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()),
              let lifecycle = audit.latest.lifecycleState, let lifecycleSource,
              lifecycle.sessionID == ownedSessionID, audit.latest.command.process == binding.process,
              lifecycle.registration == lifecycleSource.registration else { throw M3NativeSessionError.invalidAuthority }
        settingsAdmission = try .makeForTesting(repository: repository, binding: binding, audit: audit,
            lifecycleSource: lifecycleSource, ownerEpoch: settingsOwnerEpoch)
        if let frontmostSource { return frontmostSource }
        let source = try M3NativeFrontmostSource.makeForTesting(repository: repository, binding: binding,
            authority: audit.context.effectiveProtection, lifecycleSource: lifecycleSource,
            sessionID: lifecycle.sessionID, reading: read(), bundleIdentifier: bundleIdentifier)
        frontmostSource = source; return source
    }
    #endif
    func prepareExecutionPolicy() throws {
        guard !executing, !dispatching, unacknowledgedCommand == nil,
              let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()),
              let source = lifecycleSource,
              audit.latest.marker.sessionID == ownedSessionID,
              audit.latest.lifecycleState?.registration == source.registration else { throw M3NativeSessionError.invalidAuthority }
        policyAdmission = try .make(repository: repository, binding: binding, audit: audit, source: source, epoch: settingsOwnerEpoch)
    }
    func attachGlobalProducer() throws -> UUID {
        guard producerAttachment == nil, let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()),
              audit.context.globalPolicy != nil, audit.latest.marker.state == .running,
              audit.latest.marker.sessionID == ownedSessionID, audit.latest.command.process == binding.process,
              audit.latest.lifecycleState?.registration == lifecycleSource?.registration else { throw M3NativeSessionError.invalidAuthority }
        let id = UUID(); producerAttachment = (id, false); return id
    }
    /// The scheduled-calendar lifecycle source, fed by the host's display and
    /// presence observations. It replaces any previous source for this owner.
    func makeScheduledLifecycleSource(reasons: [M3AwayReason] = [], interactivity: M3NativeInteractivity) throws -> M3NativeLifecycleSource {
        guard unacknowledgedCommand == nil else { throw M3NativeSessionError.expiredCommand }
        try binding.require(repository)
        guard let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()) else { throw M3NativeSessionError.invalidAuthority }
        let source = try M3NativeLifecycleSource.makeScheduled(binding: binding, repository: repository,
            sessionID: audit.latest.marker.sessionID, reading: read(), reasons: reasons, interactivity: interactivity)
        lifecycleSource = source; frontmostSource = nil; settingsAdmission = nil; policyAdmission = nil; settingsOwnerEpoch.revoke(); revokeProof(); return source
    }
    #if DEBUG
    func prepareExecutionPolicyForTesting() throws { try prepareExecutionPolicy() }
    func attachGlobalProducerForTesting() throws -> UUID { try attachGlobalProducer() }
    func makeLifecycleSourceForTesting(reasons: [M3AwayReason] = [], interactivity: M3NativeInteractivity) throws -> M3NativeLifecycleSource {
        try makeScheduledLifecycleSource(reasons: reasons, interactivity: interactivity)
    }
    private var testClock: (@MainActor () -> ClockReading)?
    func holdClockForTesting(_ read: @escaping @MainActor () -> ClockReading) { testClock = read }
    #endif
    init(admission: M3ProductionExecutorAdmission, repository: CoreDataM3DataRepository) throws {
        self.repository = repository; binding = try admission.bindNativeSession(repository: repository)
        let clock = SystemClockSource()
        readOwnerClock = { clock.read() }
    }
    init(calendarBinding: M3NativeExecutorBinding, repository: CoreDataM3DataRepository,
         readClock: @escaping @MainActor () -> ClockReading) throws {
        readOwnerClock = readClock
        try calendarBinding.require(repository)
        self.repository = repository
        binding = calendarBinding
    }
    func receiveLifecycle() throws -> Publication { try guardedPerform(.lifecycle) }
    func beginOrRecover() throws -> Publication { try guardedPerform(.beginOrRecover) }
    func beginScheduledCalendar(following entry: M3FollowingWorkdayCoordinator.Entry? = nil,
                                skipping skipped: UUID? = nil, enteringByPolicy entered: UUID? = nil) throws -> Publication {
        try performScheduledStartup(.beginOrRecover, following: entry, skipping: skipped, enteringByPolicy: entered)
    }

    func receiveScheduledCalendarBaseline(following entry: M3FollowingWorkdayCoordinator.Entry? = nil,
                                          skipping skipped: UUID? = nil, enteringByPolicy entered: UUID? = nil) throws -> Publication {
        try performScheduledStartup(.lifecycle, following: entry, skipping: skipped, enteringByPolicy: entered)
    }

    /// The planned block a startup command does not enter (see
    /// `M3NativeSessionCommand.skippedOccurrenceID`); set only while one runs.
    private var startupSkippedOccurrenceID: UUID?
    /// The planned block a startup command leaves to the run's first
    /// reconcile (see `M3NativeSessionCommand.policyEntryOccurrenceID`).
    private var startupPolicyEntryOccurrenceID: UUID?

    /// Each startup command samples its own clock. Both can select a new
    /// actual interval, including when the first and second straddle a Rest.
    /// A skipped block in progress is not entered, so a skipped Rest does not
    /// hold the start back.
    private func performScheduledStartup(_ operation: M3NativeSessionOperation,
                                         following entry: M3FollowingWorkdayCoordinator.Entry?,
                                         skipping skipped: UUID?, enteringByPolicy entered: UUID?) throws -> Publication {
        guard binding.domain == "isolated" else { throw M3NativeSessionError.invalidAuthority }
        guard (skipped == nil && entered == nil) || entry == nil, skipped == nil || entered == nil else {
            throw M3NativeSessionError.invalidAuthority
        }
        startupSkippedOccurrenceID = skipped
        startupPolicyEntryOccurrenceID = entered
        defer { startupSkippedOccurrenceID = nil; startupPolicyEntryOccurrenceID = nil }
        return try guardedPerform(operation) { snapshot, reading in
            if let entry {
                try M3FollowingWorkdayCoordinator.qualify(entry, snapshot: snapshot, at: reading)
            } else {
                try M3FollowingWorkdayCoordinator.requireOutsideRest(snapshot, at: reading.wallTime, skipping: skipped ?? entered)
            }
        }
    }
    func transitionActual(_ intent: M3NativeActualIntent) throws -> Publication { try guardedPerform(.actual(intent)) }
    func advanceAutomaticBoundary() throws -> Publication { try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : isProtected ? .protectedEpisode(.reconcile) : .automaticBoundary) }
    func reconcileAskEpisode() throws -> Publication {
        try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : isProtected ? .protectedEpisode(.reconcile) : .askEpisode(.reconcile))
    }
    func pendingToken() throws -> M3NativePendingToken? {
        let publication = try currentPublication()
        guard let audit = try M3NativeReceiptAuthority.audit(publication.snapshot), let pending = try M3NativeAskEpisode.pending(publication.snapshot) else { return nil }
        return .init(pending, settingsGeneration: audit.context.settingsGeneration, policyGeneration: audit.context.policyGeneration)
    }
    func applyPendingAction(_ action: M3NativePendingAction) throws -> Publication { try guardedPerform(pendingActionOperation(action)) }
    private func pendingActionOperation(_ action: M3NativePendingAction) -> M3NativeSessionOperation {
        hasGlobalPolicy ? .globalEpisode(.action(action)) : isProtected ? .protectedEpisode(.action(action)) : .askEpisode(.action(action))
    }
    /// `applyPendingAction` with its durable write (the pre-write validation
    /// of the whole journal, the save and its sync) off the main thread. The
    /// command is decided and frozen here first, exactly as the synchronous
    /// path does, and the owner stays reserved (`executing`) until the write
    /// is acknowledged and published, so nothing else reaches the owner
    /// meanwhile. A failed write leaves the same frozen command for `retry`.
    func applyPendingActionOffMain(_ action: M3NativePendingAction) async throws -> Publication {
        guard !executing, !dispatching else { throw M3NativeSessionError.unsupportedMutation }
        executing = true; defer { executing = false }
        do {
            switch try prepare(pendingActionOperation(action), check: nil) {
            case let .published(publication): return publication
            case let .write(c, reading):
                let (write, actionGeneration) = beginWrite(c, current: reading)
                let flight = InFlightWrite(command: c, actionGeneration: actionGeneration)
                inFlight = flight
                defer { if inFlight === flight { inFlight = nil } }
                let receipt = await write.runOffMain(flight)
                return try finish(flight, receipt: receipt)
            }
        }
        catch M3NativeSessionError.handoffReached { throw M3NativeSessionError.handoffReached }
        catch { revokeProof(); throw error }
    }
    /// A write `applyPendingActionOffMain` has handed to its thread. Its
    /// outcome is kept so that whichever comes first, the awaiting caller or
    /// `settleWriteInFlight`, acknowledges it, and only once.
    fileprivate final class InFlightWrite: @unchecked Sendable {
        let command: M3NativeSessionCommand, actionGeneration: UInt64?
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var outcome: Result<M3NativeSessionReceipt, Error>?
        /// Set on the main actor once the outcome was acknowledged.
        var acknowledged: Result<Publication, Error>?
        init(command: M3NativeSessionCommand, actionGeneration: UInt64?) {
            self.command = command; self.actionGeneration = actionGeneration
        }
        func complete(_ value: Result<M3NativeSessionReceipt, Error>) {
            lock.withLock { outcome = value }
            done.signal()
        }
        func waitForOutcome() -> Result<M3NativeSessionReceipt, Error> {
            if let value = lock.withLock({ outcome }) { return value }
            done.wait()
            done.signal()
            return lock.withLock { outcome! }
        }
    }
    private var inFlight: InFlightWrite?
    private func finish(_ flight: InFlightWrite, receipt: Result<M3NativeSessionReceipt, Error>) throws -> Publication {
        if let acknowledged = flight.acknowledged { return try acknowledged.get() }
        let value = Result { try finishWrite(flight.command, receipt: receipt.get(),
                                             actionGeneration: flight.actionGeneration, allowDispatch: true) }
        flight.acknowledged = value
        return try value.get()
    }
    /// Whether a click's record is being written off the main thread.
    var writeInFlight: Bool { inFlight != nil }
    /// Waits on the main thread for a click's record being written off it,
    /// and acknowledges and publishes it now, exactly as the click would
    /// have. Afterwards this owner takes commands again, so a path that must
    /// act on the run at once (a presence change, Pause today, a calendar
    /// change, quitting) runs after the record, in order, as before the
    /// record left the main thread. The click's own caller later receives
    /// this same outcome. Nothing in flight: nothing to do.
    func settleWriteInFlight() {
        guard let flight = inFlight else { return }
        inFlight = nil
        do { _ = try finish(flight, receipt: flight.waitForOutcome()) } catch { revokeProof() }
        executing = false
    }
    func claimHeadsUp(_ token: M3NativeReminderToken) throws -> Publication { try guardedPerform(hasGlobalPolicy ? .globalEpisode(.headsUp(token)) : .askEpisode(.headsUp(token))) }
    func recordDeliveryResult(_ result: M3NativeDeliveryResult) throws -> Publication {
        guard !executing, !dispatching else { throw M3NativeSessionError.unsupportedMutation }
        let snapshot = try repository.loadSnapshot()
        if let audit = try M3NativeReceiptAuthority.audit(snapshot), audit.context.globalPolicy != nil {
            let observation = try askObservation(), now = observation.reading
            guard let claim = try M3NativeAskEpisode.claims(observation.snapshot).first(where: { $0.claimID == result.claimID }),
                  completedCallbacks.remove(result.claimID) != nil,
                  observation.audit.context.allows(claim, in: observation.snapshot),
                  now.wallTime >= claim.at, now.wallTime < claim.eligibleUntil,
                  claim.lifecycleEpoch == observation.audit.latest.lifecycleState?.epoch,
                  claim.lifecycleRegistrationID == observation.audit.latest.lifecycleState?.registration.id,
                  claim.channel != .started || claim.opening?.commitID == observation.audit.latest.command.frameID,
                  try M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest, at: now.wallTime, context: observation.audit.context) else { return try publish(receipt: nil) }
            return try guardedPerform(.globalEpisode(.deliveryResult(result)))
        }
        if let audit = try M3NativeReceiptAuthority.audit(snapshot), audit.context.effectiveProtection != nil {
            let observation = try automaticObservation(), now = observation.reading
            guard let claim = try M3NativeAskEpisode.claims(observation.snapshot).first(where: { $0.claimID == result.claimID }),
                  observation.audit.context.allows(claim, in: observation.snapshot),
                  now.wallTime >= claim.at, now.wallTime < claim.eligibleUntil,
                  claim.lifecycleEpoch == observation.audit.latest.lifecycleState?.epoch,
                  claim.lifecycleRegistrationID == observation.audit.latest.lifecycleState?.registration.id,
                  try M3NativeTemporalFrontier.current(observation.snapshot, prior: observation.audit.latest,
                    at: now.wallTime, context: observation.audit.context) else {
                completedCallbacks.remove(result.claimID); return try publish(receipt: nil)
            }
            guard completedCallbacks.remove(result.claimID) != nil else { throw M3NativeSessionError.unsupportedMutation }
            return try guardedPerform(.protectedEpisode(.deliveryResult(result)))
        }
        if let audit = try M3NativeReceiptAuthority.audit(snapshot), audit.latest.automaticProfile != nil {
            let observation = try automaticObservation(), now = observation.reading
            guard let claim = try M3NativeAskEpisode.claims(observation.snapshot).first(where: { $0.claimID == result.claimID }),
                  completedCallbacks.remove(result.claimID) != nil,
                  observation.audit.context.allows(claim, in: observation.snapshot),
                  now.wallTime >= claim.at, now.wallTime < claim.eligibleUntil,
                  claim.lifecycleEpoch == observation.audit.latest.lifecycleState?.epoch,
                  claim.lifecycleRegistrationID == observation.audit.latest.lifecycleState?.registration.id,
                  claim.channel != .started || claim.opening?.commitID == observation.audit.latest.command.frameID,
                  try M3NativeAutomaticEpisode.normalIsCurrent(observation.snapshot, at: now.wallTime, context: observation.audit.context) else { return try publish(receipt: nil) }
            return try guardedPerform(.automaticEpisode(.deliveryResult(result)))
        }
        guard completedCallbacks.remove(result.claimID) != nil else { throw M3NativeSessionError.unsupportedMutation }
        return try guardedPerform(.askEpisode(.deliveryResult(result)))
    }
    /// This attests orderly service closure only. No raw logout/shutdown reason
    /// is accepted until a reliable typed OS-hook producer is integrated.
    /// A scheduled-breaks run records its clean exit even after its calendar
    /// changed; every other command still refuses a changed calendar.
    func cleanClose() throws -> Publication { try binding.closingCalendar { try guardedPerform(.cleanExit) } }
    func retry() throws -> Publication {
        guard !executing, !dispatching else { throw M3NativeSessionError.unsupportedMutation }
        executing = true; defer { executing = false }
        guard let c = unacknowledgedCommand else { throw M3NativeSessionError.unsupportedMutation }
        revokeProof()
        if c.operation == .cleanExit { return try binding.closingCalendar { try apply(c, current: read()) } }
        return try apply(c, current: read())
    }
    /// The instant the planner app hands this run off: a changed plan takes
    /// over at the end of the Rest in progress. From there the run acts on
    /// nothing: a fresh command whose own reading has reached it is refused
    /// before it is built (no packet, no write, the proof kept), except the
    /// clean exit, which closes the Rest at that end, and a lifecycle command
    /// that only records leaving. A frozen packet keeps its exact retry. It
    /// only moves later, when that Rest is extended. A close planned at a
    /// changed workday's end inside the Rest is `following` that end instead:
    /// when the end is moved again, earlier too, the run is handed off there.
    private(set) var handoffAt: Date?
    func handOff(at instant: Date, following: Bool = false) {
        guard following || (handoffAt.map({ instant > $0 }) ?? true) else { return }
        handoffAt = instant
    }
    private func requireBeforeHandoff(_ reading: ClockReading) throws {
        if let handoffAt, reading.wallTime >= handoffAt { throw M3NativeSessionError.handoffReached }
    }
    private func read() -> ClockReading {
        #if DEBUG
        if let testClock { return testClock() }
        #endif
        return readOwnerClock()
    }
    private func revokeProof() { proofEpoch.revoke(); proof = nil }
    /// Exhaustion removes process permission, never the immutable pending packet
    /// or the retained source needed to acknowledge an already durable receipt.
    func withholdExecutionForCoverage() {
        revokeProof(); deliveryGeneration &+= 1
        freshAutomaticACKCommitID = nil; startedAcceptCommitID = nil
        eligibleClaims.removeAll(); completedCallbacks.removeAll()
    }
    private typealias OperationCheck = (M3DataSnapshot, ClockReading) throws -> Void
    private func guardedPerform(_ operation: M3NativeSessionOperation, check: OperationCheck? = nil) throws -> Publication {
        guard !executing, !dispatching else { throw M3NativeSessionError.unsupportedMutation }
        executing = true; defer { executing = false }
        do { return try perform(operation, check: check) }
        catch M3NativeSessionError.handoffReached { throw M3NativeSessionError.handoffReached }
        catch { revokeProof(); throw error }
    }
    struct ReconciliationSchedule {
        let reading: ClockReading
        let wake: M3NativeAskWake
    }
    /// A narrow non-execution scheduling qualification. It cannot publish a
    /// normal proof, perform an action, issue delivery, or authorize a write.
    func reconciliationSchedule(generation: UInt64) throws -> ReconciliationSchedule? {
        guard !executing, !dispatching, unacknowledgedCommand == nil else { throw M3NativeSessionError.invalidAuthority }
        executing = true; defer { executing = false }
        try binding.require(repository)
        let snapshot = try repository.sampleNativeRecoveryAuthority().snapshot
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), audit.origin.root == binding.root,
              audit.origin.domain == binding.domain, audit.origin.executorScope == binding.executorScope,
              (audit.context.globalPolicy != nil || audit.latest.askProfile == M3NativeAskEpisode.profile), audit.latest.marker.state == .running,
              audit.latest.marker.sessionID == ownedSessionID, audit.latest.command.process == binding.process,
              let state = audit.latest.lifecycleState, let source = lifecycleSource,
              let lease = source.normalLease(for: state) else { throw M3NativeSessionError.invalidAuthority }
        let reading = read()
        guard M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
              reading.wallTime < audit.origin.coverage.endsAt,
              reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
              reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds,
              lease.admits(state), try !M3NativeAskEpisode.normalIsCurrent(snapshot, at: reading.wallTime, context: audit.context),
              let at = try M3NativeAskEpisode.continuingReconciliationEdge(snapshot, at: reading.wallTime, context: audit.context),
              at > reading.wallTime else { throw M3NativeSessionError.invalidAuthority }
        return .init(reading: reading, wake: .init(generation: generation, commitID: audit.latest.command.frameID,
            at: at, kind: .structural, reminder: nil, expectedPolicyGeneration: audit.context.policyGeneration))
    }
    func currentPublication() throws -> Publication {
        guard !executing, !dispatching else { throw M3NativeSessionError.invalidAuthority }
        executing = true; defer { executing = false }
        return try qualifiedPublication()
    }
    /// `fence` is the delivery generation a dispatch sampled before it
    /// qualified. A fence that runs during qualification (a producer stop or a
    /// coverage withhold) revokes the proof. Only a proof check that fails after
    /// such a fence becomes a proofless publication, which dispatch reports as a
    /// quiet "not dispatched".
    ///
    /// Which wins depends on whose reading the fence coincides with:
    /// - The owner's own `read()` below: its reading guards run before the
    ///   requalification, so a bad reading (past horizon, foreign scope,
    ///   regressed continuous time) throws even after a fence.
    /// - The proof's own admission reading: `admission` folds a revoked epoch
    ///   and a bad reading into one `false`, so the fence wins and a stop that
    ///   coincides with a bad proof reading is the quiet refusal.
    /// The second case is reachable only through the DEBUG held clock. In
    /// Release the proof clock is `SystemClockSource`, which runs no callback.
    private func qualifiedPublication(fence: UInt64? = nil) throws -> Publication {
        do {
            let fenced = { fence.map { $0 != self.deliveryGeneration } == true }
            let snapshot = try repository.loadSnapshot()
            guard let audit = try M3NativeReceiptAuthority.audit(snapshot) else { throw M3NativeSessionError.invalidAuthority }
            if let state = audit.latest.lifecycleState, state.mode != .interactive {
                try binding.require(repository)
                guard audit.latest.marker.sessionID == ownedSessionID, audit.latest.command.process == binding.process,
                      lifecycleSource?.registration == state.registration else { throw M3NativeSessionError.invalidAuthority }
            } else {
                guard let proof, try proof.admits(snapshot: snapshot, storeURL: repository.storeURL) else {
                    guard fenced() else { throw M3NativeSessionError.invalidAuthority }
                    revokeProof()
                    return .init(snapshot: snapshot, proof: nil, receipt: nil, coverageExhausted: false, lifecycleState: audit.latest.lifecycleState)
                }
            }
            let reading = read()
            guard M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
                  reading.wallTime <= audit.origin.coverage.endsAt else { throw M3NativeSessionError.missingCoverage }
            guard reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
                  reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds else {
                throw M3NativeSessionError.invalidAuthority
            }
            // A source delivery during read() can invalidate the retained
            // lease. Requalify after that read without consuming facts or
            // replacing the capability. Noninteractive state is diagnostic.
            let currentProof: M3NativeRunningProof?
            if audit.latest.lifecycleState.map({ $0.mode != .interactive }) == true {
                revokeProof(); currentProof = nil
            } else {
                if let retained = proof, try retained.admits(snapshot: snapshot, storeURL: repository.storeURL) {
                    currentProof = retained
                } else {
                    guard fenced() else { throw M3NativeSessionError.invalidAuthority }
                    revokeProof(); currentProof = nil
                }
            }
            // At the exact horizon edge, retain only the existing capability
            // long enough for Source to request its terminal close. This read
            // does not issue a new live capability at an exhausted horizon.
            return .init(snapshot: snapshot, proof: currentProof, receipt: nil,
                coverageExhausted: audit.latest.lifecycleState != nil && reading.wallTime == audit.origin.coverage.endsAt,
                lifecycleState: audit.latest.lifecycleState)
        } catch { revokeProof(); throw error }
    }
    func protectedSettingsVersion() throws -> M3NativeProtectedSettingsVersion {
        let snapshot = try repository.loadSnapshot()
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), let bytes = snapshot.runtime?.configuration else { throw M3NativeSessionError.invalidAuthority }
        let configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, bytes)
        return .init(configurationRevision: configuration.revision, configurationDigest: M3NativeWire.digest(bytes), settingsGeneration: audit.context.settingsGeneration)
    }
    func validateProtectedSettings(_ change: M3NativeProtectedSettingsChange) throws -> M3NativeProtectedSettingsVersion? {
        guard !executing, !dispatching, unacknowledgedCommand == nil,
              change.baselineConfiguration == nil else { throw M3NativeSessionError.expiredCommand }
        try binding.require(repository)
        let snapshot = try repository.loadSnapshot()
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), let bytes = snapshot.runtime?.configuration,
              settingsAdmission != nil, producerAttachment != nil else { throw M3NativeSessionError.invalidAuthority }
        _ = try M3NativeProtectedSettings.mode(audit.origin, prior: audit.latest)
        if try M3NativeProtectedSettings.successor(change, configuration: bytes, generation: audit.context.settingsGeneration) == nil {
            return .init(configurationRevision: change.expectedConfigurationRevision,
                configurationDigest: change.expectedConfigurationDigest, settingsGeneration: change.expectedSettingsGeneration)
        }
        return nil
    }
    func changeProtectedSettings(_ draft: M3NativeProtectedSettingsChange) throws -> M3NativeProtectedSettingsResult {
        if let unchanged = try validateProtectedSettings(draft) { return .unchanged(unchanged) }
        guard let settingsAdmission, let frontmostSource, let lifecycleSource else { throw M3NativeSessionError.invalidAuthority }
        executing = true; defer { executing = false }
        try binding.require(repository)
        let snapshot = try repository.sampleNativeRecoveryAuthority().snapshot
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), let bytes = snapshot.runtime?.configuration,
              audit.latest.marker.state == .running, audit.latest.marker.sessionID == ownedSessionID,
              audit.latest.command.process == binding.process,
              lifecycleSource.registration == audit.latest.lifecycleState?.registration else { throw M3NativeSessionError.invalidAuthority }
        let lifetime = settingsOwnerEpoch.sample()
        let request = try lifecycleSource.freeze(includeFacts: true)
        let reading = read()
        try requireBeforeHandoff(reading)
        try binding.require(repository)
        guard lifetime == settingsOwnerEpoch.sample(), producerAttachment != nil,
              M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
              reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
              reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds else { throw M3NativeSessionError.invalidAuthority }
        if reading.wallTime > audit.origin.coverage.endsAt {
            withholdExecutionForCoverage()
            throw M3NativeSessionError.missingCoverage
        }
        if reading.wallTime >= audit.origin.coverage.endsAt
            || (M3NativeAskEpisode.current(snapshot)?.workdaySnapshot.map { reading.wallTime >= $0.endsAt } ?? false)
            || audit.context.restTrackingEnded(snapshot, at: reading.wallTime, coverage: audit.origin.coverage)
            // R2-F2-N3: the same global boundary as changeExecutionPolicy,
            // before a handover is staged or a settings command frozen.
            || audit.context.globalTrackingEnded(snapshot, at: reading.wallTime) {
            // Only owed work uses the ordinary path and its genuine fresh
            // reading. An already completed terminal prefix needs no new root.
            let boundary = try M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            let pending = try M3NativeAskEpisode.pending(snapshot)
            if boundary.map({ $0 <= reading.wallTime }) == true || pending?.status == .awaitingDecision {
                executing = false
                _ = try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : isProtected ? .protectedEpisode(.reconcile) : audit.latest.askProfile != nil ? .askEpisode(.reconcile) : .automaticEpisode(.reconcile))
            }
            withholdExecutionForCoverage()
            throw M3NativeSessionError.missingCoverage
        }
        guard let after = try M3NativeProtectedSettings.successor(draft, configuration: bytes, generation: audit.context.settingsGeneration) else { throw M3NativeSessionError.expiredCommand }
        let mode = try M3NativeProtectedSettings.mode(audit.origin, prior: audit.latest)
        let operationID = UUID()
        let next = try M3NativeEffectiveProtectedAuthority(origin: audit.origin, configuration: after, mode: mode, generation: operationID)
        var change = draft
        if !audit.context.hasAuthoredConfiguration { change.baselineConfiguration = bytes }
        let staged = try frontmostSource.stageSettings(operationID: operationID, reading: reading,
            successor: next, adopting: audit.context.effectiveProtection == nil)
        var command = try M3NativeSessionCommand(operationID: operationID, operation: .protectedSettings(change), binding: binding,
            reading: reading, snapshot: snapshot, audit: audit, lifecycleRequest: request,
            protectedEnrollment: audit.origin.protectedEnrollment, frontmostRequest: staged.0)
        command.settingsHandover = staged.1
        unacknowledgedCommand = command; revokeProof()
        try settingsAdmission.freeze(operationID: operationID)
        let publication = try apply(command, current: reading, allowDispatch: true)
        return .changed(publication)
    }
    func executionPolicyVersion() throws -> M3NativeExecutionPolicyVersion {
        let snapshot = try repository.loadSnapshot()
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), let bytes = snapshot.runtime?.configuration else { throw M3NativeSessionError.invalidAuthority }
        let configuration = try M3NativeWire.decode(GentleLoopConfiguration.self, bytes)
        return .init(configurationRevision: configuration.revision, configurationDigest: M3NativeWire.digest(bytes),
            policyGeneration: audit.context.policyGeneration, settingsGeneration: audit.context.settingsGeneration, savedPolicy: configuration.executionPolicy)
    }
    func validateExecutionPolicy(_ draft: M3NativeExecutionPolicyChange) throws -> M3NativeExecutionPolicyVersion? {
        guard !executing, !dispatching, unacknowledgedCommand == nil, draft.baselineConfiguration == nil else { throw M3NativeSessionError.expiredCommand }
        try binding.require(repository)
        let snapshot = try repository.loadSnapshot()
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), let bytes = snapshot.runtime?.configuration,
              policyAdmission != nil, producerAttachment != nil else { throw M3NativeSessionError.invalidAuthority }
        if try M3NativeExecutionPolicy.successor(draft, configuration: bytes, context: audit.context) == nil {
            return try executionPolicyVersion()
        }
        return nil
    }
    func changeExecutionPolicy(_ draft: M3NativeExecutionPolicyChange) throws -> M3NativeExecutionPolicyResult {
        if let unchanged = try validateExecutionPolicy(draft) { return .unchanged(unchanged) }
        guard let policyAdmission, let lifecycleSource else { throw M3NativeSessionError.invalidAuthority }
        executing = true; defer { executing = false }
        try binding.require(repository)
        let snapshot = try repository.sampleNativeRecoveryAuthority().snapshot
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), let bytes = snapshot.runtime?.configuration,
              audit.latest.marker.state == .running, audit.latest.marker.sessionID == ownedSessionID,
              audit.latest.command.process == binding.process,
              lifecycleSource.registration == audit.latest.lifecycleState?.registration else { throw M3NativeSessionError.invalidAuthority }
        let lifetime = settingsOwnerEpoch.sample()
        func fence() {
            revokeProof(); deliveryGeneration &+= 1
            eligibleClaims.removeAll(); completedCallbacks.removeAll(); freshAutomaticACKCommitID = nil; startedAcceptCommitID = nil
        }
        // Refused before the proof is revoked, so the run can still close at
        // its handoff, and on the command's own reading: an earlier reading
        // of its own could pass just before the handoff, revoke the proof,
        // and leave this one to be refused at it. The freeze is a copy.
        let lifecycle: M3NativeLifecycleRequest, reading: ClockReading
        do {
            lifecycle = try lifecycleSource.freeze(includeFacts: true)
            reading = read()
            try requireBeforeHandoff(reading)
        } catch M3NativeSessionError.handoffReached { throw M3NativeSessionError.handoffReached }
        catch { fence(); throw error }
        fence()
        try binding.require(repository)
        guard lifetime == settingsOwnerEpoch.sample(), producerAttachment != nil,
              M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
              reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
              reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds else { throw M3NativeSessionError.invalidAuthority }
        if reading.wallTime > audit.origin.coverage.endsAt {
            withholdExecutionForCoverage(); throw M3NativeSessionError.missingCoverage
        }
        if reading.wallTime >= audit.origin.coverage.endsAt
            || (M3NativeAskEpisode.current(snapshot)?.workdaySnapshot.map { reading.wallTime >= $0.endsAt } ?? false)
            || audit.context.globalTrackingEnded(snapshot, at: reading.wallTime) {
            let boundary = try M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            if try (boundary.map({ $0 <= reading.wallTime }) == true || M3NativeAskEpisode.pending(snapshot)?.status == .awaitingDecision) {
                executing = false
                _ = try guardedPerform(hasGlobalPolicy ? .globalEpisode(.reconcile) : isProtected ? .protectedEpisode(.reconcile) : audit.latest.askProfile != nil ? .askEpisode(.reconcile) : .automaticEpisode(.reconcile))
            }
            withholdExecutionForCoverage(); throw M3NativeSessionError.missingCoverage
        }
        _ = try M3NativeExecutionPolicy.successor(draft, configuration: bytes, context: audit.context)
        let frontmost: M3NativeFrontmostRequest?
        if audit.context.effectiveProtection != nil {
            guard let frontmostSource else { throw M3NativeSessionError.invalidAuthority }
            frontmost = try frontmostSource.freeze(includeFacts: true, sampleAt: reading)
        } else { frontmost = nil }
        var change = draft
        if !audit.context.hasAuthoredConfiguration { change.baselineConfiguration = bytes }
        let command = try M3NativeSessionCommand(operationID: UUID(), operation: .executionPolicy(change), binding: binding,
            reading: reading, snapshot: snapshot, audit: audit, lifecycleRequest: lifecycle,
            protectedEnrollment: audit.origin.protectedEnrollment, frontmostRequest: frontmost)
        guard lifetime == settingsOwnerEpoch.sample(), producerAttachment != nil else { throw M3NativeSessionError.invalidAuthority }
        unacknowledgedCommand = command
        try policyAdmission.freeze(command)
        return .changed(try apply(command, current: reading))
    }
    func reconcileGlobalEpisode() throws -> Publication { try guardedPerform(.globalEpisode(.reconcile)) }

    private func perform(_ operation: M3NativeSessionOperation, check: OperationCheck?) throws -> Publication {
        switch try prepare(operation, check: check) {
        case let .published(publication): return publication
        case let .write(c, reading): return try apply(c, current: reading, allowDispatch: true)
        }
    }
    /// What `perform` decided before its durable write: a publication with no
    /// write, or the command it froze (`unacknowledgedCommand`) and its reading.
    private enum Prepared {
        case published(Publication)
        case write(M3NativeSessionCommand, ClockReading)
    }
    private func prepare(_ operation: M3NativeSessionOperation, check: OperationCheck?) throws -> Prepared {
        let automaticGeneration: UInt64?
        if case .globalEpisode = operation { automaticGeneration = deliveryGeneration }
        else if case .automaticEpisode = operation { automaticGeneration = deliveryGeneration }
        else if case .protectedEpisode = operation { automaticGeneration = deliveryGeneration }
        else if case .askEpisode(.restAction) = operation { automaticGeneration = deliveryGeneration } else { automaticGeneration = nil }
        guard unacknowledgedCommand == nil else { throw M3NativeSessionError.expiredCommand }
        try binding.require(repository)
        let snapshot = try repository.loadSnapshot()
        let audit = try M3NativeReceiptAuthority.audit(snapshot)
        let protectedOperation: Bool
        if case .protectedEpisode = operation { protectedOperation = true } else { protectedOperation = false }
        let globalOperation = operation.isGlobalRuntime
        if operation == .askEpisode(.reconcile) || operation == .automaticEpisode(.reconcile) || protectedOperation || globalOperation {
            // A separately typed fresh source qualification may reconcile owed
            // structure after an ordinary publication has expired. No old proof.
            guard let audit, audit.latest.marker.state == .running,
                  audit.latest.marker.sessionID == ownedSessionID,
                  audit.latest.command.process == binding.process,
                  lifecycleSource?.registration == audit.latest.lifecycleState?.registration else {
                throw M3NativeSessionError.invalidAuthority
            }
        } else if operation != .beginOrRecover && operation != .lifecycle {
            guard let proof, try operation == .cleanExit
                    ? proof.admitsCleanExit(snapshot: snapshot, storeURL: repository.storeURL)
                    : proof.admits(snapshot: snapshot, storeURL: repository.storeURL) else {
                self.proof = nil; throw M3NativeSessionError.invalidAuthority
            }
        } else if let proof, try proof.admits(snapshot: snapshot, storeURL: repository.storeURL) {
            return .published(try qualifiedPublication())
        }
        if operation == .beginOrRecover && audit?.latest.lifecycleState != nil {
            throw M3NativeSessionError.invalidAuthority
        }
        if globalOperation, let audit {
            switch operation {
            case let .globalEpisode(.action(action)):
                guard let pending = try M3NativeAskEpisode.pending(snapshot),
                      action.token == M3NativePendingToken(pending, settingsGeneration: audit.context.settingsGeneration, policyGeneration: audit.context.policyGeneration) else { throw M3NativeSessionError.expiredCommand }
            case let .globalEpisode(.restAction(action)):
                guard action.token == M3NativeAskEpisode.restToken(snapshot, context: audit.context) else { throw M3NativeSessionError.expiredCommand }
            case let .globalEpisode(.restNow(token)):
                guard let episode = audit.context.protection?.episode,
                      token == M3NativeProtectedToken(episode, settingsGeneration: audit.context.settingsGeneration, policyGeneration: audit.context.policyGeneration) else { throw M3NativeSessionError.expiredCommand }
            case let .globalEpisode(.headsUp(token)):
                guard token.expectedPolicyGeneration == audit.context.policyGeneration,
                      token.expectedSettingsGeneration == audit.context.settingsGeneration,
                      token.commitID == audit.latest.command.frameID else { throw M3NativeSessionError.expiredCommand }
            default: break
            }
        }
        let lifecycleRequest: M3NativeLifecycleRequest?
        if operation == .lifecycle || audit?.latest.lifecycleState != nil {
            guard let lifecycleSource else { throw M3NativeSessionError.invalidAuthority }
            lifecycleRequest = try lifecycleSource.freeze(includeFacts: operation == .lifecycle)
        } else { lifecycleRequest = nil }
        // K9 (claim-read qualification): the lifecycle source and lease a
        // fresh global heads-up is admitted against are taken before its one
        // read, as in qualifiedObservation, and checked again after it.
        let headsUpSource: M3NativeLifecycleSource?, headsUpLease: M3NativeLifecycleLease?
        if case .globalEpisode(.headsUp) = operation, let state = audit?.latest.lifecycleState {
            headsUpSource = lifecycleSource; headsUpLease = lifecycleSource?.normalLease(for: state)
        } else { headsUpSource = nil; headsUpLease = nil }
        let reading = read()
        // Nothing stateful has happened yet: the lifecycle freeze above is a
        // copy. A lifecycle command whose last fact is not a confirmed return
        // only records leaving and enters nothing, so it is still recorded.
        let entersNothing = operation == .lifecycle
            && lifecycleRequest.map { !$0.facts.isEmpty && $0.facts.last?.interactivity != .confirmed } == true
        if operation != .cleanExit, !entersNothing { try requireBeforeHandoff(reading) }
        try check?(snapshot, reading)
        // R2-F2-N2: a fresh manual command after the completed global tracking
        // end is the terminal refusal, before a command is constructed or
        // frozen. The other global actions are fenced above by their tokens;
        // retry() never reaches here, so frozen packets keep their exact retry.
        if case .globalEpisode(.manual) = operation, let audit, audit.context.globalTrackingEnded(snapshot, at: reading.wallTime) {
            withholdExecutionForCoverage(); throw M3NativeSessionError.missingCoverage
        }
        // R2-F2-C5 (J1), C6 (K1): a fresh global lifecycle or reconcile
        // command whose own reading is past the coverage horizon is the
        // terminal refusal, before a command is constructed or frozen: the
        // derive's own rule (reading <= coverage.endsAt) on this reading, so
        // exactly the horizon is still admitted. The lifecycle freeze above is
        // a copy; the facts stay queued. retry() never reaches here. Legacy
        // lineages are unchanged.
        if operation == .lifecycle || operation == .globalEpisode(.reconcile), let audit, audit.context.globalPolicy != nil,
           reading.wallTime > audit.origin.coverage.endsAt {
            withholdExecutionForCoverage(); throw M3NativeSessionError.missingCoverage
        }
        // K9: a fresh global heads-up is refused on its own reading before a
        // command is constructed or frozen. That one reading is qualified
        // first, with qualifiedObservation's checks: binding, a valid reading
        // at or after the checkpoint, the same continuous-clock scope, no
        // continuous regression, the same lifecycle source with its lease
        // still admitting after the read, and, when protection applies, the
        // frontmost lease. Any failure is a no-packet invalidAuthority, so the
        // producer blocks and a later valid reconcile can go on. Only then
        // does the reading decide: past the coverage horizon it is the
        // terminal refusal (C5/C6); outside the builder's reminder window
        // (headsUpAt <= now < startsAt) it is a no-packet expiredCommand, so a
        // late reading only skips the reminder. No second read. retry() never
        // reaches here, so a really frozen packet keeps its exact retry.
        if case let .globalEpisode(.headsUp(token)) = operation, let audit {
            try binding.require(repository)
            guard M3NativeWire.valid(reading), reading.wallTime >= audit.latest.checkpoint.at,
                  reading.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID,
                  reading.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds,
                  let state = audit.latest.lifecycleState, let source = headsUpSource, lifecycleSource === source,
                  source.registration == state.registration, headsUpLease?.admits(state) == true else { throw M3NativeSessionError.invalidAuthority }
            if audit.context.effectiveProtection != nil {
                guard let protected = audit.context.protection, !protected.waiting, let front = protected.source,
                      frontmostSource?.lease(for: front)?.admits(front) == true else { throw M3NativeSessionError.invalidAuthority }
            }
            if reading.wallTime > audit.origin.coverage.endsAt { withholdExecutionForCoverage(); throw M3NativeSessionError.missingCoverage }
            guard token.headsUpAt <= reading.wallTime, reading.wallTime < token.startsAt else { throw M3NativeSessionError.expiredCommand }
        }
        let enrollment = audit?.origin.protectedEnrollment ?? protectedAdmission?.enrollment
        let includesFrontmostFacts: Bool
        switch operation {
        case .protectedEpisode(.observe), .protectedEpisode(.reconcile), .globalEpisode(.reconcile), .lifecycle: includesFrontmostFacts = true
        default: includesFrontmostFacts = false
        }
        let frontmostRequest: M3NativeFrontmostRequest?
        if audit?.context.effectiveProtection != nil, let source = frontmostSource {
            frontmostRequest = try source.freeze(includeFacts: includesFrontmostFacts,
                sampleAt: (protectedOperation || globalOperation) && includesFrontmostFacts ? reading : nil)
        } else { frontmostRequest = nil }
        if let audit, (audit.latest.askProfile != nil || audit.latest.automaticProfile != nil), operation != .lifecycle, operation != .beginOrRecover,
           operation != .askEpisode(.reconcile), operation != .automaticEpisode(.reconcile), operation != .globalEpisode(.reconcile), !protectedOperation,
           try !M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: reading.wallTime, context: audit.context) {
            throw M3NativeSessionError.expiredCommand
        }
        if let automaticGeneration {
            try binding.require(repository)
            guard deliveryGeneration == automaticGeneration, let state = audit?.latest.lifecycleState,
                  lifecycleSource?.normalLease(for: state)?.admits(state) == true else { throw M3NativeSessionError.invalidAuthority }
        }
        if M3NativeAskRestAction.from(operation) != nil {
            guard producerAttachment?.automatic == false || hasGlobalPolicy else { throw M3NativeSessionError.invalidAuthority }
        }
        if case .automaticEpisode(.extendRest) = operation {
            guard producerAttachment?.automatic == true else { throw M3NativeSessionError.invalidAuthority }
        }
        if case let .automaticEpisode(.deliveryResult(result)) = operation, let audit {
            try binding.require(repository)
            guard let claim = try M3NativeAskEpisode.claims(snapshot).first(where: { $0.claimID == result.claimID }),
                  audit.context.allows(claim, in: snapshot), reading.wallTime >= claim.at, reading.wallTime < claim.eligibleUntil,
                  let state = audit.latest.lifecycleState, lifecycleSource?.normalLease(for: state)?.admits(state) == true,
                  claim.lifecycleEpoch == state.epoch, claim.lifecycleRegistrationID == state.registration.id else { return .published(try publish(receipt: nil)) }
        }
        if case .actual = operation, try M3NativeAskEpisode.pending(snapshot)?.status == .awaitingDecision {
            throw M3NativeSessionError.unsupportedMutation
        }
        var c = try M3NativeSessionCommand(operationID: audit == nil ? (enrollment?.originOperationID ?? UUID()) : UUID(), operation: operation, binding: binding,
            reading: reading, snapshot: snapshot, audit: audit, lifecycleRequest: lifecycleRequest, protectedEnrollment: enrollment, frontmostRequest: frontmostRequest)
        if operation == .beginOrRecover || c.isLifecycleBaseline {
            c.skippedOccurrenceID = startupSkippedOccurrenceID
            c.skipHoldsAcrossReturns = startupSkippedOccurrenceID == nil ? nil : true
            c.policyEntryOccurrenceID = startupPolicyEntryOccurrenceID
        }
        var preview: CommitPreview?
        if case let .globalEpisode(op) = operation, let audit {
            do {
                let value = try M3NativeGlobalEpisode.derive(op, command: c, origin: audit.origin, before: snapshot, prior: audit.latest, context: audit.context)
                if value.owners.isEmpty { return .published(try publish(receipt: nil)) }
                if commitPreviewObserver != nil {
                    let after = M3NativeAskEpisode.current(value.snapshot)
                    preview = .init(reading: reading, before: M3NativeAskEpisode.current(snapshot), after: after,
                        occurrence: after?.plannedOccurrenceID.flatMap { id in value.snapshot.plannedOccurrences.first { $0.occurrenceID == id } },
                        recoveryRestExecutionID: value.effects.recoveryRestExecutionID)
                }
            } catch { unacknowledgedCommand = c; revokeProof(); throw error }
        }
        if case let .protectedEpisode(op) = operation, let audit {
            do {
                let value = try M3NativeProtectedRest.derive(op, command: c, origin: audit.origin,
                    before: snapshot, prior: audit.latest, context: audit.context)
                if value.owners.isEmpty { return .published(try publish(receipt: nil)) }
            } catch { unacknowledgedCommand = c; revokeProof(); throw error }
        }
        if operation == .askEpisode(.reconcile), let audit {
            do {
                let value = try M3NativeAskEpisode.derive(.reconcile, command: c, origin: audit.origin,
                    before: snapshot, prior: audit.latest, context: audit.context)
                if value.revisionOwners.isEmpty {
                    // A source-qualified refresh issues no journal frame or
                    // periodic write. publish independently samples authority.
                    return .published(try publish(receipt: nil))
                }
            } catch {
                // An unsupported batch still freezes its original identities.
                unacknowledgedCommand = c; revokeProof(); throw error
            }
        }
        if operation == .automaticEpisode(.reconcile), let audit {
            do {
                let value = try M3NativeAutomaticEpisode.derive(.reconcile, command: c, origin: audit.origin, before: snapshot, prior: audit.latest, context: audit.context)
                if value.revisionOwners.isEmpty { return .published(try publish(receipt: nil)) }
            } catch { unacknowledgedCommand = c; revokeProof(); throw error }
        }
        unacknowledgedCommand = c; revokeProof()
        if let preview { commitPreviewObserver?(preview) }
        return .write(c, reading)
    }
    private func apply(_ c: M3NativeSessionCommand, current: ClockReading, allowDispatch: Bool = false) throws -> Publication {
        let (write, actionGeneration) = beginWrite(c, current: current)
        return try finishWrite(c, receipt: write.run(), actionGeneration: actionGeneration, allowDispatch: allowDispatch)
    }
    /// The repository's durable write of one frozen command, with the
    /// admissions taken for it on the main actor. The repository serializes
    /// it on its own context and authority lock, and every admission checks
    /// its source under that source's lock, so it may run on any thread.
    private struct DurableWrite: @unchecked Sendable {
        let repository: CoreDataM3DataRepository, binding: M3NativeExecutorBinding
        let command: M3NativeSessionCommand, current: ClockReading
        let lifecycle: M3NativeLifecycleAdmission?, protected: M3NativeProtectedAdmission?
        let frontmost: M3NativeFrontmostAdmission?, settings: M3NativeProtectedSettingsAdmission?
        let handover: M3NativeProtectedHandoverAdmission?, policy: M3NativeExecutionPolicyAdmission?
        func run() throws -> M3NativeSessionReceipt {
            try write()
        }
        private func write() throws -> M3NativeSessionReceipt {
            try repository.applyNativeSession(command, binding: binding, currentReading: current, lifecycleAdmission: lifecycle,
                protectedAdmission: protected, frontmostAdmission: frontmost, settingsAdmission: settings,
                handoverAdmission: handover, policyAdmission: policy)
        }
        /// The same write on its own thread: the main thread stays free while
        /// it validates the whole journal, saves and syncs. The validation
        /// recurses deeply, past a dispatch worker's 512 KB stack, so the
        /// thread gets the main thread's 8 MB, doubled for margin. The write is
        /// counted and its thread started in one step on the main actor, so
        /// nothing that waits for writes can stand between the two.
        @MainActor fileprivate func runOffMain(_ flight: InFlightWrite) async -> Result<M3NativeSessionReceipt, Error> {
            #if DEBUG
            let probe = M3NativeReceiptAuthority.auditProbeForTesting
            #endif
            return await withCheckedContinuation { continuation in
                let thread = Thread {
                    #if DEBUG
                    let outcome = Result { try StorageOffMainWrite.perform { try M3NativeReceiptAuthority.$auditProbeForTesting.withValue(probe) { try write() } } }
                    #else
                    let outcome = Result { try StorageOffMainWrite.perform { try write() } }
                    #endif
                    flight.complete(outcome)
                    continuation.resume(returning: outcome)
                }
                thread.name = "com.gentleloop.durable-write"
                thread.stackSize = 16 << 20
                thread.qualityOfService = .userInitiated
                StorageOffMainWrite.begin()
                thread.start()
            }
        }
    }
    private func beginWrite(_ c: M3NativeSessionCommand, current: ClockReading) -> (DurableWrite, UInt64?) {
        proof = nil
        let actionGeneration = M3NativeAskRestAction.from(c.operation) == nil && !c.isAuthoredSettings && !c.isGlobalEpisode ? nil : deliveryGeneration
        return (.init(repository: repository, binding: binding, command: c, current: current,
            lifecycle: c.lifecycleRequest.flatMap { lifecycleSource?.admission(for: $0) }, protected: protectedAdmission,
            frontmost: c.frontmostRequest.flatMap { frontmostSource?.admission(for: $0) }, settings: settingsAdmission,
            handover: c.settingsHandover.flatMap { frontmostSource?.settingsAdmission(for: $0) }, policy: policyAdmission),
            actionGeneration)
    }
    private func finishWrite(_ c: M3NativeSessionCommand, receipt: M3NativeSessionReceipt,
                             actionGeneration: UInt64?, allowDispatch: Bool) throws -> Publication {
        commitPersistedObserver?(receipt.commitID)
        lifecycleSource?.acknowledge(c, receipt: receipt)
        frontmostSource?.acknowledge(c, receipt: receipt)
        settingsAdmission?.acknowledge(operationID: c.operationID)
        policyAdmission?.acknowledge(c.operationID)
        // Clear pending only after the durable ACK. Publication always samples
        // current authority, even when this was an old exact receipt replay.
        unacknowledgedCommand = nil
        ownedSessionID = receipt.sessionID
        let acknowledgedSnapshot = try repository.loadSnapshot()
        if let audit = try M3NativeReceiptAuthority.audit(acknowledgedSnapshot) {
            let claims = try M3NativeAskEpisode.claims(acknowledgedSnapshot)
            let fenced = Set(claims.filter { !audit.context.allows($0, in: acknowledgedSnapshot) }.map(\.claimID))
            eligibleClaims.subtract(fenced); completedCallbacks.subtract(fenced)
        }
        if allowDispatch, actionGeneration == nil || (actionGeneration == deliveryGeneration && producerAttachment != nil) {
            if receipt.effects.runtimeEvents.contains(where: { event in
                event.payload.flatMap { try? M3NativeWire.decode(M3NativeDeliveryClaim.self, $0) }?.channel == .started
            }) { freshAutomaticACKCommitID = receipt.commitID }
            for event in receipt.effects.runtimeEvents where event.kind == M3NativeDeliveryClaim.eventKind {
                eligibleClaims.insert(event.eventID)
            }
        }
        return try publish(receipt: receipt, expectedDeliveryGeneration: actionGeneration, freshEffects: allowDispatch)
    }
    private func proofClock() -> @MainActor () -> ClockReading {
        #if DEBUG
        if let testClock { return testClock }
        #endif
        return readOwnerClock
    }

    /// Only a just-ACKed claim in this owner can be consumed. Replay and reopen
    /// never populate eligibility. Consumption precedes every external callback.
    func dispatchForRecording(_ claimID: UUID, body: (M3NativeDeliveryClaim) -> Void) throws -> Bool {
        guard !executing, !dispatching else { throw M3NativeSessionError.unsupportedMutation }
        guard eligibleClaims.remove(claimID) != nil else { return false }
        let deliveryGeneration = deliveryGeneration
        dispatching = true; defer { dispatching = false }
        do {
            let publication = try qualifiedPublication(fence: deliveryGeneration)
            guard let retained = publication.proof, let claim = try M3NativeAskEpisode.claims(publication.snapshot).first(where: {
                $0.claimID == claimID
            }) else { return false }
            let reading = read()
            guard reading.wallTime >= claim.at, reading.wallTime < claim.eligibleUntil,
                  publication.lifecycleState?.epoch == claim.lifecycleEpoch,
                  publication.lifecycleState?.registration.id == claim.lifecycleRegistrationID,
                  try retained.admitsDelivery(snapshot: publication.snapshot, storeURL: repository.storeURL, claim: claim) else { return false }
            guard self.deliveryGeneration == deliveryGeneration else { return false }
            if claim.channel == .delayed || claim.channel == .card {
                guard let audit = try M3NativeReceiptAuthority.audit(publication.snapshot),
                      audit.latest.command.operationID == claim.parentOperationID else { return false }
            }
            if claim.channel == .started {
                guard let opening = claim.opening, startedAcceptCommitID == opening.commitID, let audit = try M3NativeReceiptAuthority.audit(publication.snapshot),
                      audit.latest.command.frameID == opening.commitID,
                      audit.latest.command.operationID == claim.parentOperationID,
                      let a = M3NativeAskEpisode.current(publication.snapshot), a.executionID == opening.executionID,
                      a.plannedOccurrenceID == opening.occurrence.occurrenceID, a.workdaySnapshot == opening.workday,
                      publication.snapshot.plannedOccurrences.contains(opening.occurrence),
                      audit.validatedOpenings[a.executionID]?.childOperationID == opening.childOperationID else { return false }
            }
            if claim.channel == .finalRetry {
                guard let p = try M3NativeAskEpisode.pending(publication.snapshot), p.status == .awaitingDecision,
                      p.generationID == claim.pendingGenerationID, p.askFirst?.finalRetryAt == claim.at else { return false }
            }
            body(claim)
            if self.deliveryGeneration == deliveryGeneration { completedCallbacks.insert(claimID) }
            return true
        } catch { revokeProof(); throw error }
    }
    private func publish(receipt: M3NativeSessionReceipt?, expectedDeliveryGeneration: UInt64? = nil, freshEffects: Bool = false) throws -> Publication {
        try binding.require(repository)
        let snapshot = try repository.loadSnapshot()
        guard let audit = try M3NativeReceiptAuthority.audit(snapshot), audit.origin.root == binding.root,
              audit.origin.domain == binding.domain, audit.origin.executorScope == binding.executorScope else {
            throw M3NativeSessionError.invalidAuthority
        }
        // The command reading belongs to the immutable transaction. Qualify
        // a new proof with a separate reading after durable ACK and this audit,
        // so save/read latency or a clock discontinuity cannot mint authority.
        let current = read()
        let exhausted = audit.latest.checkpoint.at == audit.origin.coverage.endsAt
            || current.wallTime >= audit.origin.coverage.endsAt
        let currentClock = !audit.context.globalTrackingEnded(snapshot, at: current.wallTime) && !(audit.latest.askProfile != nil && audit.context.restTrackingEnded(snapshot, at: current.wallTime, coverage: audit.origin.coverage)) && M3NativeWire.valid(current) && current.wallTime >= audit.latest.checkpoint.at
            && current.wallTime < audit.origin.coverage.endsAt
            && current.continuousTime.scopeID == audit.latest.command.reading.continuousTime.scopeID
            && current.continuousTime.seconds >= audit.latest.command.reading.continuousTime.seconds
        let lifecycleLease = audit.latest.lifecycleState.flatMap { lifecycleSource?.normalLease(for: $0) }
        let frontmostLease = audit.context.protection?.source.flatMap { frontmostSource?.lease(for: $0) }
        let protectionQualified = audit.context.effectiveProtection == nil || (audit.context.protection?.waiting == false
            && audit.context.protection?.source.map { frontmostLease?.admits($0) == true } == true)
        let interactive = audit.latest.lifecycleState.map { lifecycleLease?.admits($0) == true } ?? true
        let policyCurrent = try !interactive || M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: current.wallTime, context: audit.context)
        if expectedDeliveryGeneration == nil || (expectedDeliveryGeneration == deliveryGeneration && producerAttachment != nil), interactive, protectionQualified, policyCurrent, audit.latest.marker.state == .running, audit.latest.command.process == binding.process,
           audit.latest.marker.sessionID == ownedSessionID, currentClock, !exhausted {
            proof = .init(binding: binding, repository: repository, commitID: audit.latest.command.frameID, epoch: proofEpoch,
                lifecycleLease: lifecycleLease, frontmostLease: frontmostLease, readClock: proofClock())
        } else { proof = nil }
        let rest: UUID?
        if audit.context.globalPolicy != nil {
            let freshLifecycle = audit.latest.command.operation == .lifecycle
                && audit.latest.command.lifecycleRequest?.facts.last?.interactivity == .confirmed
                && receipt?.operationID == audit.latest.command.operationID
            rest = proof == nil || !freshEffects ? nil : receipt?.effects.globalEpisode?.recoveryRestExecutionID
                ?? (freshLifecycle && receipt?.effects.lifecycle?.state.mode == .interactive
                    ? receipt?.effects.newActuals.first(where: { $0.kind == .rest && $0.endedAt == nil })?.executionID : nil)
        } else {
            rest = receipt?.effects.lifecycle?.state.mode == .interactive
                ? receipt?.effects.newActuals.first(where: { $0.kind == .rest && $0.endedAt == nil })?.executionID : nil
        }
        // Only the just-committed opening may request a window. Re-reading an
        // existing Rest (or replaying its receipt) never steals focus.
        let newScheduledRest = freshEffects && proof != nil && rest == nil
            && receipt?.commitID == audit.latest.command.frameID
            ? receipt?.effects.newActuals.first {
                $0.kind == .rest && $0.endedAt == nil && $0.plannedOccurrenceID != nil
                    && $0.executionID == snapshot.runtime?.activeExecutionID
            }?.executionID : nil
        return .init(snapshot: snapshot, proof: proof, receipt: receipt, coverageExhausted: exhausted,
            lifecycleState: audit.latest.lifecycleState, onScreenRestExecutionID: rest,
            newScheduledBreakScreenID: newScheduledRest,
            lightConfirmation: proof == nil ? nil : receipt?.effects.globalEpisode?.lightConfirmation ?? receipt?.effects.askEpisode?.lightConfirmation)
    }
}
