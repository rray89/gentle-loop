import Foundation
import OSLog

import GentleLoopCore

public enum SessionPersistenceCoordinatorError: Error, Equatable {
    case recoveryRejected(SessionRejectionReason)
    case commitFailed
    case alreadyShutDown
}

public actor SessionPersistenceCoordinator {
    private static let logger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "persistence"
    )
    public nonisolated let launchState: SessionState
    public private(set) var state: SessionState
    public private(set) var lastDurableObservation: ClockReading
    public private(set) var greatestTrustedWallTime: Date

    private let fileStore: any SessionSnapshotStoring
    private var timeZoneIdentifier: String
    private var processLifecycle: SessionProcessLifecycle
    private var accepting = true

    func suspendForHistory() { accepting = false }
    func resumeUnchangedAfterHistory() { accepting = true }

    /// A completed clear preserves runtime clocks and open activity. Reload its
    /// actual sanitized snapshot/CAS without running launch recovery or writing.
    static func resumeAfterHistory(fileStore: any SessionSnapshotStoring) throws -> SessionPersistenceCoordinator {
        guard let snapshot = try fileStore.load(), snapshot.processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.commitFailed
        }
        try FileSessionSnapshotStore.validate(snapshot)
        return Self(fileStore: fileStore, state: snapshot.state,
            lastDurableObservation: snapshot.lastDurableObservation,
            greatestTrustedWallTime: snapshot.greatestTrustedWallTime,
            timeZoneIdentifier: snapshot.timeZoneIdentifier)
    }

    private init(
        fileStore: any SessionSnapshotStoring,
        state: SessionState,
        lastDurableObservation: ClockReading,
        greatestTrustedWallTime: Date,
        timeZoneIdentifier: String
    ) {
        self.fileStore = fileStore
        launchState = state
        self.state = state
        self.lastDurableObservation = lastDurableObservation
        self.greatestTrustedWallTime = greatestTrustedWallTime
        self.timeZoneIdentifier = timeZoneIdentifier
        processLifecycle = .running
    }

    public static func open(
        fileStore: any SessionSnapshotStoring,
        initialState: SessionState,
        launchReading: ClockReading,
        timeZoneIdentifier: String,
        makeID: () -> UUID
    ) throws -> SessionPersistenceCoordinator {
        let persisted = try fileStore.load()
        var state = persisted?.state ?? initialState

        if
            let persisted,
            persisted.processLifecycle == .running,
            persisted.state.activeIntent != nil
                || persisted.state.pendingRoutineRest != nil
                || persisted.state.pendingScheduleOccurrence != nil
        {
            let reduction = SessionReducer.reduce(
                state,
                command: SessionCommand(
                    id: makeID(),
                    clock: launchReading,
                    action: .reconcileUncleanRelaunch(
                        UncleanRelaunchContext(
                            lastDurableObservation:
                                persisted.lastDurableObservation,
                            greatestTrustedWallTime:
                                persisted.greatestTrustedWallTime
                        )
                    )
                )
            )
            if case let .rejected(reason) = reduction.result {
                throw SessionPersistenceCoordinatorError
                    .recoveryRejected(reason)
            }
            state = reduction.state
        } else if
            let persisted,
            persisted.processLifecycle == .orderlyShutdown,
            let activeIntent = state.activeIntent,
            launchReading.wallTime >= persisted.greatestTrustedWallTime,
            launchReading.wallTime < activeIntent.plannedEnd
        {
            let elapsedDuration = launchReading.wallTime.timeIntervalSince(
                activeIntent.startedAt
            )
            state.activeIntent = Intent(
                id: activeIntent.id,
                kind: activeIntent.kind,
                source: activeIntent.source,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: activeIntent.startedAt,
                    continuousStartedAt: launchReading.continuousTime,
                    plannedDuration:
                        activeIntent.clockAnchor.plannedDuration,
                    elapsedDurationBeforeContinuousAnchor:
                        elapsedDuration
                ),
                workdayInstanceID: activeIntent.workdayInstanceID,
                routineOccurrenceID: activeIntent.routineOccurrenceID,
                scheduleOccurrenceID:
                    activeIntent.scheduleOccurrenceID,
                totalExtendedDuration:
                    activeIntent.totalExtendedDuration
            )
        } else if
            let persisted,
            persisted.processLifecycle == .orderlyShutdown,
            persisted.state.activeIntent != nil
                || persisted.state.pendingRoutineRest != nil
                || persisted.state.pendingScheduleOccurrence != nil,
            !(
                state.activeIntent == nil
                    && state.pendingScheduleOccurrence != nil
                    && launchReading.wallTime
                        >= persisted.greatestTrustedWallTime
            )
        {
            let reduction = SessionReducer.reduce(
                state,
                command: SessionCommand(
                    id: makeID(),
                    clock: launchReading,
                    action: .reconcileClockDiscontinuity(
                        lastTrustedObservation:
                            persisted.lastDurableObservation
                    )
                )
            )
            if case let .rejected(reason) = reduction.result {
                throw SessionPersistenceCoordinatorError
                    .recoveryRejected(reason)
            }
            state = reduction.state
        }

        if let persisted {
            closeOpenPresenceHistory(
                in: &state,
                at: persisted.lastDurableObservation.wallTime,
                id: makeID()
            )
        }
        let retentionHighWater =
            persisted?.greatestTrustedWallTime
                ?? launchReading.wallTime
        if fileStore.permitsLegacyHistoryManagement {
            HistoryRetentionPruner.prune(
                &state,
                policy: state.historyRetentionPolicy,
                through: retentionHighWater
            )
        }

        let greatestTrustedWallTime = max(
            persisted?.greatestTrustedWallTime ?? launchReading.wallTime,
            launchReading.wallTime
        )
        do {
            try fileStore.save(SessionSnapshot(
                state: state,
                lastDurableObservation: launchReading,
                greatestTrustedWallTime: greatestTrustedWallTime,
                processLifecycle: .running,
                timeZoneIdentifier: timeZoneIdentifier
            ))
        } catch {
            throw SessionPersistenceCoordinatorError.commitFailed
        }
        return SessionPersistenceCoordinator(
            fileStore: fileStore,
            state: state,
            lastDurableObservation: launchReading,
            greatestTrustedWallTime: greatestTrustedWallTime,
            timeZoneIdentifier: timeZoneIdentifier
        )
    }

    public func process(
        _ command: SessionCommand
    ) throws -> SessionReduction {
        if !fileStore.permitsLegacyHistoryManagement {
            switch command.action {
            case .deleteHistory, .setHistoryRetention:
                throw M3HistoryRetentionError.contextUnavailable
            default: break
            }
        }
        guard accepting, processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.alreadyShutDown
        }
        let reduction = SessionReducer.reduce(
            state,
            command: command
        )
        let advancesTrustedClock = reduction.disposition == .executed
            && reduction.result == .applied
        let backdatedAccessRestriction: Bool
        if case .restrictAccess = command.action {
            backdatedAccessRestriction =
                command.issuedAt < lastDurableObservation.wallTime
        } else {
            backdatedAccessRestriction = false
        }
        let nextDurableObservation =
            advancesTrustedClock && !backdatedAccessRestriction
                ? command.clock
                : lastDurableObservation
        let nextGreatestTrustedWallTime = advancesTrustedClock
            ? max(greatestTrustedWallTime, command.clock.wallTime)
            : greatestTrustedWallTime
        try commit(SessionSnapshot(
            state: reduction.state,
            lastDurableObservation: nextDurableObservation,
            greatestTrustedWallTime: nextGreatestTrustedWallTime,
            processLifecycle: .running,
            timeZoneIdentifier: timeZoneIdentifier
        ))
        state = reduction.state
        lastDurableObservation = nextDurableObservation
        greatestTrustedWallTime = nextGreatestTrustedWallTime
        return reduction
    }

    public func checkpoint(
        at reading: ClockReading,
        timeZoneIdentifier: String
    ) throws {
        guard accepting, processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.alreadyShutDown
        }
        let nextGreatestTrustedWallTime = max(
            greatestTrustedWallTime,
            reading.wallTime
        )
        try commit(SessionSnapshot(
            state: state,
            lastDurableObservation: reading,
            greatestTrustedWallTime: nextGreatestTrustedWallTime,
            processLifecycle: .running,
            timeZoneIdentifier: timeZoneIdentifier
        ))
        lastDurableObservation = reading
        greatestTrustedWallTime = nextGreatestTrustedWallTime
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    public func reset(
        to nextState: SessionState,
        at reading: ClockReading,
        timeZoneIdentifier: String
    ) throws {
        guard accepting, processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.alreadyShutDown
        }
        let nextGreatestTrustedWallTime = reading.wallTime
        let snapshot = SessionSnapshot(
            state: nextState,
            lastDurableObservation: reading,
            greatestTrustedWallTime: nextGreatestTrustedWallTime,
            processLifecycle: .running,
            timeZoneIdentifier: timeZoneIdentifier
        )
        do {
            try fileStore.replaceForReset(snapshot)
        } catch {
            throw SessionPersistenceCoordinatorError.commitFailed
        }
        state = nextState
        lastDurableObservation = reading
        greatestTrustedWallTime = nextGreatestTrustedWallTime
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    /// Updates the in-memory coordinator after the repository has committed a
    /// multi-document reset transaction. This deliberately performs no second
    /// persistence write.
    public func adoptExternalReset(
        to nextState: SessionState,
        at reading: ClockReading,
        timeZoneIdentifier: String,
        sessionRevision: Int
    ) throws {
        guard accepting, processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.alreadyShutDown
        }
        do {
            try fileStore.adoptExternalReset(
                sessionRevision: sessionRevision
            )
        } catch {
            throw SessionPersistenceCoordinatorError.commitFailed
        }
        state = nextState
        lastDurableObservation = reading
        greatestTrustedWallTime = reading.wallTime
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    @discardableResult
    public func recordPresence(
        _ bucket: PresenceBucket,
        workdayInstanceID: UUID,
        at reading: ClockReading,
        id: UUID
    ) throws -> SessionState {
        guard accepting, processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.alreadyShutDown
        }
        var nextState = state
        try PresenceHistoryRecorder.record(
            bucket,
            for: workdayInstanceID,
            at: reading.wallTime,
            id: id,
            in: &nextState
        )
        let nextGreatestTrustedWallTime = max(
            greatestTrustedWallTime,
            reading.wallTime
        )
        try commit(SessionSnapshot(
            state: nextState,
            lastDurableObservation: reading,
            greatestTrustedWallTime: nextGreatestTrustedWallTime,
            processLifecycle: .running,
            timeZoneIdentifier: timeZoneIdentifier
        ))
        state = nextState
        lastDurableObservation = reading
        greatestTrustedWallTime = nextGreatestTrustedWallTime
        return nextState
    }

    @discardableResult
    public func backfillPresence(
        _ bucket: PresenceBucket,
        workdayInstanceID: UUID,
        from startDate: Date,
        through reading: ClockReading,
        id: UUID
    ) throws -> SessionState {
        guard accepting, processLifecycle == .running else {
            throw SessionPersistenceCoordinatorError.alreadyShutDown
        }
        var nextState = state
        try PresenceHistoryRecorder.backfill(
            bucket,
            for: workdayInstanceID,
            from: startDate,
            through: reading.wallTime,
            id: id,
            in: &nextState
        )
        let nextGreatestTrustedWallTime = max(
            greatestTrustedWallTime,
            reading.wallTime
        )
        try commit(SessionSnapshot(
            state: nextState,
            lastDurableObservation: reading,
            greatestTrustedWallTime: nextGreatestTrustedWallTime,
            processLifecycle: .running,
            timeZoneIdentifier: timeZoneIdentifier
        ))
        state = nextState
        lastDurableObservation = reading
        greatestTrustedWallTime = nextGreatestTrustedWallTime
        return nextState
    }

    public func markOrderlyShutdown(
        at reading: ClockReading,
        timeZoneIdentifier: String,
        transitionID: UUID
    ) throws {
        guard accepting, processLifecycle == .running else {
            return
        }
        let nextGreatestTrustedWallTime = max(
            greatestTrustedWallTime,
            reading.wallTime
        )
        var nextState = state
        Self.closeOpenPresenceHistory(
            in: &nextState,
            at: reading.wallTime,
            id: transitionID
        )
        try commit(SessionSnapshot(
            state: nextState,
            lastDurableObservation: reading,
            greatestTrustedWallTime: nextGreatestTrustedWallTime,
            processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: timeZoneIdentifier
        ))
        lastDurableObservation = reading
        greatestTrustedWallTime = nextGreatestTrustedWallTime
        state = nextState
        self.timeZoneIdentifier = timeZoneIdentifier
        processLifecycle = .orderlyShutdown
    }

    private func commit(_ snapshot: SessionSnapshot) throws {
        guard accepting else { throw SessionPersistenceCoordinatorError.alreadyShutDown }
        do {
            try fileStore.save(snapshot)
        } catch {
            Self.logger.error(
                "Session snapshot save rejected: \(String(describing: error), privacy: .public)"
            )
            throw SessionPersistenceCoordinatorError.commitFailed
        }
    }

    private static func closeOpenPresenceHistory(
        in state: inout SessionState,
        at date: Date,
        id: UUID
    ) {
        guard
            let latest = state.presenceTransitions.last,
            latest.bucket != .unknown,
            let workday = state.workdayInstances.first(
                where: { $0.id == latest.workdayInstanceID }
            )
        else {
            return
        }
        let boundary = min(max(date, workday.startAt), workday.endAt)
        guard boundary > latest.at else {
            return
        }
        try? PresenceHistoryRecorder.record(
            .unknown,
            for: workday.id,
            at: boundary,
            id: id,
            in: &state
        )
    }
}
