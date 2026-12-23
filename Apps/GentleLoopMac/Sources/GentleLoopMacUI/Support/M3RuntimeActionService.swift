import Foundation
import GentleLoopCore

enum M3RuntimeManualTarget: String, Equatable, Sendable {
    case focus
    case rest

    var actualKind: M3ActualKind {
        switch self {
        case .focus: .focus
        case .rest: .rest
        }
    }
}

enum M3RuntimeTrackedTarget: String, Equatable, Sendable {
    case focus
    case rest
    case idle

    var actualKind: M3ActualKind {
        switch self {
        case .focus: .focus
        case .rest: .rest
        case .idle: .idle
        }
    }
}

enum M3RuntimeLifecycleTarget: String, Equatable, Sendable {
    case away
    case unavailable
    case unknown

    var actualKind: M3ActualKind {
        switch self {
        case .away: .away
        case .unavailable: .unavailable
        case .unknown: .unknown
        }
    }
}

/// Typed authority for one runtime mutation. The enum records caller intent;
/// it is not evidence that a real lifecycle event occurred. A16–A18 own those
/// producers and may call the same service once their evidence is available.
enum M3RuntimeRequest: Equatable, Sendable {
    case manualSwitch(target: M3RuntimeManualTarget, plannedOccurrenceID: UUID?)
    case endTemporary
    case syncTrackedState(target: M3RuntimeTrackedTarget, plannedOccurrenceID: UUID?)
    case recordLifecycle(target: M3RuntimeLifecycleTarget)
    case recoverTrackedState(target: M3RuntimeTrackedTarget, plannedOccurrenceID: UUID?)
    case leaveTracking

    var targetKind: M3ActualKind? {
        switch self {
        case let .manualSwitch(target, _): target.actualKind
        case .endTemporary: .idle
        case let .syncTrackedState(target, _): target.actualKind
        case let .recordLifecycle(target): target.actualKind
        case let .recoverTrackedState(target, _): target.actualKind
        case .leaveTracking: nil
        #if DEBUG
        case .labInitializeIdle: .idle
        #endif
        }
    }

    var plannedOccurrenceID: UUID? {
        switch self {
        case let .manualSwitch(_, occurrenceID),
             let .syncTrackedState(_, occurrenceID),
             let .recoverTrackedState(_, occurrenceID): occurrenceID
        case .endTemporary, .recordLifecycle, .leaveTracking: nil
        #if DEBUG
        case .labInitializeIdle: nil
        #endif
        }
    }

    var contextKind: M3RuntimeRequestKind {
        switch self {
        case .manualSwitch: .manualSwitch
        case .endTemporary: .endTemporary
        case .syncTrackedState: .syncTrackedState
        case .recordLifecycle: .recordLifecycle
        case .recoverTrackedState: .recoverTrackedState
        case .leaveTracking: .leaveTracking
        #if DEBUG
        case .labInitializeIdle: .syncTrackedState
        #endif
        }
    }

    #if DEBUG
    case labInitializeIdle(M3RuntimeLabIdleInitializationPermit)
    #endif
}

enum M3RuntimeProjection: Equatable, Sendable {
    case tracked(M3ActualKind)
    case notTracked
    /// The Debug fresh fixture intentionally has no Actual row yet. This is a
    /// setup display at the exact tracking start, not a valid running state.
    case uninitialized
}

/// One immutable native runtime command. The execution identity is part of
/// the command before it reaches the repository, so retrying this value sends
/// exactly the same request bytes for its operation ID. `request` is in-memory
/// authority metadata; the repository receipt remains the transition bytes.
struct M3RuntimeAction: Equatable, Sendable, Identifiable {
    let request: M3RuntimeRequest?
    let transition: M3ActualTransition

    init(request: M3RuntimeRequest, transition: M3ActualTransition) {
        self.request = request
        self.transition = transition
    }

    init(transition: M3ActualTransition) {
        request = nil
        self.transition = transition
    }

    var id: UUID { transition.operationID }
    var targetKind: M3ActualKind? { transition.start?.kind }
    var executionID: UUID? { transition.start?.executionID }
}

struct M3RuntimeInspector: Equatable, Sendable {
    let currentState: M3ActualKind?
    let currentOccurrenceID: UUID?
    let currentExecutionID: UUID?
    let lastAction: M3RuntimeAction?
    let actualIntervalCount: Int
    let projection: M3RuntimeProjection?
}

enum M3RuntimeActionServiceError: Error, Equatable {
    case invalidTimestamp
    case malformedReceipt
    case multipleActiveIntervals
    case unsupportedScenario
    case outsideTrackingCoverage
    case invalidOccurrenceBinding
    case invalidAction
    case missingActiveInterval
    case invalidProjection
}

#if DEBUG
/// A narrowly scoped capability to initialize only an Idle Actual in the
/// empty, active A09 fixture, bound to the exact Lab instant being applied.
struct M3RuntimeLabIdleInitializationPermit: Equatable, Sendable {
    private let at: Date
    private let deviceID: UUID
    private let workdayStart: Date
    private let workdayEnd: Date

    private init(at: Date, deviceID: UUID, workdayStart: Date, workdayEnd: Date) {
        self.at = at
        self.deviceID = deviceID
        self.workdayStart = workdayStart
        self.workdayEnd = workdayEnd
    }

    static func issueForA09(snapshot: M3DataSnapshot, at date: Date) throws -> Self {
        guard snapshot.actualIntervals.isEmpty,
              snapshot.actionReceipts.isEmpty,
              snapshot.lifecycleIntervals.isEmpty,
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil
        else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let admission = try M3AutoStartLabScenario.admission(snapshot)
        let coverage = try admission.coverage(for: date)
        return Self(
            at: date,
            deviceID: runtime.deviceID,
            workdayStart: coverage.startAt,
            workdayEnd: coverage.endAt
        )
    }

    func authorizes(snapshot: M3DataSnapshot, at date: Date) -> Bool {
        guard at == date,
              snapshot.actualIntervals.isEmpty,
              snapshot.actionReceipts.isEmpty,
              snapshot.lifecycleIntervals.isEmpty,
              let runtime = snapshot.runtime,
              runtime.deviceID == deviceID,
              runtime.session == nil,
              runtime.onboarding == nil,
              let admission = try? M3AutoStartLabScenario.admission(snapshot),
              let coverage = try? admission.coverage(for: date)
        else {
            return false
        }
        return coverage.startAt == workdayStart && coverage.endAt == workdayEnd
    }
}
#endif

struct M3RuntimeScenarioAdmission: Equatable, Sendable {
    let coverages: [WorkWindowMatch]

    var dateKey: String { coverages[0].localDayKey }
    var coverage: WorkWindowMatch { coverages[0] }

    func coverage(for date: Date, allowingEnd: Bool = false) throws -> WorkWindowMatch {
        if let coverage = coverages.first(where: { $0.contains(date) }) { return coverage }
        if allowingEnd, let coverage = coverages.first(where: { $0.endAt == date }) { return coverage }
        throw M3RuntimeActionServiceError.outsideTrackingCoverage
    }

    func closingCoverage(for predecessor: M3ActualInterval?, at date: Date) throws -> WorkWindowMatch {
        guard let workday = predecessor?.workdaySnapshot,
              let coverage = coverages.first(where: {
                  M3DayBoundaryService.workday($0) == workday && $0.endAt == date
              }) else { throw M3RuntimeActionServiceError.outsideTrackingCoverage }
        return coverage
    }
}

typealias M3RuntimeScenarioAdmissionProvider =
    @Sendable (M3DataSnapshot) throws -> M3RuntimeScenarioAdmission

/// The small action seam used by the Debug Temporal Lab and its tests. It
/// delegates atomicity, receipt persistence and one-open validation to the
/// existing repository contract; it does not keep an in-memory authority.
struct M3RuntimeActionService: Sendable {
    private let repository: any M3DataRepository
    private let admission: M3RuntimeScenarioAdmissionProvider
    private let makeID: @Sendable () -> UUID

    init(
        repository: any M3DataRepository,
        admission: @escaping M3RuntimeScenarioAdmissionProvider,
        makeID: @escaping @Sendable () -> UUID = UUID.init
    ) {
        self.repository = repository
        self.admission = admission
        self.makeID = makeID
    }

    func prepare(
        _ request: M3RuntimeRequest,
        operationID: UUID,
        at date: Date,
        executionID providedExecutionID: UUID? = nil
    ) throws -> M3RuntimeAction {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            throw M3RuntimeActionServiceError.invalidTimestamp
        }
        let executionID = request.targetKind.map {
            _ in providedExecutionID ?? makeID()
        }
        let snapshot = try repository.loadSnapshot()
        let transition = M3ActualTransition(
            operationID: operationID,
            at: date,
            start: request.targetKind.map {
                M3ActualStart(
                    executionID: executionID!,
                    kind: $0,
                    plannedOccurrenceID: request.plannedOccurrenceID
                )
            }
        )
        let action = M3RuntimeAction(
            request: request,
            transition: M3ActualTransition(
                operationID: transition.operationID,
                at: transition.at,
                start: transition.start,
                runtimeContext: try makeRuntimeContext(
                    for: request,
                    snapshot: snapshot,
                    at: date
                )
            )
        )
        try validate(action, against: snapshot)
        return action
    }

    #if DEBUG
    func prepareLabIdleInitialization(
        permit: M3RuntimeLabIdleInitializationPermit,
        operationID: UUID,
        at date: Date,
        executionID: UUID? = nil
    ) throws -> M3RuntimeAction {
        let snapshot = try repository.loadSnapshot()
        guard permit.authorizes(snapshot: snapshot, at: date) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let action = try prepare(
            .labInitializeIdle(permit),
            operationID: operationID,
            at: date,
            executionID: executionID
        )
        return action
    }
    #endif

    @discardableResult
    func apply(_ action: M3RuntimeAction) throws -> M3ActualTransitionResult {
        let request = try validateIntrinsic(
            action,
            allowingMissingRuntimeContext: true
        )
        let snapshot = try repository.loadSnapshot()
        if let replay = try replayResult(for: action.transition, in: snapshot) {
            _ = try validateIntrinsic(action)
            return replay
        }
        try validateEnvelope(action, request: request, against: snapshot)
        try validateCurrentState(request, action: action, against: snapshot)
        return try repository.transitionActual(action.transition)
    }

    func restExtensionProgress(
        for executionID: UUID
    ) throws -> M3RestExtensionProgress? {
        let snapshot = try repository.loadSnapshot()
        guard !M3NativeWire.contains(snapshot) else { throw M3NativeSessionError.unsupportedMutation }
        return try M3RestExtensionLedger.progress(
            for: executionID,
            in: snapshot.actionEvents
        )
    }

    func nativeRestNumbers(for executionID: UUID) throws -> M3NativeRestNumbers? {
        guard let audit = try M3NativeReceiptAuthority.audit(repository.loadSnapshot()) else { throw M3NativeSessionError.unsupportedMutation }
        return try audit.restNumbers(for: executionID)
    }

    func restExtensionDeadline(at date: Date) throws -> Date? {
        let snapshot = try repository.loadSnapshot()
        // Native absence is meaningful only after its entire authority agrees.
        let audit = try M3NativeReceiptAuthority.audit(snapshot)
        guard let current = snapshot.actualIntervals.first(where: {
            $0.endedAt == nil
        }), current.kind == .rest else {
            return nil
        }
        if let audit { return try audit.restNumbers(for: current.executionID)?.effectiveEndAt }
        return try restExtensionDetails(
            for: current,
            in: snapshot,
            at: date
        ).effectiveEndAt
    }

    func availableRestExtensionSeconds(at date: Date) -> Set<Int> {
        guard let snapshot = try? repository.loadSnapshot(), !M3NativeWire.contains(snapshot),
              let current = snapshot.actualIntervals.first(where: { $0.endedAt == nil }),
              current.kind == .rest,
              let details = try? restExtensionDetails(
                  for: current,
                  in: snapshot,
                  at: date
              ) else {
            return []
        }
        let remaining = M3RestExtensionCommand.maximumTotalSeconds - details.totalSeconds
        return Set([60, 5 * 60].filter { seconds in
            seconds <= remaining
                && details.baseEndAt.addingTimeInterval(
                    TimeInterval(details.totalSeconds + seconds)
                ) <= details.workday.endsAt
                && date < details.effectiveEndAt
        })
    }

    @discardableResult
    func extendRest(
        by seconds: Int,
        operationID: UUID,
        at date: Date
    ) throws -> M3RestExtensionReceipt {
        let command = try prepareRestExtension(
            by: seconds,
            operationID: operationID,
            at: date
        )
        return try applyRestExtension(command)
    }

    func prepareRestExtension(
        by seconds: Int,
        operationID: UUID,
        at date: Date
    ) throws -> M3RestExtensionCommand {
        let snapshot = try repository.loadSnapshot()
        guard !M3NativeWire.contains(snapshot) else { throw M3NativeSessionError.unsupportedMutation }
        guard let current = snapshot.actualIntervals.first(where: { $0.endedAt == nil }),
              current.kind == .rest else {
            throw M3DataRepositoryError.staleRestExtension
        }
        let details = try restExtensionDetails(for: current, in: snapshot, at: date)
        guard seconds == 60 || seconds == 5 * 60,
              availableRestExtensionSeconds(at: date).contains(seconds) else {
            throw M3DataRepositoryError.invalidRestExtension
        }
        guard let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil else {
            throw M3DataRepositoryError.invalidRuntimeLink
        }

        let total = details.totalSeconds + seconds
        let command = M3RestExtensionCommand(
            operationID: operationID,
            executionID: current.executionID,
            actualStartedAt: current.startedAt,
            plannedOccurrenceID: current.plannedOccurrenceID,
            workday: details.workday,
            configurationToken: runtime.configuration.base64EncodedString(),
            at: date,
            addedSeconds: seconds,
            previousOperationID: details.progress?.lastOperationID,
            previousTotalSeconds: details.totalSeconds,
            previousEffectiveEndAt: details.effectiveEndAt,
            baseEndAt: details.baseEndAt,
            totalSeconds: total,
            effectiveEndAt: details.baseEndAt.addingTimeInterval(TimeInterval(total))
        )
        try command.validateShape()
        return command
    }

    @discardableResult
    func applyRestExtension(
        _ command: M3RestExtensionCommand
    ) throws -> M3RestExtensionReceipt {
        try command.validateShape()
        return try repository.applyRestExtension(command: command)
    }

    private struct RestExtensionDetails {
        let workday: M3WorkdaySnapshot
        let baseEndAt: Date
        let totalSeconds: Int
        let effectiveEndAt: Date
        let progress: M3RestExtensionProgress?
    }

    private func restExtensionDetails(
        for actual: M3ActualInterval,
        in snapshot: M3DataSnapshot,
        at date: Date
    ) throws -> RestExtensionDetails {
        guard actual.endedAt == nil,
              actual.kind == .rest,
              date.timeIntervalSinceReferenceDate.isFinite,
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              let workday = actual.workdaySnapshot,
              workday.startsAt <= actual.startedAt,
              actual.startedAt < workday.endsAt,
              date >= actual.startedAt,
              date < workday.endsAt,
              let currentCoverage = try? admission(snapshot).coverage(for: date),
              currentCoverage.localDayKey == workday.localDayKey,
              currentCoverage.startAt == workday.startsAt,
              currentCoverage.endAt == workday.endsAt,
              currentCoverage.ruleID == workday.ruleID,
              currentCoverage.ruleRevision == workday.ruleRevision,
              currentCoverage.timeZoneIdentifier == workday.timeZoneIdentifier,
              snapshot.lifecycleIntervals.allSatisfy({ $0.endedAt != nil }) else {
            throw M3DataRepositoryError.staleRestExtension
        }

        let baseEndAt: Date
        if let occurrenceID = actual.plannedOccurrenceID {
            guard let occurrence = snapshot.plannedOccurrences.first(where: {
                $0.occurrenceID == occurrenceID
            }),
            M3RuntimeTransitionContext.isEligibleBoundRestStart(
                actual,
                occurrence: occurrence,
                receipts: snapshot.actionReceipts
            ),
            occurrence.dateKey == workday.localDayKey else {
                throw M3DataRepositoryError.staleRestExtension
            }
            baseEndAt = occurrence.endsAt
        } else {
            baseEndAt = snapshot.plannedOccurrences
                .filter {
                    $0.dateKey == workday.localDayKey
                        && $0.startsAt > actual.startedAt
                }
                .map(\.startsAt)
                .min() ?? workday.endsAt
        }
        guard baseEndAt > actual.startedAt, baseEndAt <= workday.endsAt else {
            throw M3DataRepositoryError.invalidRestExtension
        }

        let progress = try M3RestExtensionLedger.progress(
            for: actual.executionID,
            in: snapshot.actionEvents
        )
        if let progress {
            guard progress.command.actualStartedAt == actual.startedAt,
                  progress.command.plannedOccurrenceID == actual.plannedOccurrenceID,
                  progress.command.workday == workday,
                  progress.baseEndAt == baseEndAt else {
                throw M3DataRepositoryError.staleRestExtension
            }
        }
        let totalSeconds = progress?.totalSeconds ?? 0
        let effectiveEndAt = progress?.effectiveEndAt ?? baseEndAt
        guard effectiveEndAt <= workday.endsAt else {
            throw M3DataRepositoryError.invalidRestExtension
        }
        return RestExtensionDetails(
            workday: workday,
            baseEndAt: baseEndAt,
            totalSeconds: totalSeconds,
            effectiveEndAt: effectiveEndAt,
            progress: progress
        )
    }

    func inspect() throws -> M3RuntimeInspector {
        try Self.inspect(snapshot: repository.loadSnapshot())
    }

    func inspect(at date: Date) throws -> M3RuntimeInspector {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            throw M3RuntimeActionServiceError.invalidTimestamp
        }
        let snapshot = try repository.loadSnapshot()
        let admission = try admission(snapshot)
        let durable = try Self.inspect(snapshot: snapshot)
        return M3RuntimeInspector(
            currentState: durable.currentState,
            currentOccurrenceID: durable.currentOccurrenceID,
            currentExecutionID: durable.currentExecutionID,
            lastAction: durable.lastAction,
            actualIntervalCount: durable.actualIntervalCount,
            projection: try project(snapshot: snapshot, at: date, admission: admission)
        )
    }

    static func inspect(snapshot: M3DataSnapshot) throws -> M3RuntimeInspector {
        let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
        guard open.count <= 1 else {
            throw M3RuntimeActionServiceError.multipleActiveIntervals
        }
        let current = open.first
        let decoder = JSONDecoder()
        do {
            try M3DayBoundaryAuthority.validateLedger(snapshot.actionReceipts,
                runtimeRevision: snapshot.runtime?.sessionRevision)
            try CoreDataM3DataRepository.validateDayBoundaryActualAudit(snapshot)
        } catch { throw M3RuntimeActionServiceError.malformedReceipt }
        let actions = try snapshot.actionReceipts.compactMap { receipt -> M3RuntimeAction? in
            if M3DayBoundaryAuthority.hasRequestFormatMarker(in: receipt.requestData) { return nil }
            if M3RestExtensionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                guard let command = try? decoder.decode(
                    M3RestExtensionCommand.self,
                    from: receipt.requestData
                ) else {
                    throw M3RuntimeActionServiceError.malformedReceipt
                }
                try command.validateShape()
                let result = try decoder.decode(
                    M3RestExtensionReceipt.self,
                    from: receipt.resultData
                )
                guard command.operationID == receipt.operationID,
                      result == command.receipt else {
                    throw M3RuntimeActionServiceError.malformedReceipt
                }
                return nil
            }
            if let transition = try? decoder.decode(M3ActualTransition.self, from: receipt.requestData) {
                guard transition.operationID == receipt.operationID else {
                    throw M3RuntimeActionServiceError.malformedReceipt
                }
                try transition.runtimeContext?.validateShape(for: transition)
                return M3RuntimeAction(transition: transition)
            }
            if let boundary = try? decoder.decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData),
               boundary.operationID == receipt.operationID {
                return nil
            }
            throw M3RuntimeActionServiceError.malformedReceipt
        }
        let lastAction = actions.sorted {
            if $0.transition.at != $1.transition.at {
                return $0.transition.at < $1.transition.at
            }
            return $0.id.uuidString < $1.id.uuidString
        }.last
        return M3RuntimeInspector(
            currentState: current?.kind,
            currentOccurrenceID: current?.plannedOccurrenceID,
            currentExecutionID: current?.executionID,
            lastAction: lastAction,
            actualIntervalCount: snapshot.actualIntervals.count,
            projection: nil
        )
    }

    func canRun(snapshot: M3DataSnapshot) -> Bool {
        (try? admission(snapshot)) != nil
    }

    private func validate(
        _ action: M3RuntimeAction,
        against snapshot: M3DataSnapshot
    ) throws {
        guard let request = action.request else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        try validateEnvelope(action, request: request, against: snapshot)
        try validateCurrentState(request, action: action, against: snapshot)
    }

    private func validateIntrinsic(
        _ action: M3RuntimeAction,
        allowingMissingRuntimeContext: Bool = false
    ) throws -> M3RuntimeRequest {
        guard let request = action.request else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        guard let runtimeContext = action.transition.runtimeContext else {
            if allowingMissingRuntimeContext {
                return request
            }
            throw M3DataRepositoryError.invalidRuntimeContext
        }
        try runtimeContext.validateShape(for: action.transition)
        guard runtimeContext.requestKind == request.contextKind,
              runtimeContext.targetKind == request.targetKind,
              runtimeContext.plannedOccurrenceID == request.plannedOccurrenceID,
              request.targetKind == action.transition.start?.kind,
              request.plannedOccurrenceID == action.transition.start?.plannedOccurrenceID
        else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        return request
    }

    private func makeRuntimeContext(
        for request: M3RuntimeRequest,
        snapshot: M3DataSnapshot,
        at date: Date
    ) throws -> M3RuntimeTransitionContext {
        let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
        guard open.count <= 1 else {
            throw M3RuntimeActionServiceError.multipleActiveIntervals
        }
        guard let runtime = snapshot.runtime else {
            throw M3DataRepositoryError.invalidRuntimeContext
        }
        let admission = try admission(snapshot)
        let coverage = try request == .leaveTracking
            ? admission.closingCoverage(for: open.first, at: date)
            : admission.coverage(for: date)
        return M3RuntimeTransitionContext(
            requestKind: request.contextKind,
            targetKind: request.targetKind,
            plannedOccurrenceID: request.plannedOccurrenceID,
            expectedPredecessor: open.first.map {
                .execution($0.executionID)
            } ?? .noOpenActual,
            deviceID: runtime.deviceID,
            configurationToken: runtime.configuration.base64EncodedString(),
            dateKey: coverage.localDayKey,
            coverageStartAt: coverage.startAt,
            coverageEndAt: coverage.endAt,
            coverageRuleID: coverage.ruleID,
            coverageRuleRevision: coverage.ruleRevision,
            coverageLocalDayKey: coverage.localDayKey,
            coverageTimeZoneIdentifier: coverage.timeZoneIdentifier,
            coverageUTCOffsetAtStart: coverage.utcOffsetAtStart,
            boundOccurrence: request.plannedOccurrenceID.flatMap { occurrenceID in
                snapshot.plannedOccurrences.first {
                    $0.occurrenceID == occurrenceID
                }
            }
        )
    }

    private func validateEnvelope(
        _ action: M3RuntimeAction,
        request: M3RuntimeRequest,
        against snapshot: M3DataSnapshot
    ) throws {
        let context = try admission(snapshot)
        guard action.transition.at.timeIntervalSinceReferenceDate.isFinite else {
            throw M3RuntimeActionServiceError.invalidTimestamp
        }
        let coverage = try request == .leaveTracking
            ? context.closingCoverage(for: snapshot.actualIntervals.first(where: { $0.endedAt == nil }), at: action.transition.at)
            : context.coverage(for: action.transition.at)
        if request == .leaveTracking {
            guard action.transition.at == coverage.endAt else {
                throw M3RuntimeActionServiceError.outsideTrackingCoverage
            }
        } else {
            guard coverage.contains(action.transition.at) else {
                throw M3RuntimeActionServiceError.outsideTrackingCoverage
            }
        }
        guard let runtimeContext = action.transition.runtimeContext else {
            throw M3DataRepositoryError.invalidRuntimeContext
        }
        guard runtimeContext.requestKind == request.contextKind,
              runtimeContext.targetKind == request.targetKind,
              runtimeContext.plannedOccurrenceID == request.plannedOccurrenceID,
              request.targetKind == action.transition.start?.kind,
              request.plannedOccurrenceID == action.transition.start?.plannedOccurrenceID
        else {
            throw M3RuntimeActionServiceError.invalidAction
        }

        switch request {
        case .leaveTracking:
            guard action.transition.start == nil else {
                throw M3RuntimeActionServiceError.invalidAction
            }
        case .endTemporary, .recordLifecycle:
            guard action.transition.start?.plannedOccurrenceID == nil else {
                throw M3RuntimeActionServiceError.invalidOccurrenceBinding
            }
        case let .manualSwitch(_, plannedOccurrenceID):
            try validateOccurrence(
                plannedOccurrenceID,
                target: request.targetKind,
                in: snapshot,
                at: action.transition.at,
                allowingEarlyManualBinding: true
            )
        case let .syncTrackedState(_, plannedOccurrenceID),
             let .recoverTrackedState(_, plannedOccurrenceID):
            if request.targetKind == .focus || request.targetKind == .rest {
                guard plannedOccurrenceID != nil else {
                    throw M3RuntimeActionServiceError.invalidOccurrenceBinding
                }
            }
            try validateOccurrence(
                plannedOccurrenceID,
                target: request.targetKind,
                in: snapshot,
                at: action.transition.at,
                allowingEarlyManualBinding: false
            )
        #if DEBUG
        case .labInitializeIdle:
            try validateOccurrence(
                nil,
                target: .idle,
                in: snapshot,
                at: action.transition.at,
                allowingEarlyManualBinding: false
            )
        #endif
        }
    }

    private func validateOccurrence(
        _ plannedOccurrenceID: UUID?,
        target: M3ActualKind?,
        in snapshot: M3DataSnapshot,
        at date: Date,
        allowingEarlyManualBinding: Bool
    ) throws {
        guard let plannedOccurrenceID else {
            guard target == .focus || target == .rest || target == .idle
            else { throw M3RuntimeActionServiceError.invalidOccurrenceBinding }
            return
        }
        guard
            let occurrence = snapshot.plannedOccurrences.first(where: {
                $0.occurrenceID == plannedOccurrenceID
            }),
            (target == .focus && occurrence.kind == .focus)
                || (target == .rest && occurrence.kind == .rest),
            M3RuntimeTransitionContext.occurrenceIsEligible(
                occurrence,
                at: date,
                allowingEarlyManualBinding: allowingEarlyManualBinding
            )
        else {
            throw M3RuntimeActionServiceError.invalidOccurrenceBinding
        }
    }

    private func validateCurrentState(
        _ request: M3RuntimeRequest,
        action: M3RuntimeAction,
        against snapshot: M3DataSnapshot
    ) throws {
        let open = try openIntervals(in: snapshot)
        let current = open.first
        let admission = try admission(snapshot)
        let at = action.transition.at
        let canInitialize = current == nil
            && (try? admission.coverage(for: at).startAt) == at

        switch request {
        case let .manualSwitch(target, _):
            guard current == nil && canInitialize
                    || current?.kind == .focus
                    || current?.kind == .rest
                    || current?.kind == .idle else {
                throw current == nil
                    ? M3RuntimeActionServiceError.missingActiveInterval
                    : M3RuntimeActionServiceError.invalidAction
            }
            // A different bound block of the same kind is a real transition
            // (A08 surfaces it as a light confirmation); the same binding is
            // still a no-op and must not create a duplicate execution.
            if let current,
               current.kind == target.actualKind,
               current.plannedOccurrenceID == request.plannedOccurrenceID {
                throw M3RuntimeActionServiceError.invalidAction
            }
        case .endTemporary:
            guard let current,
                  (current.kind == .focus || current.kind == .rest),
                  current.plannedOccurrenceID == nil else {
                throw M3RuntimeActionServiceError.invalidAction
            }
        case let .syncTrackedState(target, _):
            guard current == nil && canInitialize
                    || current?.kind == .focus
                    || current?.kind == .rest
                    || current?.kind == .idle else {
                throw current == nil
                    ? M3RuntimeActionServiceError.missingActiveInterval
                    : M3RuntimeActionServiceError.invalidAction
            }
            if let current, current.kind == .idle, target == .idle {
                throw M3RuntimeActionServiceError.invalidAction
            }
            if let current,
               current.kind == target.actualKind,
               current.plannedOccurrenceID == action.transition.start?.plannedOccurrenceID {
                throw M3RuntimeActionServiceError.invalidAction
            }
        #if DEBUG
        case let .labInitializeIdle(permit):
            guard current == nil,
                  action.transition.start?.kind == .idle,
                  action.transition.start?.plannedOccurrenceID == nil,
                  permit.authorizes(snapshot: snapshot, at: at)
            else {
                throw M3RuntimeActionServiceError.missingActiveInterval
            }
        #endif
        case let .recordLifecycle(target):
            guard let current else {
                throw M3RuntimeActionServiceError.missingActiveInterval
            }
            guard current.kind == .focus
                    || current.kind == .rest
                    || current.kind == .idle else {
                throw M3RuntimeActionServiceError.invalidAction
            }
            guard current.kind != target.actualKind else {
                throw M3RuntimeActionServiceError.invalidAction
            }
        case let .recoverTrackedState(target, _):
            guard let current,
                  current.kind == .away
                    || current.kind == .unavailable
                    || current.kind == .unknown else {
                throw M3RuntimeActionServiceError.invalidAction
            }
            if current.kind == target.actualKind {
                throw M3RuntimeActionServiceError.invalidAction
            }
        case .leaveTracking:
            guard current != nil else {
                throw M3RuntimeActionServiceError.missingActiveInterval
            }
        }
    }

    private func openIntervals(
        in snapshot: M3DataSnapshot
    ) throws -> [M3ActualInterval] {
        let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
        guard open.count <= 1 else {
            throw M3RuntimeActionServiceError.multipleActiveIntervals
        }
        return open
    }

    private func replayResult(
        for transition: M3ActualTransition,
        in snapshot: M3DataSnapshot
    ) throws -> M3ActualTransitionResult? {
        guard let receipt = snapshot.actionReceipts.first(where: {
            $0.operationID == transition.operationID
        }) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let requestData = try encoder.encode(transition)
        guard receipt.requestData == requestData else {
            throw M3DataRepositoryError.duplicateOperationID
        }
        try transition.runtimeContext?.validateShape(for: transition)
        do {
            return try JSONDecoder().decode(
                M3ActualTransitionResult.self,
                from: receipt.resultData
            )
        } catch {
            throw M3RuntimeActionServiceError.malformedReceipt
        }
    }

    private func project(
        snapshot: M3DataSnapshot,
        at date: Date,
        admission: M3RuntimeScenarioAdmission
    ) throws -> M3RuntimeProjection {
        guard let coverage = try? admission.coverage(for: date) else {
            let hasTrackingEndOverrun = admission.coverages.contains { window in
                date >= window.endAt && snapshot.actualIntervals.contains { interval in
                    interval.startedAt < window.endAt
                        && (interval.endedAt == nil || interval.endedAt! > window.endAt)
                }
            }
            if hasTrackingEndOverrun { throw M3RuntimeActionServiceError.invalidProjection }
            return .notTracked
        }

        let covering = snapshot.actualIntervals.filter { interval in
            interval.startedAt <= date
                && (interval.endedAt == nil || date < interval.endedAt!)
        }
        guard covering.count <= 1 else {
            throw M3RuntimeActionServiceError.invalidProjection
        }
        if let current = covering.first {
            return .tracked(current.kind)
        }
        if date == coverage.startAt, snapshot.actualIntervals.isEmpty {
            return .uninitialized
        }
        throw M3RuntimeActionServiceError.invalidProjection
    }
}

#if DEBUG
private enum M3RuntimeLabScenario {
    private static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()

    static let focusOccurrenceID =
        UUID(uuidString: "A0300000-0000-0000-0000-000000000001")!
    static let restOccurrenceID =
        UUID(uuidString: "A0300000-0000-0000-0000-000000000002")!
    static let contractIdleExecutionID =
        UUID(uuidString: "A0300000-0000-0000-0000-000000000003")!
    static let dateKey = "2026-09-14"
    private static let awayLifecycleOccurrenceIDs: Set<UUID> = [
        UUID(uuidString: "A1600000-0000-0000-0000-000000000001")!,
        UUID(uuidString: "A1600000-0000-0000-0000-000000000002")!,
        UUID(uuidString: "A1600000-0000-0000-0000-000000000003")!,
        UUID(uuidString: "A1600000-0000-0000-0000-000000000004")!,
    ]

    static func admit(snapshot: M3DataSnapshot) throws -> M3RuntimeScenarioAdmission {
        let planDateKeys = Set(snapshot.planDocuments.map(\.dateKey))
        let occurrenceIDs = Set(snapshot.plannedOccurrences.map(\.occurrenceID))
        let isOriginalA03Fixture = snapshot.planDocuments.count == 1
            && planDateKeys == [dateKey]
            && occurrenceIDs == [focusOccurrenceID, restOccurrenceID]
        let isMultiDayAwayFixture = snapshot.planDocuments.count == 2
            && planDateKeys == ["2026-09-14", "2026-09-15"]
            && occurrenceIDs == awayLifecycleOccurrenceIDs
        guard
            isOriginalA03Fixture || isMultiDayAwayFixture,
            let runtime = snapshot.runtime,
            runtime.session == nil,
            runtime.onboarding == nil,
            snapshot.retentionState == nil,
            snapshot.quarantine.isEmpty,
            snapshot.planProposals.isEmpty,
            snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }),
            !snapshot.plannedOccurrences.isEmpty,
            !snapshot.planDocuments.isEmpty,
            Set(snapshot.planDocuments.map(\.dateKey)).count == snapshot.planDocuments.count
        else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let configuration: GentleLoopConfiguration
        do {
            configuration = try JSONDecoder().decode(
                GentleLoopConfiguration.self,
                from: runtime.configuration
            )
            try configuration.validate()
        } catch {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let zoneID = configuration.workdayCalendar?.anchorTimeZoneIdentifier
            ?? snapshot.plannedOccurrences.first?.anchorTimeZoneIdentifier
        guard let zoneID, let fallbackZone = TimeZone(identifier: zoneID),
              Set(snapshot.plannedOccurrences.map(\.occurrenceID)).count == snapshot.plannedOccurrences.count else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        var coverages: [WorkWindowMatch] = []
        for document in snapshot.planDocuments {
            guard let date = SelectedDayPlanDate(iso8601Date: document.dateKey) else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            let plan: SelectedDayPlan
            do {
                plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
                try plan.validate()
            } catch {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            let occurrences = snapshot.plannedOccurrences.filter { $0.dateKey == document.dateKey }
            guard plan.date.storageKey == document.dateKey,
                  Set(plan.blocks.map(\.id)) == Set(occurrences.map(\.occurrenceID)),
                  plan.blocks.count == occurrences.count else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            for occurrence in occurrences {
                guard occurrence.anchorTimeZoneIdentifier == fallbackZone.identifier,
                      let block = plan.blocks.first(where: { $0.id == occurrence.occurrenceID }),
                      block.kind == (occurrence.kind == .focus ? .focus : .rest) else {
                    throw M3RuntimeActionServiceError.unsupportedScenario
                }
            }
            let maybeCoverage: WorkWindowMatch?
            do { maybeCoverage = try configuration.workWindow(on: date, fallbackTimeZone: fallbackZone) }
            catch { throw M3RuntimeActionServiceError.unsupportedScenario }
            guard let coverage = maybeCoverage, coverage.localDayKey == document.dateKey else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            coverages.append(coverage)
        }
        let sortedCoverages = coverages.sorted { $0.startAt < $1.startAt }
        guard Set(snapshot.plannedOccurrences.map(\.dateKey)) == Set(snapshot.planDocuments.map(\.dateKey)) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        for pair in zip(sortedCoverages, sortedCoverages.dropFirst()) where pair.0.endAt > pair.1.startAt {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let pending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let checkpoint = try M3LifecycleBoundaryCheckpoint.latest(in: snapshot.actionEvents)?.1
        let openLifecycle = snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil })
        guard snapshot.actionEvents.allSatisfy({
                  $0.kind == M3PendingPayload.eventKind
                    || $0.kind == M3LifecycleBoundaryCheckpoint.eventKind
              }),
              pending == nil || pending?.status == .awaitingDecision || pending?.status == .interruptedByAway,
              snapshot.lifecycleIntervals.allSatisfy({ $0.kind == .away }),
              snapshot.actualIntervals.allSatisfy({
                  $0.kind == .focus || $0.kind == .rest || $0.kind == .idle
                    || $0.kind == .away || $0.kind == .unavailable || $0.kind == .unknown
              }),
              (checkpoint == nil && snapshot.lifecycleIntervals.isEmpty)
                || (checkpoint?.lifecycleIntervalID == openLifecycle?.intervalID
                    && (checkpoint?.activeReasons.isEmpty == (openLifecycle == nil))
                    && checkpoint?.pending == pending) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        for interval in snapshot.lifecycleIntervals {
            guard let payload = interval.evidencePayload,
                  let evidence = try? JSONDecoder().decode(M3AwayLifecycleEvidence.self, from: payload),
                  evidence.version == M3AwayLifecycleEvidence.currentVersion,
                  evidence.lastEvent == evidence.history.last,
                  evidence.activeReasons.isEmpty == (interval.endedAt != nil) else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
        }
        if isMultiDayAwayFixture {
            for interval in snapshot.actualIntervals where interval.kind == .away {
                guard interval.reasonCode.hasPrefix("away."),
                      let payload = interval.evidencePayload,
                      let evidence = try? JSONDecoder().decode(M3AwayActualEvidence.self, from: payload),
                      let workday = interval.workdaySnapshot,
                      evidence.signalAt == interval.startedAt,
                      snapshot.lifecycleIntervals.contains(where: {
                          $0.intervalID == evidence.lifecycleIntervalID && $0.kind == .away
                      }),
                      workday.startsAt <= interval.startedAt,
                      workday.endsAt > interval.startedAt else {
                    throw M3RuntimeActionServiceError.unsupportedScenario
                }
            }
        }
        return M3RuntimeScenarioAdmission(coverages: coverages.sorted { $0.startAt < $1.startAt })
    }

    /// Fresh native state for the first A03 Lab slice. The compatibility
    /// session payload is intentionally nil; this is not a migration fixture.
    static func makeFreshSnapshot(identity: UUID) throws -> M3DataSnapshot {
        let start = TemporalLabFoundationSample.start
        let focusID = focusOccurrenceID
        let restID = restOccurrenceID
        let blocks = [
            SelectedDayPlanBlock(
                id: focusID, kind: .focus, startMinute: 540,
                endMinute: 570, note: "A03 native Focus"
            ),
            SelectedDayPlanBlock(
                id: restID, kind: .rest, startMinute: 570,
                endMinute: 575, note: "A03 native Rest"
            ),
        ]
        let plan = SelectedDayPlan(
            date: .init(year: 2026, month: 9, day: 14),
            revision: 1,
            blocks: blocks
        )
        let configuration = GentleLoopConfiguration(
            workdayRules: Weekday.allCases.map {
                WorkdayRule(
                    id: UUID(), revision: 0, weekday: $0, enabled: true,
                    localStartTime: LocalTime(hour: 9, minute: 0),
                    localEndTime: LocalTime(hour: 17, minute: 0)
                )
            },
            routineCadence: .recommended,
            scheduleRules: []
        )
        return M3DataSnapshot(
            plannedOccurrences: blocks.map {
                M3PlannedOccurrence(
                    occurrenceID: $0.id,
                    dateKey: dateKey,
                    planRevision: 1,
                    kind: $0.kind == .focus ? .focus : .rest,
                    startsAt: start.addingTimeInterval(Double($0.startMinute - 540) * 60),
                    endsAt: start.addingTimeInterval(Double($0.endMinute - 540) * 60),
                    anchorTimeZoneIdentifier: "GMT"
                )
            },
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: try JSONEncoder().encode(configuration),
                session: nil,
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: [],
            planDocuments: [
                M3PlanDocument(
                    dateKey: dateKey,
                    payload: try JSONEncoder().encode(plan)
                ),
            ],
            deviceIdentities: [
                M3DeviceIdentity(deviceID: identity, createdAt: start),
            ]
        )
    }

    static func makeAwayLifecycleSnapshot(identity: UUID, focusWithPending: Bool) throws -> M3DataSnapshot {
        let firstDay = try requireDate("2026-09-14")
        let secondDay = try requireDate("2026-09-15")
        let zone = TimeZone(secondsFromGMT: 0)!
        let firstStart = TemporalLabFoundationSample.start
        let secondStart = firstStart.addingTimeInterval(24 * 60 * 60)
        let firstFocusID = UUID(uuidString: "A1600000-0000-0000-0000-000000000001")!
        let firstRestID = UUID(uuidString: "A1600000-0000-0000-0000-000000000002")!
        let secondFocusID = UUID(uuidString: "A1600000-0000-0000-0000-000000000003")!
        let secondRestID = UUID(uuidString: "A1600000-0000-0000-0000-000000000004")!
        let firstBlocks = [
            SelectedDayPlanBlock(id: firstFocusID, kind: .focus, startMinute: 540, endMinute: 600, note: "A16 Monday Focus"),
            SelectedDayPlanBlock(id: firstRestID, kind: .rest, startMinute: 600, endMinute: 610, note: "A16 Monday Rest"),
        ]
        let secondBlocks = [
            SelectedDayPlanBlock(id: secondFocusID, kind: .focus, startMinute: 540, endMinute: 615, note: "A16 Tuesday Focus"),
            SelectedDayPlanBlock(id: secondRestID, kind: .rest, startMinute: 615, endMinute: 625, note: "A16 Tuesday Rest"),
        ]
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                        localStartTime: LocalTime(hour: 9, minute: 0),
                        localEndTime: LocalTime(hour: 17, minute: 0))
        }
        let configuration = GentleLoopConfiguration(
            workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
            workdayCalendar: WorkdayCalendar(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules)
        )
        let dayPlans = [
            (firstDay.storageKey, firstStart, firstBlocks),
            (secondDay.storageKey, secondStart, secondBlocks),
        ]
        let planned: [M3PlannedOccurrence] = dayPlans.flatMap { item in
            let (dateKey, start, blocks) = item
            return blocks.map { block in
                M3PlannedOccurrence(
                    occurrenceID: block.id, dateKey: dateKey, planRevision: 1,
                    kind: block.kind == .focus ? .focus : .rest,
                    startsAt: start.addingTimeInterval(Double(block.startMinute - 540) * 60),
                    endsAt: start.addingTimeInterval(Double(block.endMinute - 540) * 60),
                    anchorTimeZoneIdentifier: zone.identifier
                )
            }
        }
        let windows = try [firstDay, secondDay].map { day in
            guard let window = try configuration.workWindow(on: day, fallbackTimeZone: zone) else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            return M3WorkdaySnapshot(
                ruleID: window.ruleID, ruleRevision: window.ruleRevision,
                localDayKey: window.localDayKey, startsAt: window.startAt,
                endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier
            )
        }
        let startedAt = firstStart.addingTimeInterval(20 * 60)
        let pendingGenerationID = UUID(uuidString: "A1600000-0000-0000-0000-000000000010")!
        let pendingEventID = UUID(uuidString: "A1600000-0000-0000-0000-000000000011")!
        let pending = M3PendingPayload(
            generationID: pendingGenerationID, occurrenceID: firstRestID,
            status: .awaitingDecision, revision: 0,
            createdAt: startedAt, updatedAt: startedAt
        )
        let events = focusWithPending ? [M3ActionEvent(
            eventID: pendingEventID, idempotencyKey: pendingEventID,
            occurredAt: startedAt, kind: M3PendingPayload.eventKind,
            payload: try Self.encoder.encode(pending)
        )] : []
        let focusExecutionID = focusWithPending
            ? UUID(uuidString: "A1600000-0000-0000-0000-000000000012") : nil
        let actuals = focusWithPending ? [M3ActualInterval(
            executionID: focusExecutionID!, kind: .focus, startedAt: startedAt,
            endedAt: nil, plannedOccurrenceID: firstFocusID,
            reasonCode: "lab.a16.focusWithPending", workdaySnapshot: windows[0]
        )] : []
        return M3DataSnapshot(
            plannedOccurrences: planned,
            actualIntervals: actuals,
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: try Self.encoder.encode(configuration),
                session: nil, onboarding: nil, activeExecutionID: focusExecutionID
            ),
            quarantine: [],
            planDocuments: [
                M3PlanDocument(dateKey: firstDay.storageKey,
                               payload: try Self.encoder.encode(SelectedDayPlan(date: firstDay, revision: 1, blocks: firstBlocks))),
                M3PlanDocument(dateKey: secondDay.storageKey,
                               payload: try Self.encoder.encode(SelectedDayPlan(date: secondDay, revision: 1, blocks: secondBlocks))),
            ],
            actionEvents: events,
            deviceIdentities: [M3DeviceIdentity(deviceID: identity, createdAt: firstStart)]
        )
    }

    private static func requireDate(_ value: String) throws -> SelectedDayPlanDate {
        guard let date = SelectedDayPlanDate(iso8601Date: value) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        return date
    }

    /// A separate contract fixture with an explicit initial Idle interval.
    /// The accepted first-slice fixture above intentionally remains empty at
    /// tracking start so its existing Lab behavior stays unchanged.
    static func makeContractSnapshot(identity: UUID) throws -> M3DataSnapshot {
        let fresh = try makeFreshSnapshot(identity: identity)
        let start = TemporalLabFoundationSample.start
        return M3DataSnapshot(
            plannedOccurrences: fresh.plannedOccurrences,
            actualIntervals: [
                M3ActualInterval(
                    executionID: contractIdleExecutionID,
                    kind: .idle,
                    startedAt: start,
                    endedAt: nil,
                    plannedOccurrenceID: nil,
                    reasonCode: "lab.a03.contract.initialIdle"
                ),
            ],
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: fresh.runtime!.configuration,
                session: nil,
                onboarding: nil,
                activeExecutionID: contractIdleExecutionID
            ),
            quarantine: fresh.quarantine,
            planDocuments: fresh.planDocuments,
            reminderDocuments: fresh.reminderDocuments,
            actionReceipts: fresh.actionReceipts,
            lifecycleIntervals: fresh.lifecycleIntervals,
            actionEvents: fresh.actionEvents,
            deviceIdentities: fresh.deviceIdentities,
            retentionState: fresh.retentionState,
            planProposals: fresh.planProposals
        )
    }
}

extension M3RuntimeActionService {
    static let a03Admission: M3RuntimeScenarioAdmissionProvider = {
        try M3RuntimeLabScenario.admit(snapshot: $0)
    }

    static let a08Admission: M3RuntimeScenarioAdmissionProvider = {
        try M3AskFirstLabScenario.admit(snapshot: $0)
    }

    static func makeFreshLabSnapshot(identity: UUID) throws -> M3DataSnapshot {
        try M3RuntimeLabScenario.makeFreshSnapshot(identity: identity)
    }

    static func makeContractLabSnapshot(identity: UUID) throws -> M3DataSnapshot {
        try M3RuntimeLabScenario.makeContractSnapshot(identity: identity)
    }

    static func makeAwayLifecycleLabSnapshot(identity: UUID, focusWithPending: Bool = false) throws -> M3DataSnapshot {
        try M3RuntimeLabScenario.makeAwayLifecycleSnapshot(identity: identity, focusWithPending: focusWithPending)
    }
}
#endif
