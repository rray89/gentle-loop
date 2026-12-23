#if DEBUG
import Foundation
import GentleLoopCore

/// Detached synthetic evidence only. Service examples finish and shut down
/// their private repository before this value can reach the goals view.
struct M3TodayGoalsLabSession {
    enum Example: String, CaseIterable, Identifiable {
        case balanced = "Three totals · 45m / 10m / 5m"
        case overGoals = "Focus 125% · Rest cap and split"
        case zeroFocus = "No planned Focus"
        case zeroRest = "No planned Rest"
        case zeroBoth = "No planned Focus or Rest"
        case shortAway = "Away only · 4.999 seconds"
        case shortExecutions = "4.999 / 5 second executions"
        case openBelowThreshold = "Open Focus observed at 4.999s"
        case openAtThreshold = "Open Focus observed at 5s"
        case noResponse = "Unanswered Rest · extended Focus"
        case pendingAway = "Prior missed Rest · Pending to Away"
        case protectedFocus = "Protected from Focus · suppressed"
        case protectedIdle = "Protected from Idle · suppressed"
        case nontracked = "Not tracked"
        case missingEvidence = "Unavailable · missing coverage"
        var id: String { rawValue }
    }

    let example: Example
    let snapshot: M3DataSnapshot
    let day: M3TodayTimelineDay
    let observedAt: Date
    let projection: M3TodayGoalsProjection?
    let errorMessage: String?
    let sourceDescription: String

    @MainActor
    static func openIsolated(example: Example) throws -> Self {
        let evidence: Evidence
        switch example {
        case .noResponse, .pendingAway:
            evidence = try pendingEvidence(away: example == .pendingAway)
        case .protectedFocus, .protectedIdle:
            evidence = try protectedEvidence(origin: example == .protectedFocus ? .focus : .idle)
        default:
            evidence = try numericEvidence(example: example)
        }
        let projection: M3TodayGoalsProjection?
        let errorMessage: String?
        do {
            projection = try M3TodayGoalsProjector.project(
                snapshot: evidence.snapshot, day: evidence.day, observedAt: evidence.observedAt
            )
            errorMessage = nil
        } catch {
            projection = nil
            errorMessage = error.localizedDescription
        }
        return .init(example: example, snapshot: evidence.snapshot, day: evidence.day,
                     observedAt: evidence.observedAt, projection: projection,
                     errorMessage: errorMessage, sourceDescription: evidence.sourceDescription)
    }

    private struct Evidence {
        let snapshot: M3DataSnapshot
        let day: M3TodayTimelineDay
        let observedAt: Date
        let sourceDescription: String
    }

    private static func numericEvidence(example: Example) throws -> Evidence {
        let start = M3AskFirstLabScenario.start
        let workday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 1, localDayKey: "2026-09-14",
            startsAt: start, endsAt: start.addingTimeInterval(9 * 3600), timeZoneIdentifier: "GMT")
        let day = try M3TodayTimelineDay(dateKey: workday.localDayKey,
            timeZoneIdentifier: workday.timeZoneIdentifier, workday: example == .nontracked ? nil : workday)
        if example == .nontracked {
            return .init(snapshot: .init(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: []),
                day: day, observedAt: start, sourceDescription: "In-memory synthetic snapshot · no store opened")
        }
        var planned: [M3PlannedOccurrence] = []
        let focusID = UUID(), restID = UUID()
        if example != .zeroFocus && example != .zeroBoth {
            planned.append(.init(occurrenceID: focusID, dateKey: day.dateKey, planRevision: 1, kind: .focus,
                startsAt: start, endsAt: start.addingTimeInterval(3600), anchorTimeZoneIdentifier: "GMT"))
        }
        if example != .zeroRest && example != .zeroBoth {
            planned.append(.init(occurrenceID: restID, dateKey: day.dateKey, planRevision: 1, kind: .rest,
                startsAt: start.addingTimeInterval(3600), endsAt: start.addingTimeInterval(4800),
                anchorTimeZoneIdentifier: "GMT"))
        }
        let durations: [(M3ActualKind, TimeInterval?)]
        let isOpen = example == .openBelowThreshold || example == .openAtThreshold
        if isOpen {
            durations = [(.focus, nil)]
        } else if example == .shortExecutions {
            durations = [(.focus, 4.999), (.rest, 4.999), (.focus, 5), (.rest, 5), (.away, 0.25)]
        } else if example == .shortAway {
            durations = [(.away, 4.999)]
        } else if example == .balanced {
            durations = [(.focus, 2700), (.rest, 600), (.away, 300)]
        } else {
            durations = [(.focus, 4500), (.rest, 600), (.away, 1500)]
        }
        var cursor = start
        var actual: [M3ActualInterval] = []
        var lifecycles: [M3LifecycleInterval] = []
        for (kind, duration) in durations {
            let end = duration.map { cursor.addingTimeInterval($0) }
            var payload: Data?
            if kind == .away {
                let lifecycleID = UUID()
                lifecycles.append(.init(intervalID: lifecycleID, kind: .away, startedAt: cursor,
                    endedAt: end, reasonCode: "a22.synthetic.locked"))
                payload = try JSONEncoder().encode(M3AwayActualEvidence(
                    lifecycleIntervalID: lifecycleID, activeReasons: [.locked], signalAt: cursor))
            }
            let occurrenceID: UUID? = switch kind {
            case .focus: planned.contains(where: { $0.occurrenceID == focusID }) ? focusID : nil
            case .rest: planned.contains(where: { $0.occurrenceID == restID }) ? restID : nil
            default: nil
            }
            actual.append(.init(executionID: UUID(), kind: kind, startedAt: cursor, endedAt: end,
                plannedOccurrenceID: occurrenceID, reasonCode: kind == .away ? "away.a22.synthetic" : "a22.synthetic.\(kind.rawValue)",
                evidencePayload: payload, workdaySnapshot: workday))
            if let end { cursor = end }
        }
        if example == .missingEvidence { actual.removeFirst() }
        let observedAt = isOpen ? start.addingTimeInterval(example == .openBelowThreshold ? 4.999 : 5) : cursor
        return .init(snapshot: .init(plannedOccurrences: planned, actualIntervals: actual, runtime: nil,
            quarantine: [], lifecycleIntervals: lifecycles), day: day, observedAt: observedAt,
            sourceDescription: "In-memory synthetic snapshot · no store opened")
    }

    @MainActor
    private static func pendingEvidence(away: Bool) throws -> Evidence {
        try withIsolatedRepository { repository in
            try repository.install(M3AskFirstLabScenario.make(identity: UUID()))
            let service = M3AskFirstRuntimeService(repository: repository)
            let scopeID = UUID()
            func reading(_ seconds: TimeInterval) -> ClockReading {
                .init(wallTime: M3AskFirstLabScenario.start.addingTimeInterval(seconds),
                      continuousTime: .init(scopeID: scopeID, seconds: seconds))
            }
            _ = try service.advance(at: reading(0), topology: .asymmetric, retryDelay: .off)
            guard let pending = try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents) else {
                throw M3TodayGoalsError.invalidEvidence
            }
            _ = try service.startPending(expected: .init(pending), at: reading(60))
            _ = try service.advance(at: reading(1200), topology: .asymmetric, retryDelay: .off)
            _ = try service.advance(at: reading(1800), topology: .asymmetric, retryDelay: .off)
            let observedAt: Date
            if away {
                let actions = M3RuntimeActionService(repository: repository, admission: M3RuntimeActionService.a03Admission)
                let coordinator = try M3AwayCoordinator(repository: repository,
                    planSelector: ConfigurationM3AwayPlanSelector(repository: repository,
                        fallbackTimeZone: M3AskFirstLabScenario.timeZone),
                    readClock: { reading(1860) }, applyRuntime: { try actions.apply($0) })
                _ = try coordinator.receive(coordinator.makeLabBoundary(
                    change: .reasonsChanged(added: [.locked], removed: []), reading: reading(1860)))
                observedAt = reading(1920).wallTime
            } else {
                _ = try service.advance(at: reading(3000), topology: .asymmetric, retryDelay: .off)
                observedAt = reading(3060).wallTime
            }
            let snapshot = try repository.loadSnapshot()
            return try serviceEvidence(snapshot, at: observedAt)
        }
    }

    @MainActor
    private static func protectedEvidence(origin: M3ProtectedRestLabOrigin) throws -> Evidence {
        try withIsolatedRepository { repository in
            let seed = try M3ProtectedRestLabScenario.makeSnapshot(identity: UUID(), origin: origin, resolution: .nextFocus)
            guard let current = seed.actualIntervals.first, let workday = current.workdaySnapshot else {
                throw M3TodayGoalsError.missingWorkday
            }
            // The A15 Focus seed starts at 09:45. This example explicitly authors
            // the earlier Idle interval before services run, giving full coverage.
            let prefix: [M3ActualInterval] = current.startedAt > workday.startsAt ? [
                .init(executionID: UUID(), kind: .idle, startedAt: workday.startsAt,
                    endedAt: current.startedAt, plannedOccurrenceID: nil,
                    reasonCode: "a22.synthetic.priorIdle", workdaySnapshot: workday)
            ] : []
            try repository.install(.init(plannedOccurrences: seed.plannedOccurrences,
                actualIntervals: prefix + seed.actualIntervals, runtime: seed.runtime, quarantine: seed.quarantine,
                planDocuments: seed.planDocuments, deviceIdentities: seed.deviceIdentities))
            let service = M3ProtectedRestRuntimeService(repository: repository, strategy: .autoStart)
            let scopeID = UUID()
            func reading(_ seconds: TimeInterval) -> ClockReading {
                .init(wallTime: M3ProtectedRestLabScenario.start.addingTimeInterval(seconds),
                      continuousTime: .init(scopeID: scopeID, seconds: seconds))
            }
            _ = try service.observe(.protected(bundleIdentifier: M3ProtectedRestLabScenario.protectedBundleIdentifier),
                                    at: reading(0))
            let end: TimeInterval = origin == .focus ? 35 * 60 : 30 * 60
            _ = try service.finalizeScheduledBoundary(at: reading(end))
            let snapshot = try repository.loadSnapshot()
            return try serviceEvidence(snapshot, at: reading(end).wallTime)
        }
    }

    private static func serviceEvidence(_ snapshot: M3DataSnapshot, at observedAt: Date) throws -> Evidence {
        guard let workday = snapshot.actualIntervals.first?.workdaySnapshot else {
            throw M3TodayGoalsError.missingWorkday
        }
        return .init(snapshot: snapshot, day: try .init(dateKey: workday.localDayKey,
            timeZoneIdentifier: workday.timeZoneIdentifier, workday: workday), observedAt: observedAt,
            sourceDescription: "Synthetic service transitions · private A22 store shut down and removed")
    }

    @MainActor
    private static func withIsolatedRepository<T>(_ operation: (CoreDataM3DataRepository) throws -> T) throws -> T {
        let root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-a22-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "a22-goals.sqlite"))
        defer {
            try? repository.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        let result = try operation(repository)
        try repository.shutdown()
        return result
    }
}
#endif
