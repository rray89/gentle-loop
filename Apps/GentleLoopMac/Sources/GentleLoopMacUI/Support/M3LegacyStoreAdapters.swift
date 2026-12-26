import Foundation
import OSLog

import GentleLoopCore

public struct M3GentleLoopConfigurationStore:
    GentleLoopConfigurationStoring,
    @unchecked Sendable
{
    private struct VersionEnvelope: Decodable { let schemaVersion: Int }
    let repository: CoreDataM3DataRepository
    var observationClock: () -> Date = Date.init
    var timeZone: TimeZone = .current

    public func load() throws -> GentleLoopConfiguration? {
        guard let data = try repository.loadSnapshot().runtime?.configuration else {
            return nil
        }
        let decoder = JSONDecoder()
        let version = try decoder.decode(VersionEnvelope.self, from: data).schemaVersion
        guard (1...GentleLoopConfiguration.currentSchemaVersion).contains(version) else {
            throw GentleLoopConfigurationStoreError.unsupportedSchemaVersion(version)
        }
        let value = try decoder.decode(GentleLoopConfiguration.self, from: data)
        try value.validate()
        return value
    }

    public func save(_ configuration: GentleLoopConfiguration) throws {
        _ = try saveCommitted(configuration)
    }

    /// The committed value can differ from the request: a Workday edit derives
    /// its calendar inside the transaction. Returning that value means a later
    /// read failure cannot leave the caller holding a superseded revision.
    public func saveCommitted(_ configuration: GentleLoopConfiguration) throws -> GentleLoopConfiguration {
        try configuration.validate()
        return try repository.commitWorkdayConfiguration(commitTransform(for: configuration))
    }

    /// What `saveCommitted` would commit now, derived by the same transform
    /// from the same persisted evidence, without writing.
    public func projectedCommit(_ configuration: GentleLoopConfiguration) throws -> GentleLoopConfiguration {
        try configuration.validate()
        return try repository.previewWorkdayConfiguration(commitTransform(for: configuration))
    }

    private func commitTransform(
        for configuration: GentleLoopConfiguration
    ) -> @Sendable (M3RuntimeState, [M3PlanDocument], [M3PlannedOccurrence], Bool) throws -> (Data, GentleLoopConfiguration) {
        { [self] runtime, documents, occurrences, hasActual in
            let decoder = JSONDecoder()
            let current = try decoder.decode(GentleLoopConfiguration.self, from: runtime.configuration)
            let trustedNow = try WorkdayMutationPolicy.trustedNow(observationClock(), session: runtime.session)
            let initial = WorkdayMutationPolicy.permitsInitialEstablishment(current: current, runtime: runtime,
                                                                            documents: documents, hasActual: hasActual)
            let anchorZone = configuration.workdayRules == current.workdayRules ? timeZone
                : try WorkdayMutationPolicy.anchorTimeZone(configuration: current, runtime: runtime, occurrences: occurrences, fallback: timeZone)
            var committed = try configuration.applyingRecurringChange(from: current, at: trustedNow,
                                                                      timeZone: anchorZone, permitsInitialEstablishment: initial)
            if current.workdayCalendar == nil, !initial, var calendar = committed.workdayCalendar {
                calendar.dateSnapshots = try WorkdayMutationPolicy.initialCalendar(configuration: current, runtime: runtime, zone: anchorZone).dateSnapshots
                committed.workdayCalendar = calendar
                try committed.validate()
            }
            try WorkdayMutationPolicy.validateNativePlans(documents, occurrences: occurrences, within: committed)
            return (try Self.encoder.encode(committed), committed)
        }
    }

    public func replaceForReset(_ configuration: GentleLoopConfiguration) throws {
        try configuration.validate()
        let data = try Self.encoder.encode(configuration)
        try repository.updateConfiguration(data) { _, _ in }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

public struct M3OnboardingProgressStore: OnboardingProgressStoring, Sendable {
    let repository: CoreDataM3DataRepository

    public func load() throws -> OnboardingProgress? {
        guard let data = try repository.loadSnapshot().runtime?.onboarding else {
            return nil
        }
        let progress = try JSONDecoder().decode(OnboardingProgress.self, from: data)
        try progress.validate()
        return progress
    }

    public func save(_ progress: OnboardingProgress) throws {
        try progress.validate()
        try repository.updateOnboarding(try Self.encoder.encode(progress))
    }

    public func replaceForReset(_ progress: OnboardingProgress) throws {
        try save(progress)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

public final class M3SessionSnapshotStore:
    SessionSnapshotStoring,
    @unchecked Sendable
{
    public var permitsLegacyHistoryManagement: Bool { repository.permitsLegacyHistoryManagement }
    private static let logger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "persistence"
    )
    private struct VersionEnvelope: Decodable { let schemaVersion: Int }
    let repository: CoreDataM3DataRepository
    private let revisionLock = NSLock()
    private var expectedRevision: Int

    init(repository: CoreDataM3DataRepository) throws {
        self.repository = repository
        guard let runtime = try repository.loadSnapshot().runtime else {
            throw M3DataRepositoryError.storeUnavailable
        }
        expectedRevision = runtime.sessionRevision
    }

    public func load() throws -> SessionSnapshot? {
        guard let runtime = try repository.loadSnapshot().runtime else {
            throw M3DataRepositoryError.storeUnavailable
        }
        revisionLock.withLock { expectedRevision = runtime.sessionRevision }
        guard let data = runtime.session else {
            return nil
        }
        guard !data.isEmpty else { throw SessionSnapshotStoreError.invalidSnapshot }
        let decoder = JSONDecoder()
        let version = try decoder.decode(VersionEnvelope.self, from: data).schemaVersion
        guard (1...SessionSnapshot.currentSchemaVersion).contains(version) else {
            throw SessionSnapshotStoreError.unsupportedSchemaVersion(version)
        }
        let snapshot = try decoder.decode(SessionSnapshot.self, from: data)
            .migratedToCurrentSchema()
        try FileSessionSnapshotStore.validate(snapshot)
        return snapshot
    }

    public func save(_ snapshot: SessionSnapshot) throws {
        try FileSessionSnapshotStore.validate(snapshot)
        let data = try Self.encoder.encode(snapshot)
        let expected = revisionLock.withLock { expectedRevision }
        let permitsLegacyHistoryManagement = permitsLegacyHistoryManagement
        let next: Int
        do {
            next = try repository.updateSession(
                data,
                actualIntervals: try Self.actuals(from: snapshot),
                expectedRevision: expected,
                deletingActuals: { priorData in
                let prior = try priorData.map {
                    try JSONDecoder().decode(
                        SessionSnapshot.self,
                        from: $0
                    ).migratedToCurrentSchema()
                }
                if
                    let cutoff = snapshot.state.historyDeletionAt,
                    cutoff != prior?.state.historyDeletionAt
                {
                    guard permitsLegacyHistoryManagement else {
                        throw M3HistoryRetentionError.contextUnavailable
                    }
                    return .historyClear(cutoff: cutoff)
                }
                let retention = M3ActualDeletionRule.retention(
                    policy: permitsLegacyHistoryManagement
                        ? snapshot.state.historyRetentionPolicy : .forever,
                    through: snapshot.greatestTrustedWallTime
                )
                if
                    let prior,
                    let open = prior.state.activeIntent,
                    !open.wasObservedRunning(at: prior.lastDurableObservation)
                {
                    return .unobserved(executionID: open.id, otherwise: retention)
                }
                return retention
                }
            )
        } catch {
            Self.logger.error(
                "M3 session save rejected: \(String(describing: error), privacy: .public)"
            )
            throw error
        }
        revisionLock.withLock { expectedRevision = next }
    }

    public func replaceForReset(_ snapshot: SessionSnapshot) throws {
        try FileSessionSnapshotStore.validate(snapshot)
        let next = try repository.replaceSessionForReset(
            try Self.encoder.encode(snapshot),
            actualIntervals: try Self.actuals(from: snapshot)
        )
        revisionLock.withLock { expectedRevision = next }
    }

    public func adoptExternalReset(sessionRevision: Int) throws {
        guard sessionRevision >= 0 else {
            throw M3DataRepositoryError.staleRuntimeRevision
        }
        revisionLock.withLock { expectedRevision = sessionRevision }
    }

    static func actuals(
        from snapshot: SessionSnapshot
    ) throws -> [M3ActualInterval] {
        let intents = try snapshot.state.completedIntents.map {
            try interval(intent: $0.intent, endedAt: $0.endedAt)
        }
        return (intents + [try snapshot.state.activeIntent.map {
            try interval(intent: $0, endedAt: nil)
        }].compactMap { $0 }).sorted { $0.startedAt < $1.startedAt }
    }

    private static func interval(intent: Intent, endedAt: Date?) throws -> M3ActualInterval {
        let provenance: M3ActualProvenanceKind
        let payload: Data?
        if let schedule = intent.scheduleOccurrenceID {
            provenance = .schedule
            payload = try encoder.encode(schedule)
        } else if let routine = intent.routineOccurrenceID {
            provenance = .routine
            payload = try encoder.encode(routine)
        } else {
            provenance = .manual
            payload = nil
        }
        return M3ActualInterval(
            executionID: intent.id,
            kind: intent.kind == .focus ? .focus : .rest,
            startedAt: intent.startedAt,
            endedAt: endedAt,
            plannedOccurrenceID: nil,
            provenanceKind: provenance,
            provenancePayload: payload,
            reasonCode: "compatibilitySession"
        )
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

public struct M3SelectedDayPlanStore: SelectedDayPlanStoring, @unchecked Sendable {
    let repository: CoreDataM3DataRepository
    let timeZone: TimeZone
    var observationClock: (() -> Date)? = nil
    /// The fallback `planTimeZones` resolved `timeZone` with. Once no stored
    /// occurrence anchors the plans, a write must match what that fallback
    /// resolves to now, not the anchor `timeZone` was taken from.
    var fallbackTimeZone: TimeZone? = nil
    var resolutionDatabase: M3SelectedDayResolutionDatabase = .system
    /// Whether a load may record started blocks as read-only. A calendar that
    /// scheduled breaks are executing is only read, never changed.
    var recordsPlanLocks: () -> Bool = { true }

    public func load(for date: SelectedDayPlanDate) throws -> SelectedDayPlan? {
        try repository.loadValidatedSelectedDayPlan(for: date,
            observedAt: recordsPlanLocks() ? observationClock?() : nil)
    }

    public func changedDates(comparedTo plans: [SelectedDayPlanDate: SelectedDayPlan]) throws -> Set<SelectedDayPlanDate> {
        try repository.changedPlanDates(comparedTo: plans)
    }

    @discardableResult
    public func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int,
        validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void
    ) throws -> SelectedDayPlan {
        try replace(plan, expectedRevision: expectedRevision, validatingRestoration: { current in
            try validate(current)
            return nil
        })
    }

    @discardableResult
    public func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int,
        validatingRestoration validate: @escaping @Sendable (SelectedDayPlan) throws -> SelectedDayPlanValidatedRestoration?
    ) throws -> SelectedDayPlan {
        do { try plan.validateStructure() } catch let error as SelectedDayPlanValidationError {
            throw SelectedDayPlanStoreError.invalidPlan(error)
        }
        let context = try repository.selectedDayResolutionContext(for: plan.date, expectedRevision: expectedRevision,
            timeZone: timeZone, database: resolutionDatabase)
        return try repository.replacePlanDocument(.init(proposedPlan: plan, expectedContext: context),
                                                  database: resolutionDatabase, fallbackTimeZone: fallbackTimeZone ?? timeZone, validatingRestoration: validate)
    }
}

/// Minute-based reminders are correct only where a plan's persisted
/// occurrences were authored at the same instants in the reminder's zone.
/// A mixed historical store reads other dates in that zone; reminders for
/// those dates are withheld rather than re-timed.
public struct M3SelectedDayPlanOccurrenceTiming: Sendable {
    let repository: CoreDataM3DataRepository

    public func matches(_ plan: SelectedDayPlan, in timeZone: TimeZone) throws -> Bool {
        guard !plan.blocks.isEmpty else { return true }
        let occurrences = try repository.loadPlannedOccurrences(dateKey: plan.date.storageKey)
        guard occurrences.count == plan.blocks.count else { return false }
        let zone = timeZone.identifier
        return plan.blocks.allSatisfy { block in
            guard let occurrence = occurrences.first(where: { $0.occurrenceID == block.id }),
                  (TimeZone(identifier: occurrence.anchorTimeZoneIdentifier)?.identifier
                      ?? occurrence.anchorTimeZoneIdentifier) == zone,
                  let startsAt = try? SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: timeZone),
                  let endsAt = try? SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: timeZone)
            else { return false }
            return occurrence.startsAt == startsAt && occurrence.endsAt == endsAt
        }
    }
}

public struct M3SelectedDayPlanReminderOccurrenceStore:
    SelectedDayPlanReminderOccurrenceStoring,
    Sendable
{
    let repository: CoreDataM3DataRepository

    public func load(for date: SelectedDayPlanDate) throws
        -> [SelectedDayPlanReminderOccurrence]
    {
        guard let document = try repository.loadReminderDocument(
            dateKey: date.storageKey
        ) else { return [] }
        return try JSONDecoder().decode(
            [SelectedDayPlanReminderOccurrence].self,
            from: document.payload
        )
    }

    public func save(_ occurrence: SelectedDayPlanReminderOccurrence) throws {
        try repository.updateReminderDocument(
            dateKey: occurrence.date.storageKey
        ) { payload in
            var values = try payload.map {
                try JSONDecoder().decode(
                    [SelectedDayPlanReminderOccurrence].self,
                    from: $0
                )
            } ?? []
            values.removeAll {
                $0.sourceBlockID == occurrence.sourceBlockID
                    && $0.nextBlockID == occurrence.nextBlockID
            }
            values.append(occurrence)
            return try JSONEncoder().encode(values)
        }
    }
}

public struct M3PlanProposalStore: PlanProposalStoring, Sendable {
    let repository: CoreDataM3DataRepository

    public func load(id: UUID) throws -> Data? {
        try repository.loadPlanProposal(id: id)
    }

    public func save(_ data: Data, id: UUID) throws {
        try repository.savePlanProposal(data, id: id)
    }

    public func remove(id: UUID) throws {
        try repository.removePlanProposal(id: id)
    }
}
