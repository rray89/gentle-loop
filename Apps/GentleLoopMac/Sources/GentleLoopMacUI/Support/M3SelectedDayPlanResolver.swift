import Foundation
import GentleLoopCore

/// Captured under the repository read lock; checked again in the original
/// replacement transaction. Presence and exact configuration bytes matter even
/// when the date/revision has not changed.
struct M3SelectedDayResolutionContext: Equatable, Sendable {
    let date: SelectedDayPlanDate
    let currentPlan: SelectedDayPlan?
    let expectedRevision: Int
    let configuration: Data?
    let anchorTimeZoneIdentifier: String
    let timeZoneDatabaseVersion: String?
}

struct M3SelectedDayPlanReplacement: Sendable {
    let proposedPlan: SelectedDayPlan
    let expectedContext: M3SelectedDayResolutionContext
}

enum M3SelectedDayResolutionError: Error, Equatable, Sendable {
    case contextUnavailable
    case staleContext
    case databaseUnavailable
    case historicalDatabase(recorded: String, current: String)
    case invalidRevision
    case evidenceMutation
}

/// Release callers can only obtain the real system provider. Tests may control
/// observations, but no launch argument or saved payload can select a provider.
struct M3SelectedDayResolutionDatabase: Sendable {
    private let readVersion: @Sendable () -> String?
    private init(readVersion: @escaping @Sendable () -> String?) {
        self.readVersion = readVersion
    }
    static let system = Self {
        #if DEBUG
        if let observe = systemObservationForTesting { return observe() }
        #endif
        return TimeZone.timeZoneDataVersion
    }
    #if DEBUG
    /// A task-local stand-in for the system observation. Every reader in that
    /// task, including native coverage replay and its audit reuse, sees it.
    @TaskLocal static var systemObservationForTesting: (@Sendable () -> String?)?
    #endif
    func sample() -> String? {
        guard let value = readVersion(), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
    func require(_ expected: String?) throws -> String {
        guard let current = sample(), let expected else { throw M3SelectedDayResolutionError.databaseUnavailable }
        guard current == expected else { throw M3SelectedDayResolutionError.staleContext }
        return current
    }
#if DEBUG
    static func testing(_ readVersion: @escaping @Sendable () -> String?) -> Self {
        Self(readVersion: readVersion)
    }
#endif
}

/// One production selected-day resolver. It never reads the device timezone,
/// invents historical provenance, or adopts a different database automatically.
enum M3SelectedDayPlanResolver {
    static func validateProjection(
        _ plan: SelectedDayPlan,
        occurrences: [M3PlannedOccurrence],
        databaseVersion: String?
    ) throws {
        try plan.validateStructure()
        if let evidence = plan.resolutionEvidence {
            try evidence.validateSupportedWire()
            guard TimeZone.knownTimeZoneIdentifiers.contains(evidence.anchorTimeZoneIdentifier),
                  TimeZone(identifier: evidence.anchorTimeZoneIdentifier)?.identifier == evidence.anchorTimeZoneIdentifier else {
                throw M3SelectedDayResolutionError.contextUnavailable
            }
            guard let databaseVersion else { throw M3SelectedDayResolutionError.databaseUnavailable }
            guard evidence.timeZoneDatabaseVersion == databaseVersion else {
                throw M3SelectedDayResolutionError.historicalDatabase(
                    recorded: evidence.timeZoneDatabaseVersion, current: databaseVersion)
            }
        }
        guard occurrences.count == plan.blocks.count,
              Set(occurrences.map(\.occurrenceID)).count == occurrences.count else {
            throw M3DataRepositoryError.inconsistentPlanProjection
        }
        for block in plan.blocks {
            guard let row = occurrences.first(where: { $0.occurrenceID == block.id }),
                  row.dateKey == plan.date.storageKey, row.planRevision == plan.revision,
                  row.kind == (block.kind == .focus ? .focus : .rest),
                  plan.resolutionEvidence.map({ $0.anchorTimeZoneIdentifier == row.anchorTimeZoneIdentifier }) ?? true,
                  let zone = TimeZone(identifier: row.anchorTimeZoneIdentifier),
                  row.startsAt == (try? SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: zone)),
                  row.endsAt == (try? SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: zone)),
                  row.startsAt < row.endsAt else {
                throw M3DataRepositoryError.inconsistentPlanProjection
            }
            // Preserve the old accepted set. Only an exactly projected,
            // current evidenced revision can admit a shorter civil span.
            if block.endMinute - block.startMinute < 3 {
                guard plan.resolutionEvidence != nil,
                      row.endsAt.timeIntervalSince(row.startsAt) >= 180 else {
                    throw SelectedDayPlanValidationError.durationBelowMinimum(block.id)
                }
            }
        }
    }

    static func resolve(
        proposed: SelectedDayPlan,
        current: SelectedDayPlan?,
        currentOccurrences: [M3PlannedOccurrence],
        anchor: String,
        databaseVersion: String,
        restoration: SelectedDayPlanValidatedRestoration? = nil
    ) throws -> (plan: SelectedDayPlan, occurrences: [M3PlannedOccurrence]) {
        guard TimeZone.knownTimeZoneIdentifiers.contains(anchor),
              let zone = TimeZone(identifier: anchor), zone.identifier == anchor else {
            throw M3SelectedDayResolutionError.contextUnavailable
        }
        if let current {
            try validateProjection(current, occurrences: currentOccurrences, databaseVersion: databaseVersion)
            if let evidence = current.resolutionEvidence {
                guard evidence.anchorTimeZoneIdentifier == anchor else { throw M3SelectedDayResolutionError.staleContext }
            } else {
                // A persisted empty legacy document has no recoverable anchor.
                guard !current.blocks.isEmpty,
                      Set(currentOccurrences.map(\.anchorTimeZoneIdentifier)) == [anchor] else {
                    throw M3SelectedDayResolutionError.contextUnavailable
                }
            }
        } else if !currentOccurrences.isEmpty {
            throw M3DataRepositoryError.inconsistentPlanProjection
        }
        let evidence = SelectedDayPlanResolutionEvidence(
            anchorTimeZoneIdentifier: anchor, timeZoneDatabaseVersion: databaseVersion)
        let plan = SelectedDayPlan(date: proposed.date, revision: proposed.revision, blocks: proposed.blocks,
                                   tombstonedBlockIDs: proposed.tombstonedBlockIDs,
                                   immutableBlockIDs: proposed.immutableBlockIDs, resolutionEvidence: evidence)
        let rows = try plan.blocks.map { block in
            var start = try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: zone)
            var end = try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: zone)
            let old = current?.blocks.first(where: { $0.id == block.id })
            if old?.startMinute != block.startMinute || old?.endMinute != block.endMinute {
                // Only the exact, locked command-validated Undo can retain an
                // old short interval. Tombstone membership grants no exemption.
                guard restoration?.receipt.block == block || end.timeIntervalSince(start) >= 180 else {
                    throw PlanCommandServiceError.invalidPlan(.durationBelowMinimum(block.id))
                }
            }
            if let old, old.startMinute == block.startMinute, old.endMinute == block.endMinute {
                guard let row = currentOccurrences.first(where: { $0.occurrenceID == block.id }),
                      row.startsAt == start, row.endsAt == end else {
                    throw M3DataRepositoryError.inconsistentPlanProjection
                }
                // The saved instants remain the facts for unchanged wall input.
                start = row.startsAt; end = row.endsAt
            }
            return M3PlannedOccurrence(occurrenceID: block.id, dateKey: plan.date.storageKey,
                                       planRevision: plan.revision, kind: block.kind == .focus ? .focus : .rest,
                                       startsAt: start, endsAt: end, anchorTimeZoneIdentifier: anchor)
        }
        try validateProjection(plan, occurrences: rows, databaseVersion: databaseVersion)
        return (plan, rows)
    }
}
