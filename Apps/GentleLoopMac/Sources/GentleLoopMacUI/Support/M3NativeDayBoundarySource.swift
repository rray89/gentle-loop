import Foundation
import GentleLoopCore

/// Explicit caller evidence; this is not a persisted Settings authorization or
/// an A17 running marker. Ordinary bootstrap does not construct this context.
struct M3NativeDayBoundaryContext: Equatable, Sendable {
    enum Mode: Equatable, Sendable { case normalRunning, recoveryRequired, lifecycleOwned, unknown }
    enum Policy: Equatable, Sendable {
        case askFirst, authorizedAutomatic(UUID), unknown
        var value: SelectedDayPlanStartPolicy? {
            switch self {
            case .askFirst: .askFirst
            case .authorizedAutomatic: .automatic
            case .unknown: nil
            }
        }
    }

    let storeURL: URL
    let deviceID: UUID
    let generation: UUID
    let mode: Mode
    let policy: Policy
    let topology: M3AskFirstTopology
    let retryDelay: M3AskFirstRetryDelay
    let coverage: M3NativeDayBoundaryCoverage
}

/// Two resolved civil days bound to the configuration that supplied them.
/// A caller replaces this value when authority changes or the horizon ends.
struct M3NativeDayBoundaryCoverage: Equatable, Sendable {
    let generation: UUID
    let configuration: Data
    let firstDay: SelectedDayPlanDate
    let secondDay: SelectedDayPlanDate
    let startsAt: Date
    let endsAt: Date
    let windows: [WorkWindowMatch]

    var terminalWorkday: M3WorkdaySnapshot? {
        windows.first { $0.localDayKey == secondDay.storageKey && $0.endAt == endsAt }
            .map(M3DayBoundaryService.workday)
    }

    static func persisted(_ origin: M3NativeSessionOrigin, configuration: Data) throws -> Self {
        let saved = origin.coverage
        guard saved.days.count == 3,
              let first = SelectedDayPlanDate(iso8601Date: saved.days[1].dateKey),
              let second = SelectedDayPlanDate(iso8601Date: saved.days[2].dateKey),
              let zone = TimeZone(identifier: saved.anchor) else { throw M3NativeDayBoundaryError.invalidCoverage }
        let windows = saved.days.compactMap(\.workday).map { w in
            WorkWindowMatch(ruleID: w.ruleID, ruleRevision: w.ruleRevision, localDayKey: w.localDayKey,
                startAt: w.startsAt, endAt: w.endsAt, timeZoneIdentifier: saved.anchor,
                utcOffsetAtStart: zone.secondsFromGMT(for: w.startsAt))
        }
        return .init(generation: origin.lineageID, configuration: configuration, firstDay: first, secondDay: second,
            startsAt: saved.startsAt, endsAt: saved.endsAt, windows: windows)
    }

    static func resolve(snapshot: M3DataSnapshot, firstDay: SelectedDayPlanDate,
                        generation: UUID = UUID()) throws -> Self {
        guard firstDay.isValid, let runtime = snapshot.runtime else {
            throw M3NativeDayBoundaryError.invalidCoverage
        }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        try configuration.validate()
        guard let identifier = configuration.workdayCalendar?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: identifier) else {
            throw M3NativeDayBoundaryError.invalidCoverage
        }
        let second = try WorkdayCalendar.day(after: firstDay)
        return .init(generation: generation, configuration: runtime.configuration,
            firstDay: firstDay, secondDay: second,
            startsAt: try SelectedDayPlanTime.instant(on: firstDay, minute: 0, in: zone),
            endsAt: try SelectedDayPlanTime.instant(on: second, minute: 1440, in: zone),
            windows: try [firstDay, second].compactMap { try configuration.workWindow(on: $0, fallbackTimeZone: zone) })
    }
}

enum M3NativeDayBoundaryError: Error, Equatable {
    case invalidClock, invalidContext, invalidCoverage, invalidEvidence, storeIdentityMismatch
    case authorityChanged, stalePendingQualification, repositoryUnavailable, repositoryRejected
}

enum M3NativeDayBoundaryDeferral: Equatable, Sendable {
    case contextUnavailable, recoveryRequired, lifecycleOwned, protectionUnavailable, policyUnavailable
    case clockBeforeEvidence, needsCoverage
}

struct M3NativeDayBoundaryEdge: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case workdayStart, trackingEnd }
    let kind: Kind
    let workday: M3WorkdaySnapshot
    let at: Date
}

/// Revision/identity observations, not a second in-memory store authority.
struct M3NativeDayBoundaryAuthority: Equatable, Sendable {
    let context: M3NativeDayBoundaryContext
    let configuration: Data
    let sessionRevision: Int
    let executionID: UUID?
    let plans: [M3PlanDocument]
    let occurrences: [M3PlannedOccurrence]
}

struct M3NativeDayBoundaryObservation: Sendable {
    let snapshot: M3DataSnapshot
    let reading: ClockReading
    let authority: M3NativeDayBoundaryAuthority
    let deferral: M3NativeDayBoundaryDeferral?
    let shouldAdvance: Bool
    let intent: M3DayBoundaryIntent
    let nextEdge: M3NativeDayBoundaryEdge?
}

/// Computes only Workday edges. It neither generates plans nor selects block,
/// reminder, protection-stability, checkpoint or Pending-retry deadlines.
enum M3NativeDayBoundarySource {
    @MainActor static func observe(snapshot: M3DataSnapshot, reading: ClockReading, storeURL: URL,
                        context: M3NativeDayBoundaryContext, runningProof: M3NativeRunningProof? = nil) throws -> M3NativeDayBoundaryObservation {
        let now = reading.wallTime
        guard M3NativeWire.valid(reading) else {
            throw M3NativeDayBoundaryError.invalidClock
        }
        guard storeURL.standardizedFileURL == context.storeURL.standardizedFileURL else {
            throw M3NativeDayBoundaryError.storeIdentityMismatch
        }
        guard let runtime = snapshot.runtime, runtime.session == nil, runtime.onboarding == nil,
              runtime.deviceID == context.deviceID, runtime.sessionRevision >= 0,
              runtime.sessionRevision < Int.max - 3 else { throw M3NativeDayBoundaryError.invalidContext }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        try configuration.validate()
        let native = try M3NativeReceiptAuthority.audit(snapshot)
        let coverage = try native.map { try M3NativeDayBoundaryCoverage.persisted($0.origin, configuration: runtime.configuration) }
            ?? M3NativeDayBoundaryCoverage.resolve(snapshot: snapshot,
                firstDay: context.coverage.firstDay, generation: context.coverage.generation)
        guard coverage == context.coverage else { throw M3NativeDayBoundaryError.invalidCoverage }
        try WorkdayMutationPolicy.validateNativePlans(snapshot.planDocuments,
            occurrences: snapshot.plannedOccurrences, within: configuration)
        try validateEvidence(snapshot)
        let open = snapshot.actualIntervals.first { $0.endedAt == nil }
        guard runtime.activeExecutionID == open?.executionID else { throw M3NativeDayBoundaryError.invalidEvidence }
        if let open {
            guard let workday = open.workdaySnapshot,
                  let date = SelectedDayPlanDate(iso8601Date: workday.localDayKey),
                  let zone = TimeZone(identifier: workday.timeZoneIdentifier),
                  workday.timeZoneIdentifier == configuration.workdayCalendar?.anchorTimeZoneIdentifier,
                  let window = try configuration.workWindow(on: date, fallbackTimeZone: zone),
                  M3DayBoundaryService.workday(window) == workday else {
                throw M3NativeDayBoundaryError.invalidEvidence
            }
        }
        let authority = M3NativeDayBoundaryAuthority(context: context, configuration: runtime.configuration,
            sessionRevision: runtime.sessionRevision, executionID: runtime.activeExecutionID,
            plans: snapshot.planDocuments, occurrences: snapshot.plannedOccurrences)
        func observation(_ reason: M3NativeDayBoundaryDeferral? = nil, advance: Bool = false,
                         edge: M3NativeDayBoundaryEdge? = nil,
                         intent: M3DayBoundaryIntent = .full) -> M3NativeDayBoundaryObservation {
            .init(snapshot: snapshot, reading: reading, authority: authority,
                  deferral: reason, shouldAdvance: advance, intent: intent, nextEdge: edge)
        }
        if let native {
            if native.latest.lifecycleState.map({ $0.mode != .interactive }) == true { return observation(.lifecycleOwned) }
            guard context.generation == native.origin.lineageID,
                  try runningProof?.admits(snapshot: snapshot, storeURL: storeURL) == true else {
                return observation(.recoveryRequired)
            }
            guard now >= native.latest.checkpoint.at,
                  reading.continuousTime.scopeID == native.latest.command.reading.continuousTime.scopeID,
                  reading.continuousTime.seconds >= native.latest.command.reading.continuousTime.seconds else {
                return observation(.clockBeforeEvidence)
            }
            guard now <= native.origin.coverage.endsAt else { return observation(.needsCoverage) }
        }
        switch context.mode {
        case .normalRunning: break
        case .recoveryRequired: return observation(.recoveryRequired)
        case .lifecycleOwned: return observation(.lifecycleOwned)
        case .unknown: return observation(.contextUnavailable)
        }
        guard context.policy.value != nil else { return observation(.policyUnavailable) }
        guard !snapshot.lifecycleIntervals.contains(where: { $0.endedAt == nil }),
              open.map({ ![.away, .unknown, .unavailable].contains($0.kind) }) ?? true else {
            return observation(.lifecycleOwned)
        }
        // No live foreground evidence is invented in this slice. Conservatively
        // defer all edges while selected protection or its terminal owner exists.
        let qualifiedEnrollment = native?.context.effectiveProtection != nil && native?.context.protection?.waiting == false
        guard configuration.protectedApplications.isEmpty || qualifiedEnrollment,
              try M3ProtectedRestState.current(in: snapshot.actionEvents)?.ownsDelay != true else {
            return observation(.protectionUnavailable)
        }
        let evidenceDates = snapshot.actualIntervals.flatMap { [$0.startedAt] + [$0.endedAt].compactMap { $0 } }
            + snapshot.actionEvents.map(\.occurredAt)
        guard evidenceDates.allSatisfy({ $0 <= now }) else { return observation(.clockBeforeEvidence) }
        if now >= coverage.endsAt {
            if native != nil {
                guard now == coverage.endsAt, open != nil else { return observation(.needsCoverage) }
                return observation(advance: true, intent: .closePredecessorOnly)
            }
            // The admitted second-day hard stop is still owed at/after its
            // exact coverage end. It cannot authorize a third-day entry.
            guard let terminal = coverage.terminalWorkday, open?.workdaySnapshot == terminal else {
                return observation(.needsCoverage)
            }
            return observation(advance: true, intent: .closePredecessorOnly)
        }
        let inHorizon = now >= coverage.startsAt
        let needsClose = open?.workdaySnapshot.map { now >= $0.endsAt } ?? false
        let needsEntry = open == nil && coverage.windows.contains { $0.contains(now) }
        var edges = coverage.windows.flatMap { window in
            [M3NativeDayBoundaryEdge(kind: .workdayStart, workday: M3DayBoundaryService.workday(window), at: window.startAt),
             .init(kind: .trackingEnd, workday: M3DayBoundaryService.workday(window), at: window.endAt)]
        }
        if let workday = open?.workdaySnapshot {
            edges.append(.init(kind: .trackingEnd, workday: workday, at: workday.endsAt))
        }
        let next = edges.filter { $0.at > now }.min { $0.at < $1.at }
        return observation(advance: inHorizon && (needsClose || needsEntry), edge: next)
    }

    /// The existing canonical writer performs its full validation/CAS at apply.
    /// This read seam also refuses unknown receipt formats before scheduling.
    private static func validateEvidence(_ snapshot: M3DataSnapshot) throws {
        if M3NativeWire.contains(snapshot) {
            _ = try M3NativeReceiptAuthority.audit(snapshot)
            try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
            return
        }
        let actuals = snapshot.actualIntervals.sorted { $0.startedAt < $1.startedAt }
        guard Set(actuals.map(\.executionID)).count == actuals.count,
              actuals.filter({ $0.endedAt == nil }).count <= 1 else {
            throw M3NativeDayBoundaryError.invalidEvidence
        }
        for (index, actual) in actuals.enumerated() {
            guard actual.startedAt.timeIntervalSinceReferenceDate.isFinite,
                  actual.endedAt.map({ $0.timeIntervalSinceReferenceDate.isFinite && $0 > actual.startedAt }) ?? true,
                  index == 0 || actuals[index - 1].endedAt.map({ $0 <= actual.startedAt }) == true else {
                throw M3NativeDayBoundaryError.invalidEvidence
            }
        }
        try M3DayBoundaryAuthority.validateLedger(snapshot.actionReceipts, runtimeRevision: snapshot.runtime?.sessionRevision)
        try CoreDataM3DataRepository.validateDayBoundaryActualAudit(snapshot)
        _ = try M3PendingPayload.current(in: snapshot.actionEvents)
        let decoder = JSONDecoder()
        for receipt in snapshot.actionReceipts {
            if M3DayBoundaryAuthority.hasRequestFormatMarker(in: receipt.requestData) { continue }
            if M3RestExtensionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                let command = try decoder.decode(M3RestExtensionCommand.self, from: receipt.requestData)
                guard command.operationID == receipt.operationID else { throw M3NativeDayBoundaryError.invalidEvidence }
                try command.validateShape()
            } else if let command = try? decoder.decode(M3ActualTransition.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID, let context = command.runtimeContext else {
                    throw M3NativeDayBoundaryError.invalidEvidence
                }
                try context.validateShape(for: command)
            } else if let command = try? decoder.decode(M3AskFirstTransitionCommand.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID else { throw M3NativeDayBoundaryError.invalidEvidence }
                try command.validateShape()
            } else if let command = try? decoder.decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID else { throw M3NativeDayBoundaryError.invalidEvidence }
                try command.validateShape()
            } else if let command = try? decoder.decode(M3ProtectedRestTransitionCommand.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID else { throw M3NativeDayBoundaryError.invalidEvidence }
                try command.validateShape()
            } else { throw M3NativeDayBoundaryError.invalidEvidence }
        }
    }
}
