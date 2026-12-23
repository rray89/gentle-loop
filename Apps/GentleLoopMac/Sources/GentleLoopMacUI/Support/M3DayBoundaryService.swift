import Foundation
import GentleLoopCore

/// A fixed batch of existing typed commands. The repository commits all child
/// receipts and their canonical batch authority together in the existing ledger.
public struct M3DayBoundaryCommand: Codable, Equatable, Sendable {
    let reading: ClockReading
    let globalPolicy: SelectedDayPlanStartPolicy
    let topology: M3AskFirstTopology
    let retryDelay: M3AskFirstRetryDelay
    let identities: M3DayBoundaryIdentities
    let expectedSessionRevision: Int
    let configuration: Data
    let expectedExecutionID: UUID?
    let expectedPending: M3PendingPayload?
    let predecessorWorkday: M3WorkdaySnapshot?
    let steps: [M3DayBoundaryStep]
}

struct M3DayBoundaryIdentities: Codable, Equatable, Sendable {
    let boundary: UUID
    let closePending: UUID
    let closeActual: UUID
    let enter: UUID
    let execution: UUID
    let pending: UUID

    init(boundary: UUID = UUID(), closePending: UUID = UUID(), closeActual: UUID = UUID(),
         enter: UUID = UUID(), execution: UUID = UUID(), pending: UUID = UUID()) {
        self.boundary = boundary
        self.closePending = closePending
        self.closeActual = closeActual
        self.enter = enter
        self.execution = execution
        self.pending = pending
    }
}

enum M3DayBoundaryStep: Codable, Equatable, Sendable {
    case actual(M3ActualTransition)
    case ask(M3AskFirstTransitionCommand)

    var operationID: UUID {
        switch self { case let .actual(c): c.operationID; case let .ask(c): c.operationID }
    }
    func encodedRequest() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        switch self { case let .actual(c): return try encoder.encode(c); case let .ask(c): return try encoder.encode(c) }
    }
}

public struct M3DayBoundaryReceipt: Codable, Equatable, Sendable {
    public let childReceipts: [M3ActionReceipt]
    public let activeExecutionID: UUID?
    public let sessionRevision: Int
}

/// The only durable batch authority, stored as an ordinary M3ActionReceipt in
/// the same save as its children. Child result backlinks are not another owner;
/// they let strict readers reject a missing or incomplete authority record.
struct M3DayBoundaryAuthority: Codable, Equatable, Sendable {
    static let format = "m3-day-boundary"
    static let childResultKey = "m3DayBoundaryOperationID"
    let format: String
    let version: Int
    let command: M3DayBoundaryCommand

    init(command: M3DayBoundaryCommand) {
        format = Self.format
        version = 1
        self.command = command
    }

    static func hasRequestFormatMarker(in data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["format"] as? String == format
    }

    func encodedRequest() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    static func childOwner(in receipt: M3ActionReceipt) throws -> UUID? {
        guard let object = try JSONSerialization.jsonObject(with: receipt.resultData) as? [String: Any] else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        guard let value = object[childResultKey] else { return nil }
        guard let text = value as? String, let owner = UUID(uuidString: text) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        return owner
    }

    static func tagging(_ receipt: M3ActionReceipt, owner: UUID) throws -> M3ActionReceipt {
        guard var object = try JSONSerialization.jsonObject(with: receipt.resultData) as? [String: Any],
              object[childResultKey] == nil else { throw M3DataRepositoryError.invalidTypedPayload }
        object[childResultKey] = owner.uuidString
        return .init(operationID: receipt.operationID, requestData: receipt.requestData,
                     resultData: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    func result(from receipts: [M3ActionReceipt]) throws -> M3DayBoundaryReceipt {
        let ids = command.steps.map(\.operationID)
        guard format == Self.format, version == 1, !ids.isEmpty, ids.count <= 3,
              Set(ids).count == ids.count, !ids.contains(command.identities.boundary),
              command.expectedSessionRevision >= 0,
              command.expectedSessionRevision <= Int.max - ids.count,
              command.reading.wallTime.timeIntervalSinceReferenceDate.isFinite,
              command.reading.continuousTime.seconds.isFinite else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: command.configuration)
        try configuration.validate()
        guard (command.expectedExecutionID != nil) == (command.predecessorWorkday != nil) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        if let workday = command.predecessorWorkday {
            guard command.reading.wallTime >= workday.endsAt,
                  let day = SelectedDayPlanDate(iso8601Date: workday.localDayKey),
                  let zone = TimeZone(identifier: workday.timeZoneIdentifier),
                  let coverage = try configuration.workWindow(on: day, fallbackTimeZone: zone),
                  M3DayBoundaryService.workday(coverage) == workday else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
        }
        var closedPredecessor = command.expectedExecutionID == nil
        var active = command.expectedExecutionID
        var pending = command.expectedPending
        var revision = command.expectedSessionRevision
        let decoder = JSONDecoder()
        var children: [M3ActionReceipt] = []
        for step in command.steps {
            let matches = receipts.filter { $0.operationID == step.operationID }
            guard matches.count == 1, let receipt = matches.first,
                  receipt.requestData == (try step.encodedRequest()),
                  try Self.childOwner(in: receipt) == command.identities.boundary else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            switch step {
            case let .actual(child):
                guard let context = child.runtimeContext,
                      context.configurationToken == command.configuration.base64EncodedString(),
                      context.expectedPredecessor == (active.map { .execution($0) } ?? .noOpenActual),
                      child.operationID == (child.start == nil ? command.identities.closeActual : command.identities.enter) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                try context.validateShape(for: child)
                if child.start == nil {
                    guard let workday = command.predecessorWorkday,
                          active == command.expectedExecutionID, active != nil,
                          child.at == workday.endsAt, context.requestKind == .leaveTracking,
                          context.dateKey == workday.localDayKey,
                          M3WorkdaySnapshot(ruleID: context.coverageRuleID, ruleRevision: context.coverageRuleRevision,
                            localDayKey: context.coverageLocalDayKey, startsAt: context.coverageStartAt,
                            endsAt: context.coverageEndAt, timeZoneIdentifier: context.coverageTimeZoneIdentifier) == workday else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                    closedPredecessor = true
                } else {
                    guard closedPredecessor, active == nil else { throw M3DataRepositoryError.invalidTypedPayload }
                }
                let result = try decoder.decode(M3ActualTransitionResult.self, from: receipt.resultData)
                guard result.endedExecutionID == active, result.activeExecutionID == child.start?.executionID else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                active = result.activeExecutionID
            case let .ask(child):
                try child.validateShape()
                guard child.expectedSessionRevision == revision, child.expectedExecutionID == active,
                      child.expectedPending == pending,
                      child.configurationToken == command.configuration.base64EncodedString() else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                let ends: UUID?
                let next: UUID?
                switch child.effect {
                case .offer:
                    guard child.operationID == command.identities.enter, closedPredecessor, active == nil else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                    ends = child.openingActual == nil ? nil : active
                    next = child.openingActual?.executionID ?? active
                case .expireIdle:
                    guard child.operationID == command.identities.closePending else { throw M3DataRepositoryError.invalidTypedPayload }
                    ends = nil; next = active
                case .closeAtTrackingEnd:
                    guard child.operationID == command.identities.closePending,
                          active == command.expectedExecutionID, active != nil,
                          child.reading.wallTime == command.predecessorWorkday?.endsAt else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                    closedPredecessor = true
                    ends = active; next = nil
                default: throw M3DataRepositoryError.invalidTypedPayload
                }
                let result = try decoder.decode(M3AskFirstTransitionReceipt.self, from: receipt.resultData)
                guard result.sessionRevision == revision + 1, result.endedExecutionID == ends,
                      result.activeExecutionID == next else { throw M3DataRepositoryError.invalidTypedPayload }
                active = result.activeExecutionID
                pending = child.replacementPending
            }
            children.append(receipt)
            revision += 1
        }
        guard closedPredecessor else { throw M3DataRepositoryError.invalidTypedPayload }
        return .init(childReceipts: children, activeExecutionID: active, sessionRevision: revision)
    }

    static func validatedResult(receipt: M3ActionReceipt, receipts: [M3ActionReceipt],
                                runtimeRevision: Int?) throws -> M3DayBoundaryReceipt {
        let decoder = JSONDecoder()
        let authority = try decoder.decode(Self.self, from: receipt.requestData)
        guard authority.command.identities.boundary == receipt.operationID,
              receipt.requestData == (try authority.encodedRequest()),
              try childOwner(in: receipt) == nil else { throw M3DataRepositoryError.invalidTypedPayload }
        let stored = try decoder.decode(M3DayBoundaryReceipt.self, from: receipt.resultData)
        let verified = try authority.result(from: receipts)
        guard stored == verified, runtimeRevision.map({ verified.sessionRevision <= $0 }) ?? true else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        return verified
    }

    static func validateLedger(_ receipts: [M3ActionReceipt], runtimeRevision: Int?) throws {
        do {
            var owned: [UUID: UUID] = [:]
            for receipt in receipts where hasRequestFormatMarker(in: receipt.requestData) {
                let result = try validatedResult(receipt: receipt, receipts: receipts, runtimeRevision: runtimeRevision)
                for child in result.childReceipts {
                    guard owned.updateValue(receipt.operationID, forKey: child.operationID) == nil else {
                        throw M3DataRepositoryError.invalidTypedPayload
                    }
                }
            }
            for receipt in receipts {
                if let owner = try childOwner(in: receipt) {
                    guard owned[receipt.operationID] == owner else { throw M3DataRepositoryError.invalidTypedPayload }
                }
            }
        } catch { throw M3DataRepositoryError.invalidTypedPayload }
    }
}

/// In-memory preparation/write intent only; the canonical receipt wire remains unchanged.
enum M3DayBoundaryIntent: Equatable, Sendable {
    case full, closePredecessorOnly
}

/// Resolves the named civil day, ends its predecessor precisely, then applies
/// the new day's policy from an empty execution state. It never replays a missed
/// occurrence: a delayed observation can enter only an occurrence active now.
struct M3DayBoundaryService: Sendable {
    let repository: any M3DataRepository

    func prepare(at reading: ClockReading, globalPolicy: SelectedDayPlanStartPolicy,
                 topology: M3AskFirstTopology = .asymmetric,
                 retryDelay: M3AskFirstRetryDelay = .oneMinute) throws -> M3DayBoundaryCommand? {
        try Self.prepare(snapshot: repository.loadSnapshot(), reading: reading,
                         globalPolicy: globalPolicy, topology: topology, retryDelay: retryDelay,
                         identities: .init())
    }

    func apply(_ command: M3DayBoundaryCommand) throws -> M3DayBoundaryReceipt {
        try repository.applyDayBoundary(command: command)
    }

    static func prepare(snapshot: M3DataSnapshot, reading: ClockReading,
                        globalPolicy: SelectedDayPlanStartPolicy, topology: M3AskFirstTopology,
                        retryDelay: M3AskFirstRetryDelay,
                        identities: M3DayBoundaryIdentities,
                        intent: M3DayBoundaryIntent = .full) throws -> M3DayBoundaryCommand? {
        let now = reading.wallTime
        guard now.timeIntervalSinceReferenceDate.isFinite,
              reading.continuousTime.seconds.isFinite,
              let runtime = snapshot.runtime, runtime.session == nil, runtime.onboarding == nil,
              runtime.sessionRevision >= 0, runtime.sessionRevision < Int.max - 3 else {
            throw M3DataRepositoryError.invalidRuntimeContext
        }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        try configuration.validate()
        let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
        guard open.count <= 1, runtime.activeExecutionID == open.first?.executionID else {
            throw M3DataRepositoryError.invalidRuntimeLink
        }
        let prior = open.first
        guard let anchor = configuration.workdayCalendar?.anchorTimeZoneIdentifier
                ?? prior?.workdaySnapshot?.timeZoneIdentifier,
              let zone = TimeZone(identifier: anchor) else { throw M3DataRepositoryError.invalidRuntimeContext }
        // A16 owns a continuous lifecycle interval and its daily intersections.
        guard prior?.kind != .away, prior?.kind != .unknown, prior?.kind != .unavailable,
              !snapshot.lifecycleIntervals.contains(where: { $0.endedAt == nil }) else { return nil }
        let pending = try M3PendingPayload.current(in: snapshot.actionEvents)
        guard (pending?.revision ?? -1) < Int.max - 2 else { throw M3DataRepositoryError.invalidTypedPayload }
        if let prior {
            guard let workday = prior.workdaySnapshot else { throw M3DataRepositoryError.invalidRuntimeContext }
            guard now >= workday.endsAt else { return nil }
            guard workday.timeZoneIdentifier == anchor else { throw M3DataRepositoryError.invalidRuntimeContext }
        } else if pending?.status == .awaitingDecision {
            throw M3DataRepositoryError.staleAskFirstTransition
        }
        guard intent == .full || prior != nil else { throw M3DataRepositoryError.invalidRuntimeContext }
        // Protected Rest owns its own terminal resolution. Do not steal it.
        if try M3ProtectedRestState.current(in: snapshot.actionEvents)?.ownsDelay == true {
            throw M3DataRepositoryError.staleProtectedRestTransition
        }
        var steps: [M3DayBoundaryStep] = []
        var revision = runtime.sessionRevision
        var currentPending = pending
        var predecessor = prior?.executionID
        let token = runtime.configuration.base64EncodedString()
        if let prior, let workday = prior.workdaySnapshot {
            let oldCoverage = try coverage(workday: workday, configuration: configuration, zone: zone)
            if let pending, pending.status == .awaitingDecision {
                guard let details = pending.askFirst,
                      let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == pending.occurrenceID }),
                      occurrence.dateKey == workday.localDayKey else { throw M3DataRepositoryError.staleAskFirstTransition }
                let continuing = details.continuingFocusExecutionID != nil
                let end = continuing ? workday.endsAt : details.occurrenceEndsAt
                let replacement = M3PendingPayload(generationID: pending.generationID,
                    occurrenceID: pending.occurrenceID, status: .closed, revision: pending.revision + 1,
                    createdAt: pending.createdAt, updatedAt: end, askFirst: details)
                var missed: [M3AskFirstMissedRestOccurrence] = []
                if continuing {
                    var cursor = details.occurrenceEndsAt
                    while cursor < workday.endsAt,
                          let next = snapshot.plannedOccurrences.first(where: { $0.startsAt == cursor && $0.dateKey == workday.localDayKey }),
                          next.kind == .rest {
                        missed.append(.init(generationID: M3AskFirstTransitionCommand.missedRestGenerationID(
                            operationID: identities.closePending, index: missed.count),
                            occurrenceID: next.occurrenceID, planRevision: next.planRevision,
                            startsAt: next.startsAt, endsAt: next.endsAt))
                        cursor = next.endsAt
                    }
                }
                steps.append(.ask(.init(operationID: identities.closePending,
                    reading: .init(wallTime: end, continuousTime: reading.continuousTime),
                    configurationToken: token, expectedSessionRevision: revision,
                    expectedExecutionID: predecessor, expectedPending: pending, replacementPending: replacement,
                    effect: continuing ? .closeAtTrackingEnd : .expireIdle, openingActual: nil,
                    observedMissedRestOccurrences: missed.isEmpty ? nil : missed,
                    observedAt: continuing ? now : nil)))
                currentPending = replacement
                revision += 1
                if continuing { predecessor = nil }
            }
            if let predecessor {
                steps.append(.actual(transition(operationID: identities.closeActual, at: workday.endsAt,
                    start: nil, predecessor: predecessor, runtime: runtime, coverage: oldCoverage, occurrence: nil)))
                revision += 1
            }
        }
        // Both intents share the complete predecessor closure above. A terminal
        // close is explicit, never a caller-truncated full command.
        if intent == .full {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            let c = calendar.dateComponents([.year, .month, .day], from: now)
            guard let year = c.year, let month = c.month, let dayOfMonth = c.day else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
            let day = SelectedDayPlanDate(year: year, month: month, day: dayOfMonth)
            if let window = try configuration.workWindow(on: day, fallbackTimeZone: zone), window.contains(now) {
                guard prior?.workdaySnapshot?.localDayKey != window.localDayKey else {
                    throw M3DataRepositoryError.invalidRuntimeContext
                }
                let candidates = snapshot.plannedOccurrences.filter { $0.dateKey == day.storageKey && $0.startsAt <= now && now < $0.endsAt }
                guard candidates.count <= 1 else { throw M3DataRepositoryError.invalidRuntimeContext }
                let occurrence = candidates.first
                let canEnter = try occurrence.map { occurrence in
                    let finalized = try M3ScheduledRestResolution.hasFinalizedDecision(for: occurrence.occurrenceID, in: snapshot.actionEvents)
                    return !snapshot.actualIntervals.contains { $0.plannedOccurrenceID == occurrence.occurrenceID } && !finalized
                } ?? false
                if let occurrence, canEnter {
                    let plan = try snapshot.planDocuments.first(where: { $0.dateKey == day.storageKey }).map {
                        try JSONDecoder().decode(SelectedDayPlan.self, from: $0.payload)
                    }
                    guard let plan, plan.revision == occurrence.planRevision,
                          let block = plan.blocks.first(where: { $0.id == occurrence.occurrenceID }) else {
                        throw M3DataRepositoryError.invalidRuntimeContext
                    }
                    let policy = block.startPolicyOverride ?? globalPolicy
                    if policy == .askFirst {
                        let details = M3AskFirstPendingDetails(topology: topology, targetKind: occurrence.kind,
                            planRevision: occurrence.planRevision, occurrenceStartsAt: occurrence.startsAt,
                            occurrenceEndsAt: occurrence.endsAt, initialBoundary: now, retryDelay: retryDelay)
                        let offered = M3PendingPayload(generationID: identities.pending, occurrenceID: occurrence.occurrenceID,
                            status: .awaitingDecision, revision: (currentPending?.revision ?? -1) + 1,
                            createdAt: now, updatedAt: now, askFirst: details)
                        steps.append(.ask(.init(operationID: identities.enter, reading: reading,
                            configurationToken: token, expectedSessionRevision: revision, expectedExecutionID: nil,
                            expectedPending: currentPending, replacementPending: offered, effect: .offer,
                            openingActual: .init(executionID: identities.execution, kind: .idle, startedAt: now,
                                endedAt: nil, plannedOccurrenceID: nil, reasonCode: "m3.askFirst.pending",
                                workdaySnapshot: workday(window)))))
                    } else {
                        steps.append(.actual(transition(operationID: identities.enter, at: now,
                            start: .init(executionID: identities.execution, kind: occurrence.kind == .focus ? .focus : .rest,
                                         plannedOccurrenceID: occurrence.occurrenceID),
                            predecessor: nil, runtime: runtime, coverage: window, occurrence: occurrence)))
                    }
                } else {
                    // Workday coverage without a current eligible plan remains Idle.
                    steps.append(.actual(transition(operationID: identities.enter, at: now,
                        start: .init(executionID: identities.execution, kind: .idle, plannedOccurrenceID: nil),
                        predecessor: nil, runtime: runtime, coverage: window, occurrence: nil)))
                }
            }
        }
        guard !steps.isEmpty else { return nil }
        return .init(reading: reading, globalPolicy: globalPolicy, topology: topology, retryDelay: retryDelay,
            identities: identities, expectedSessionRevision: runtime.sessionRevision, configuration: runtime.configuration,
            expectedExecutionID: prior?.executionID, expectedPending: pending,
            predecessorWorkday: prior?.workdaySnapshot, steps: steps)
    }

    static func workday(_ window: WorkWindowMatch) -> M3WorkdaySnapshot {
        .init(ruleID: window.ruleID, ruleRevision: window.ruleRevision, localDayKey: window.localDayKey,
              startsAt: window.startAt, endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier)
    }

    private static func coverage(workday: M3WorkdaySnapshot, configuration: GentleLoopConfiguration,
                                 zone: TimeZone) throws -> WorkWindowMatch {
        guard let day = SelectedDayPlanDate(iso8601Date: workday.localDayKey),
              let coverage = try configuration.workWindow(on: day, fallbackTimeZone: zone),
              self.workday(coverage) == workday else { throw M3DataRepositoryError.invalidRuntimeContext }
        return coverage
    }

    private static func transition(operationID: UUID, at: Date, start: M3ActualStart?, predecessor: UUID?,
                                   runtime: M3RuntimeState, coverage: WorkWindowMatch,
                                   occurrence: M3PlannedOccurrence?) -> M3ActualTransition {
        .init(operationID: operationID, at: at, start: start, runtimeContext: .init(
            requestKind: start == nil ? .leaveTracking : .syncTrackedState,
            targetKind: start?.kind, plannedOccurrenceID: start?.plannedOccurrenceID,
            expectedPredecessor: predecessor.map { .execution($0) } ?? .noOpenActual,
            deviceID: runtime.deviceID, configurationToken: runtime.configuration.base64EncodedString(),
            dateKey: coverage.localDayKey, coverageStartAt: coverage.startAt, coverageEndAt: coverage.endAt,
            coverageRuleID: coverage.ruleID, coverageRuleRevision: coverage.ruleRevision,
            coverageLocalDayKey: coverage.localDayKey, coverageTimeZoneIdentifier: coverage.timeZoneIdentifier,
            coverageUTCOffsetAtStart: coverage.utcOffsetAtStart, boundOccurrence: occurrence))
    }
}

/// Keeps the immutable batch after either a rollback or lost acknowledgment.
/// Calls are serialized even when a deadline and a user action arrive together.
final class M3DayBoundaryOperationOwner: @unchecked Sendable {
    private let lock = NSLock()
    private struct Pending {
        let command: M3DayBoundaryCommand
        let intent: M3DayBoundaryIntent
    }
    private var pending: Pending?

    func advance(repository: any M3DataRepository, at reading: ClockReading,
                 globalPolicy: SelectedDayPlanStartPolicy, topology: M3AskFirstTopology,
                 retryDelay: M3AskFirstRetryDelay) throws -> M3DayBoundaryReceipt? {
        try lock.withLock {
            let service = M3DayBoundaryService(repository: repository)
            if pending == nil {
                pending = try service.prepare(at: reading, globalPolicy: globalPolicy,
                    topology: topology, retryDelay: retryDelay).map { Pending(command: $0, intent: .full) }
            }
            return try applyPending(repository: repository)
        }
    }

    /// Normal producers qualify this exact observation before entering here.
    /// The canonical writer still re-derives/CASes the complete batch at commit.
    func advance(repository: any M3DataRepository, observedSnapshot: M3DataSnapshot,
                 at reading: ClockReading, globalPolicy: SelectedDayPlanStartPolicy,
                 topology: M3AskFirstTopology, retryDelay: M3AskFirstRetryDelay) throws -> M3DayBoundaryReceipt? {
        try advanceQualified(repository: repository, snapshot: observedSnapshot, reading: reading,
            globalPolicy: globalPolicy, topology: topology, retryDelay: retryDelay, intent: .full)
    }

    /// Explicit terminal capability, kept off the generic repository protocol.
    func advance(repository: CoreDataM3DataRepository, observedSnapshot: M3DataSnapshot,
                 at reading: ClockReading, globalPolicy: SelectedDayPlanStartPolicy,
                 topology: M3AskFirstTopology, retryDelay: M3AskFirstRetryDelay,
                 intent: M3DayBoundaryIntent) throws -> M3DayBoundaryReceipt? {
        try advanceQualified(repository: repository, snapshot: observedSnapshot, reading: reading,
            globalPolicy: globalPolicy, topology: topology, retryDelay: retryDelay, intent: intent)
    }

    private func advanceQualified(repository: any M3DataRepository, snapshot: M3DataSnapshot,
                                  reading: ClockReading, globalPolicy: SelectedDayPlanStartPolicy,
                                  topology: M3AskFirstTopology, retryDelay: M3AskFirstRetryDelay,
                                  intent: M3DayBoundaryIntent) throws -> M3DayBoundaryReceipt? {
        try lock.withLock {
            if pending == nil {
                pending = try M3DayBoundaryService.prepare(snapshot: snapshot, reading: reading,
                    globalPolicy: globalPolicy, topology: topology, retryDelay: retryDelay,
                    identities: .init(), intent: intent).map { Pending(command: $0, intent: intent) }
            }
            return try applyPending(repository: repository)
        }
    }

    private func applyPending(repository: any M3DataRepository) throws -> M3DayBoundaryReceipt? {
        guard let operation = pending else { return nil }
        let result: M3DayBoundaryReceipt
        switch operation.intent {
        case .full: result = try repository.applyDayBoundary(command: operation.command)
        case .closePredecessorOnly:
            guard let native = repository as? CoreDataM3DataRepository else {
                throw M3DataRepositoryError.invalidRuntimeContext
            }
            result = try native.applyDayBoundary(command: operation.command, intent: operation.intent)
        }
        pending = nil
        return result
    }

    var hasUnacknowledgedOperation: Bool { lock.withLock { pending != nil } }
    var unacknowledgedCommand: M3DayBoundaryCommand? { lock.withLock { pending?.command } }
    var unacknowledgedIntent: M3DayBoundaryIntent? { lock.withLock { pending?.intent } }
}
