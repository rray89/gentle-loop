import Foundation

import GentleLoopCore

public protocol SessionSnapshotStoring: Sendable {
    var permitsLegacyHistoryManagement: Bool { get }
    func load() throws -> SessionSnapshot?
    func save(_ snapshot: SessionSnapshot) throws
    func replaceForReset(_ snapshot: SessionSnapshot) throws
    func adoptExternalReset(sessionRevision: Int) throws
}

public extension SessionSnapshotStoring {
    var permitsLegacyHistoryManagement: Bool { true }
    func replaceForReset(_ snapshot: SessionSnapshot) throws {
        try save(snapshot)
    }

    func adoptExternalReset(sessionRevision: Int) throws {}
}

public enum SessionSnapshotStoreError: Error, Equatable {
    case unsupportedSchemaVersion(Int)
    case invalidSnapshot
}

public struct FileSessionSnapshotStore: SessionSnapshotStoring, Sendable {
    private struct VersionEnvelope: Decodable {
        let schemaVersion: Int
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    static func validate(_ snapshot: SessionSnapshot) throws {
        guard Self.isSemanticallyValid(snapshot) else {
            throw SessionSnapshotStoreError.invalidSnapshot
        }
    }

    public func load() throws -> SessionSnapshot? {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        let primaryExists = FileManager.default.fileExists(
            atPath: url.path
        )
        guard primaryExists else {
            guard
                FileManager.default.fileExists(atPath: backupURL.path)
            else {
                return nil
            }
            return try loadSnapshot(at: backupURL)
        }
        do {
            return try loadSnapshot(at: url)
        } catch SessionSnapshotStoreError.unsupportedSchemaVersion(
            let version
        ) {
            throw SessionSnapshotStoreError.unsupportedSchemaVersion(
                version
            )
        } catch let primaryError {
            guard
                FileManager.default.fileExists(atPath: backupURL.path)
            else {
                throw primaryError
            }
            do {
                return try loadSnapshot(at: backupURL)
            } catch {
                throw primaryError
            }
        }
    }

    public func save(_ snapshot: SessionSnapshot) throws {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        try withLegacyAuthorityLock {
            try saveUnderAuthorityLock(snapshot)
        }
    }

    private func saveUnderAuthorityLock(_ snapshot: SessionSnapshot) throws {
        guard Self.isSemanticallyValid(snapshot) else {
            throw SessionSnapshotStoreError.invalidSnapshot
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let data = try Self.encoder.encode(snapshot)
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                _ = try loadSnapshot(at: url)
                let priorData = try Data(contentsOf: url)
                try priorData.write(to: backupURL, options: .atomic)
            } catch SessionSnapshotStoreError.unsupportedSchemaVersion(
                let version
            ) {
                throw SessionSnapshotStoreError.unsupportedSchemaVersion(
                    version
                )
            } catch {
                // A malformed primary is never promoted over the existing
                // last-known-good backup.
            }
        }
        try data.write(to: url, options: .atomic)
    }

    public func replaceForReset(_ snapshot: SessionSnapshot) throws {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        try withLegacyAuthorityLock {
            try replaceForResetUnderAuthorityLock(snapshot)
        }
    }

    private func replaceForResetUnderAuthorityLock(
        _ snapshot: SessionSnapshot
    ) throws {
        guard Self.isSemanticallyValid(snapshot) else {
            throw SessionSnapshotStoreError.invalidSnapshot
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try Self.encoder.encode(snapshot)
        try data.write(to: backupURL, options: .atomic)
        try data.write(to: url, options: .atomic)
    }

    private func withLegacyAuthorityLock<T>(
        _ body: () throws -> T
    ) throws -> T {
        try FileSelectedDayPlanStore.withAuthorityLock(
            at: url.deletingLastPathComponent().appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            ),
            body
        )
    }

    private var backupURL: URL {
        url.deletingPathExtension()
            .appendingPathExtension("backup.json")
    }

    private func loadSnapshot(at sourceURL: URL) throws -> SessionSnapshot {
        let data = try Data(contentsOf: sourceURL)
        return try Self.decodeSnapshot(from: data)
    }

    static func decodeSnapshot(from data: Data) throws -> SessionSnapshot {
        let version = try Self.decoder.decode(
            VersionEnvelope.self,
            from: data
        )
        guard
            version.schemaVersion >= 1,
            version.schemaVersion
                <= SessionSnapshot.currentSchemaVersion
        else {
            throw SessionSnapshotStoreError.unsupportedSchemaVersion(
                version.schemaVersion
            )
        }
        if
            version.schemaVersion == SessionSnapshot.currentSchemaVersion,
            !Self.hasCurrentSchemaKeys(in: data)
        {
            throw SessionSnapshotStoreError.invalidSnapshot
        }
        let decodedSnapshot = try Self.decoder.decode(
            SessionSnapshot.self,
            from: data
        )
        let snapshot = decodedSnapshot.migratedToCurrentSchema()
        guard Self.isSemanticallyValid(snapshot) else {
            throw SessionSnapshotStoreError.invalidSnapshot
        }
        return snapshot
    }

    private static func isSemanticallyValid(
        _ snapshot: SessionSnapshot
    ) -> Bool {
        let state = snapshot.state
        guard
            snapshot.schemaVersion == SessionSnapshot.currentSchemaVersion,
            isFinite(snapshot.lastDurableObservation.wallTime),
            snapshot.lastDurableObservation.continuousTime.seconds.isFinite,
            isFinite(snapshot.greatestTrustedWallTime),
            snapshot.lastDurableObservation.wallTime
                <= snapshot.greatestTrustedWallTime,
            TimeZone(identifier: snapshot.timeZoneIdentifier) != nil,
            state.routineCompletedFocusCount >= 0,
            state.routineCompletedFocusCount < Int.max,
            state.routineCadenceSequence >= 0,
            state.routineCadenceSequence < Int.max,
            isValidRoutineState(state),
            isValidScheduleState(state),
            isValidPresenceHistory(state),
            HistoryRetentionPolicy.allCases.contains(
                state.historyRetentionPolicy
            ),
            state.historyDeletionAt.map(isFinite) ?? true,
            state.protectionSuppression.map({
                isFinite($0.suppressedAt)
                    && $0.confidence != .clear
            }) ?? true,
            isValid(state.automation)
        else {
            return false
        }

        var intentIDs = Set<UUID>()
        for completed in state.completedIntents {
            guard
                intentIDs.insert(completed.intent.id).inserted,
                isValid(completed.intent),
                isFinite(completed.endedAt),
                completed.endedAt >= completed.intent.startedAt
            else {
                return false
            }
            if let occurrenceID = completed.intent.routineOccurrenceID {
                guard
                    completed.intent.kind == .timedRest,
                    completed.intent.source == .routine,
                    let outcome = state.completedRoutineOccurrences.first(
                        where: { $0.occurrence.id == occurrenceID }
                    ),
                    outcome.occurrence.workdayInstanceID
                        == completed.intent.workdayInstanceID,
                    outcome.endedAt == completed.endedAt,
                    outcome.reason == completed.reason
                else {
                    return false
                }
            }
            if let occurrenceID = completed.intent.scheduleOccurrenceID {
                guard
                    completed.intent.source == .schedule,
                    let outcome = state.completedScheduleOccurrences.first(
                        where: { $0.occurrence.id == occurrenceID }
                    ),
                    completed.intent.kind
                        == outcome.occurrence.kind.intentKind,
                    outcome.endedAt == completed.endedAt,
                    outcome.reason == completed.reason
                else {
                    return false
                }
            }
        }

        guard let activeIntent = state.activeIntent else {
            return true
        }
        let observation = snapshot.lastDurableObservation
        let anchor = activeIntent.clockAnchor
        guard
            intentIDs.insert(activeIntent.id).inserted,
            isValid(activeIntent),
            observation.continuousTime.scopeID
                == anchor.continuousStartedAt.scopeID,
            observation.continuousTime.seconds
                >= anchor.continuousStartedAt.seconds,
            observation.wallTime >= activeIntent.startedAt
        else {
            return false
        }

        let elapsedSinceAnchor = observation.continuousTime.seconds
            - anchor.continuousStartedAt.seconds
        let accountedElapsed =
            anchor.elapsedDurationBeforeContinuousAnchor
                + elapsedSinceAnchor
        return accountedElapsed.isFinite
            && accountedElapsed >= 0
            && accountedElapsed <= anchor.plannedDuration
    }

    private static func isValid(_ automation: AutomationState) -> Bool {
        switch automation {
        case
            .running,
            .paused(until: .indefinitely),
            .stoppedForLogicalWorkday,
            .suspendedForAccess:
            return true
        case let .paused(until: .date(date)):
            return isFinite(date)
        }
    }

    private static func isValidRoutineState(
        _ state: SessionState
    ) -> Bool {
        var logicalWorkdayIDByInstanceID: [UUID: UUID] = [:]
        for instance in state.workdayInstances {
            guard
                logicalWorkdayIDByInstanceID.updateValue(
                    instance.logicalWorkdayID,
                    forKey: instance.id
                ) == nil,
                instance.ruleRevision >= 0,
                instance.lineageSegment >= 0,
                !instance.localDayKey.isEmpty,
                isFinite(instance.startAt),
                isFinite(instance.endAt),
                instance.startAt < instance.endAt,
                TimeZone(identifier: instance.timeZoneIdentifier) != nil
            else {
                return false
            }
        }
        if
            let currentID = state.currentWorkdayInstanceID,
            logicalWorkdayIDByInstanceID[currentID] == nil
        {
            return false
        }
        if
            let routineLogicalWorkdayID =
                state.routineLogicalWorkdayID,
            !logicalWorkdayIDByInstanceID.values.contains(
                routineLogicalWorkdayID
            )
        {
            return false
        }

        var completedOccurrenceIDs = Set<UUID>()
        for outcome in state.completedRoutineOccurrences {
            guard
                completedOccurrenceIDs
                    .insert(outcome.occurrence.id).inserted,
                isValid(
                    outcome.occurrence,
                    logicalWorkdayIDByInstanceID:
                        logicalWorkdayIDByInstanceID
                ),
                isFinite(outcome.endedAt)
            else {
                return false
            }
        }
        if
            let pending = state.pendingRoutineRest,
            completedOccurrenceIDs.contains(pending.id)
                || !isValid(
                    pending,
                    logicalWorkdayIDByInstanceID:
                        logicalWorkdayIDByInstanceID
                )
                || pending.logicalWorkdayID
                    != state.routineLogicalWorkdayID
        {
            return false
        }
        if
            let active = state.activeRoutineRest,
            completedOccurrenceIDs.contains(active.id)
                || active.id == state.pendingRoutineRest?.id
                || !isValid(
                    active,
                    logicalWorkdayIDByInstanceID:
                        logicalWorkdayIDByInstanceID
                )
                || active.logicalWorkdayID
                    != state.routineLogicalWorkdayID
        {
            return false
        }

        if
            let activeOccurrence = state.activeRoutineRest,
            !matchesActiveRest(
                activeOccurrence,
                intent: state.activeIntent
            )
        {
            return false
        }
        if
            state.activeRoutineRest == nil,
            state.activeIntent?.routineOccurrenceID != nil
        {
            return false
        }

        let allIntents = state.completedIntents.map(\.intent)
            + [state.activeIntent].compactMap { $0 }
        for intent in allIntents {
            if
                let workdayID = intent.workdayInstanceID,
                logicalWorkdayIDByInstanceID[workdayID] == nil
            {
                return false
            }
        }
        return true
    }

    private static func isValidScheduleState(
        _ state: SessionState
    ) -> Bool {
        if
            let lastEvaluation = state.lastScheduleEvaluationAt,
            !isFinite(lastEvaluation)
        {
            return false
        }

        var completedSlots = Set<ScheduleLogicalSlotID>()
        for outcome in state.completedScheduleOccurrences {
            guard
                completedSlots.insert(
                    outcome.occurrence.id.logicalSlot
                ).inserted,
                isValid(outcome.occurrence),
                isFinite(outcome.endedAt),
                outcome.endedAt >= outcome.occurrence.scheduledStartAt
            else {
                return false
            }
        }

        if let pending = state.pendingScheduleOccurrence {
            let latestStart = min(
                pending.occurrence.graceEndsAt,
                pending.occurrence.scheduledEndAt
            )
            guard
                !completedSlots.contains(
                    pending.occurrence.id.logicalSlot
                ),
                isValid(pending.occurrence),
                isFinite(pending.eligibleAt),
                pending.eligibleAt
                    >= pending.occurrence.scheduledStartAt,
                (
                    pending.eligibleAt < latestStart
                        || (
                            pending.eligibleAt == latestStart
                                && (
                                    pending.reason
                                        == .protectionBlocked
                                        || pending.reason
                                            == .protectionUnknown
                                )
                        )
                ),
                pending.revision >= 0,
                pending.totalSnoozedDuration.isFinite,
                pending.totalSnoozedDuration >= 0,
                pending.totalSnoozedDuration <= 30 * 60,
                pending.totalProtectionDeferredDuration.isFinite,
                pending.totalProtectionDeferredDuration >= 0,
                pending.totalProtectionDeferredDuration <= 30 * 60,
                state.activeScheduleOccurrence == nil
            else {
                return false
            }
        }

        if let active = state.activeScheduleOccurrence {
            guard
                !completedSlots.contains(active.id.logicalSlot),
                active.id.logicalSlot
                    != state.pendingScheduleOccurrence?
                        .occurrence.id.logicalSlot,
                isValid(active),
                matchesActiveSchedule(
                    active,
                    intent: state.activeIntent
                )
            else {
                return false
            }
        } else if state.activeIntent?.scheduleOccurrenceID != nil {
            return false
        }

        let allIntents = state.completedIntents.map(\.intent)
            + [state.activeIntent].compactMap { $0 }
        for intent in allIntents {
            switch intent.source {
            case .schedule:
                guard intent.scheduleOccurrenceID != nil else {
                    return false
                }
            case .manual, .routine:
                guard intent.scheduleOccurrenceID == nil else {
                    return false
                }
            }
        }

        let hasOccurrenceState =
            state.pendingScheduleOccurrence != nil
                || state.activeScheduleOccurrence != nil
                || !state.completedScheduleOccurrences.isEmpty
        return !hasOccurrenceState
            || state.lastScheduleEvaluationAt != nil
    }

    private static func isValidPresenceHistory(
        _ state: SessionState
    ) -> Bool {
        let workdays = Dictionary(
            uniqueKeysWithValues: state.workdayInstances.map {
                ($0.id, $0)
            }
        )
        var transitionIDs = Set<UUID>()
        var latestByWorkday: [UUID: PresenceTransition] = [:]
        for transition in state.presenceTransitions {
            guard
                transitionIDs.insert(transition.id).inserted,
                transition.at.timeIntervalSinceReferenceDate.isFinite,
                let workday = workdays[transition.workdayInstanceID],
                transition.at >= workday.startAt,
                transition.at <= workday.endAt
            else {
                return false
            }
            if
                let latest = latestByWorkday[
                    transition.workdayInstanceID
                ],
                transition.at <= latest.at
            {
                return false
            }
            latestByWorkday[transition.workdayInstanceID] = transition
        }
        return true
    }

    private static func isValid(
        _ occurrence: ScheduleOccurrence
    ) -> Bool {
        occurrence.id.ruleRevision >= 0
            && !occurrence.id.logicalLocalDate.isEmpty
            && isFinite(occurrence.scheduledStartAt)
            && isFinite(occurrence.scheduledEndAt)
            && isFinite(occurrence.graceEndsAt)
            && occurrence.scheduledStartAt < occurrence.scheduledEndAt
            && occurrence.graceEndsAt >= occurrence.scheduledStartAt
            && occurrence.graceEndsAt.timeIntervalSince(
                occurrence.scheduledStartAt
            ) <= 30 * 60
            && TimeZone(identifier: occurrence.timeZoneIdentifier) != nil
            && occurrence.totalSnoozedDuration.isFinite
            && occurrence.totalSnoozedDuration >= 0
            && occurrence.totalSnoozedDuration <= 30 * 60
    }

    private static func isValid(
        _ occurrence: RoutineRestOccurrence,
        logicalWorkdayIDByInstanceID: [UUID: UUID]
    ) -> Bool {
        occurrence.revision >= 0
            && occurrence.cadenceSequence > 0
            && occurrence.plannedDuration.isFinite
            && occurrence.plannedDuration > 0
            && isFinite(occurrence.scheduledStartAt)
            && isFinite(occurrence.latestStartAt)
            && occurrence.scheduledStartAt <= occurrence.latestStartAt
            && occurrence.totalSnoozedDuration.isFinite
            && occurrence.totalSnoozedDuration >= 0
            && occurrence.totalSnoozedDuration <= 30 * 60
            && occurrence.totalProtectionDeferredDuration.isFinite
            && occurrence.totalProtectionDeferredDuration >= 0
            && occurrence.totalProtectionDeferredDuration <= 30 * 60
            && occurrence.pendingProtectionConfidence != .clear
            && occurrence.totalExtendedDuration.isFinite
            && occurrence.totalExtendedDuration >= 0
            && occurrence.totalExtendedDuration <= 15 * 60
            && logicalWorkdayIDByInstanceID[
                occurrence.workdayInstanceID
            ] == occurrence.logicalWorkdayID
    }

    static func hasCurrentSchemaKeys(in data: Data) -> Bool {
        guard
            let root = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
            let state = root["state"] as? [String: Any]
        else {
            return false
        }
        let requiredStateKeys = [
            "activeIntent",
            "automation",
            "completedIntents",
            "routineCompletedFocusCount",
            "routineCadenceSequence",
            "routineLogicalWorkdayID",
            "workdayInstances",
            "currentWorkdayInstanceID",
            "pendingRoutineRest",
            "activeRoutineRest",
            "completedRoutineOccurrences",
            "pendingScheduleOccurrence",
            "activeScheduleOccurrence",
            "completedScheduleOccurrences",
            "lastScheduleEvaluationAt",
            "presenceTransitions",
            "historyRetentionPolicy",
            "historyDeletionAt",
            "protectionSuppression",
            "commandResultsByID",
        ]
        guard requiredStateKeys.allSatisfy(state.keys.contains) else {
            return false
        }

        let intents = (state["completedIntents"] as? [[String: Any]] ?? [])
            .compactMap { $0["intent"] as? [String: Any] }
            + [state["activeIntent"] as? [String: Any]].compactMap { $0 }
        let requiredIntentKeys = [
            "id",
            "kind",
            "source",
            "clockAnchor",
            "workdayInstanceID",
            "routineOccurrenceID",
            "scheduleOccurrenceID",
        ]
        guard intents.allSatisfy({
            requiredIntentKeys.allSatisfy($0.keys.contains)
        }) else {
            return false
        }

        var occurrences = [
            state["pendingRoutineRest"] as? [String: Any],
            state["activeRoutineRest"] as? [String: Any],
        ].compactMap { $0 }
        let completedOccurrences =
            state["completedRoutineOccurrences"] as? [[String: Any]] ?? []
        occurrences.append(contentsOf: completedOccurrences.compactMap {
            $0["occurrence"] as? [String: Any]
        })
        guard occurrences.allSatisfy({
            $0.keys.contains("totalProtectionDeferredDuration")
        }) else {
            return false
        }
        guard
            let pendingSchedule =
                state["pendingScheduleOccurrence"]
                    as? [String: Any]
        else {
            return true
        }
        return pendingSchedule.keys.contains("revision")
            && pendingSchedule.keys.contains(
                "totalProtectionDeferredDuration"
            )
    }

    private static func matchesActiveRest(
        _ occurrence: RoutineRestOccurrence,
        intent: Intent?
    ) -> Bool {
        guard let intent else {
            return false
        }
        return intent.kind == .timedRest
            && intent.source == .routine
            && intent.routineOccurrenceID == occurrence.id
            && intent.workdayInstanceID == occurrence.workdayInstanceID
            && intent.clockAnchor.plannedDuration
                == occurrence.plannedDuration
                    + occurrence.totalExtendedDuration
    }

    private static func matchesActiveSchedule(
        _ occurrence: ScheduleOccurrence,
        intent: Intent?
    ) -> Bool {
        guard let intent else {
            return false
        }
        return intent.source == .schedule
            && intent.kind == occurrence.kind.intentKind
            && intent.scheduleOccurrenceID == occurrence.id
            && intent.plannedEnd
                == occurrence.scheduledEndAt.addingTimeInterval(
                    intent.totalExtendedDuration
                )
    }

    private static func isValid(_ intent: Intent) -> Bool {
        let anchor = intent.clockAnchor
        return isFinite(anchor.wallStartedAt)
            && isFinite(intent.plannedEnd)
            && anchor.continuousStartedAt.seconds.isFinite
            && anchor.plannedDuration.isFinite
            && anchor.plannedDuration > 0
            && anchor.elapsedDurationBeforeContinuousAnchor.isFinite
            && anchor.elapsedDurationBeforeContinuousAnchor >= 0
            && anchor.elapsedDurationBeforeContinuousAnchor
                <= anchor.plannedDuration
            && intent.totalExtendedDuration.isFinite
            && intent.totalExtendedDuration >= 0
            && intent.totalExtendedDuration <= 15 * 60
            && intent.totalExtendedDuration <= anchor.plannedDuration
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
