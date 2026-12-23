#if DEBUG
import Foundation
import GentleLoopCore

/// An immutable read session. The fixture writer is detached before this value
/// reaches a view, so a presentation tick cannot read or mutate a repository.
struct M3TodayTimelineLabSession {
    enum Example: String, CaseIterable, Identifiable {
        case sixStates = "Six Actual states"
        case shortExecutions = "Short execution boundary"
        case extendedFocus = "Extended Focus · Pending Rest"
        case nextFocus = "Next Focus · new identity"
        case pendingAway = "Pending Rest → Away"
        case trackingEnd = "Settled tracking end"
        case nontracked = "Non-tracked day"
        case missingEvidence = "Incomplete evidence"
        var id: String { rawValue }
    }

    let example: Example
    let storePath: String
    let snapshot: M3DataSnapshot
    let projection: M3TodayTimelineProjection?
    let errorMessage: String?
    let observedAt: Date
    let snapshotReadCount: Int
    let projectionCount: Int

    @MainActor
    static func openIsolated(example: Example) throws -> Self {
        let root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-a21-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let storeURL = root.appending(path: "a21-timeline.sqlite")
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        do {
            let seed = try M3AskFirstLabScenario.make(identity: UUID())
            let config = try JSONDecoder().decode(GentleLoopConfiguration.self, from: seed.runtime!.configuration)
            let window = try config.workWindow(on: M3AskFirstLabScenario.date,
                                               fallbackTimeZone: M3AskFirstLabScenario.timeZone)!
            let workday = M3WorkdaySnapshot(ruleID: window.ruleID, ruleRevision: window.ruleRevision,
                localDayKey: window.localDayKey, startsAt: window.startAt, endsAt: window.endAt,
                timeZoneIdentifier: window.timeZoneIdentifier)
            let now: Date
            var day = try M3TodayTimelineDay(dateKey: workday.localDayKey,
                timeZoneIdentifier: workday.timeZoneIdentifier, workday: workday)
            switch example {
            case .extendedFocus, .nextFocus:
                try repository.install(seed)
                let scope = UUID()
                func reading(_ offset: TimeInterval) -> ClockReading {
                    .init(wallTime: workday.startsAt.addingTimeInterval(offset),
                          continuousTime: .init(scopeID: scope, seconds: offset))
                }
                let service = M3AskFirstRuntimeService(repository: repository)
                _ = try service.advance(at: reading(0), topology: .asymmetric, retryDelay: .off)
                guard let pending = try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents) else {
                    throw M3TodayTimelineError.invalidEvidence
                }
                _ = try service.startPending(expected: .init(pending), at: reading(60))
                _ = try service.advance(at: reading(1200), topology: .asymmetric, retryDelay: .off)
                _ = try service.advance(at: reading(1800), topology: .asymmetric, retryDelay: .off)
                if example == .nextFocus {
                    _ = try service.advance(at: reading(3000), topology: .asymmetric, retryDelay: .off)
                    now = workday.startsAt.addingTimeInterval(3060)
                } else { now = workday.startsAt.addingTimeInterval(2100) }
            case .pendingAway, .trackingEnd:
                now = try M3TodayTimelineRecordedExamples.prepare(
                    example == .pendingAway ? .pendingAway : .trackingEnd, in: repository)
            case .nontracked:
                try repository.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: []))
                day = try M3TodayTimelineDay(dateKey: "2026-09-13", timeZoneIdentifier: workday.timeZoneIdentifier, workday: nil)
                now = day.start.addingTimeInterval(12 * 3600)
            case .sixStates, .shortExecutions, .missingEvidence:
                let durations: [(M3ActualKind, TimeInterval?)] = example == .shortExecutions
                    ? [(.focus, 4.999), (.rest, 5), (.idle, 0.3), (.away, 0.3), (.focus, nil)]
                    : [(.focus, 1200), (.rest, 600), (.idle, 600), (.away, 600),
                       (.unavailable, 600), (.unknown, 600), (.focus, 600), (.focus, nil)]
                var cursor = workday.startsAt
                var actual: [M3ActualInterval] = []
                var lifecycles: [M3LifecycleInterval] = []
                for (kind, duration) in durations {
                    let end = duration.map { cursor.addingTimeInterval($0) }
                    var evidence: Data?
                    var reasonCode = "synthetic.\(kind.rawValue)"
                    if kind == .away {
                        let lifecycleID = UUID()
                        lifecycles.append(.init(intervalID: lifecycleID, kind: .away, startedAt: cursor,
                            endedAt: end, reasonCode: "synthetic.locked"))
                        evidence = try JSONEncoder().encode(M3AwayActualEvidence(
                            lifecycleIntervalID: lifecycleID, activeReasons: [.locked], signalAt: cursor))
                        reasonCode = "away.synthetic"
                    } else if kind == .unavailable || kind == .unknown {
                        let classification: A17EvidenceClass = kind == .unavailable ? .unavailable : .unknown
                        let reason: A17EvidenceReason = kind == .unavailable ? .cleanExit : .missingMarker
                        evidence = try JSONEncoder().encode(A17RecoverySegmentEvidence(
                            version: 1, checkpointID: UUID(), classification: classification, reason: reason))
                        reasonCode = "a17.lifecycle.\(kind.rawValue)"
                        lifecycles.append(.init(intervalID: UUID(),
                            kind: kind == .unavailable ? .unavailable : .unknown,
                            startedAt: cursor, endedAt: end, reasonCode: reasonCode, evidencePayload: evidence))
                    }
                    actual.append(.init(executionID: UUID(), kind: kind, startedAt: cursor, endedAt: end,
                        plannedOccurrenceID: nil, reasonCode: reasonCode,
                        evidencePayload: evidence, workdaySnapshot: workday))
                    if let end { cursor = end }
                }
                now = cursor.addingTimeInterval(example == .shortExecutions ? 60 : 600)
                if example == .missingEvidence { actual.removeFirst() }
                let runtime = M3RuntimeState(deviceID: seed.runtime!.deviceID,
                    configuration: seed.runtime!.configuration, session: nil, onboarding: nil,
                    activeExecutionID: actual.first(where: { $0.endedAt == nil })?.executionID)
                try repository.install(.init(plannedOccurrences: seed.plannedOccurrences,
                    actualIntervals: actual, runtime: runtime, quarantine: [],
                    planDocuments: seed.planDocuments, lifecycleIntervals: lifecycles,
                    deviceIdentities: seed.deviceIdentities))
            }
            let snapshot = try repository.loadSnapshot()
            // No repository handle survives this boundary, including on a projection error.
            try repository.shutdown()
            let projection: M3TodayTimelineProjection?
            let errorMessage: String?
            do {
                projection = try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: now)
                errorMessage = nil
            } catch {
                projection = nil
                errorMessage = error.localizedDescription
            }
            return .init(example: example, storePath: storeURL.path, snapshot: snapshot,
                projection: projection, errorMessage: errorMessage, observedAt: now,
                snapshotReadCount: 1, projectionCount: 1)
        } catch {
            try? repository.shutdown()
            throw error
        }
    }
}

/// Playback is independent of view sampling. Retain the monotonic origin while
/// hidden; only an explicit playback pause freezes elapsed time.
struct M3TodayTimelineLabClock {
    let origin: Date
    private(set) var elapsed: TimeInterval = 0
    private var resumedAt: TimeInterval?
    var isPlaying: Bool { resumedAt != nil }

    init(origin: Date) { self.origin = origin }

    mutating func setPlaying(_ playing: Bool, uptime: TimeInterval) {
        if playing, resumedAt == nil { resumedAt = uptime }
        if !playing, let resumedAt {
            elapsed += max(0, uptime - resumedAt)
            self.resumedAt = nil
        }
    }
    func now(uptime: TimeInterval) -> Date {
        origin.addingTimeInterval(elapsed + (resumedAt.map { max(0, uptime - $0) } ?? 0))
    }
}

#endif
