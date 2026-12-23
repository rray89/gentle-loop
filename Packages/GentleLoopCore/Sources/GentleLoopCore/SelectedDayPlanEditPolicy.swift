import Foundation

/// The single time-aware mutation policy for selected-day plans. It keeps the
/// current local day editable only from the current minute onward, while past
/// days and elapsed time remain readable history.
/// The injected clock is read synchronously at the plan-command seam. App
/// bootstrap owns that clock for the process lifetime, so the policy never
/// transfers mutable clock state between independent owners.
public enum SelectedDayPlanEditPolicy: @unchecked Sendable {
    case unrestricted
    case currentAndFuture(
        now: () -> Date,
        timeZoneIdentifier: String
    )

    /// M3 rejects the exact start instant and resolves anchor-zone dates.
    case unstarted(now: () -> Date, timeZoneIdentifier: String)

    /// Persisted plans stay readable in this display zone, but no write is
    /// authorized: their civil-time anchor is ambiguous, so any mutation could
    /// re-time history. Every day presents as read-only.
    case readOnly(now: () -> Date, timeZoneIdentifier: String)

    public init(
        now: @escaping () -> Date,
        timeZone: TimeZone
    ) {
        self = .currentAndFuture(
            now: now,
            timeZoneIdentifier: timeZone.identifier
        )
    }

    /// False only while every plan write is refused, so adapters can present
    /// persisted plans without offering an editor that could never save.
    public var permitsAuthoring: Bool {
        if case .readOnly = self { return false }
        return true
    }

    public func editability(
        for date: SelectedDayPlanDate
    ) -> SelectedDayPlanEditability {
        switch self {
        case .unrestricted:
            return .editable
        case .readOnly:
            return .pastDay
        case let .currentAndFuture(now, timeZoneIdentifier), let .unstarted(now, timeZoneIdentifier):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: timeZoneIdentifier)
                ?? .autoupdatingCurrent
            let instant = now()
            let components = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute], from: instant
            )
            let today = SelectedDayPlanDate(
                year: components.year!, month: components.month!, day: components.day!
            )
            if date.precedes(today) {
                return .pastDay
            }
            guard date == today else {
                return .editable
            }
            return .elapsedToday(
                throughMinute: components.hour! * 60 + components.minute!
            )
        }
    }

    /// The live Gregorian local date used by the current-day guard. The
    /// Schedule adapter uses this to roll its fixed Weekly view at midnight
    /// using the same injected clock as persistence validation.
    public func currentLocalDate() -> SelectedDayPlanDate? {
        let now: () -> Date
        let timeZoneIdentifier: String
        switch self {
        case .unrestricted: return nil
        case let .currentAndFuture(clock, zone), let .unstarted(clock, zone), let .readOnly(clock, zone):
            now = clock; timeZoneIdentifier = zone
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier)
            ?? .autoupdatingCurrent
        let components = calendar.dateComponents(
            [.year, .month, .day], from: now()
        )
        return SelectedDayPlanDate(
            year: components.year!, month: components.month!, day: components.day!
        )
    }

    public func validateMutation(
        from current: SelectedDayPlan,
        to proposedBlocks: [SelectedDayPlanBlock]
    ) throws {
        // This public preflight also runs before complete plan validation. Never
        // let malformed replacement identities reach a trapping dictionary init.
        guard Set(proposedBlocks.map(\.id)).count == proposedBlocks.count else {
            throw PlanCommandServiceError.invalidPlan(.duplicateBlockID)
        }
        guard current.blocks != proposedBlocks else { return }
        if case .readOnly = self { throw SelectedDayPlanAuthorityError.ambiguousTimeZone }
        if case let .unstarted(now, zoneIdentifier) = self {
            guard let zone = TimeZone(identifier: zoneIdentifier) else { throw PlanCommandServiceError.pastTimeReadOnly }
            let instant = now()
            let before = Dictionary(uniqueKeysWithValues: current.blocks.map { ($0.id, $0) })
            let after = Dictionary(uniqueKeysWithValues: proposedBlocks.map { ($0.id, $0) })
            // The Focus in progress may end later or earlier: its planned
            // start has come (a block locked early, before its start, stays
            // locked), it has not ended yet, and its new end is still to
            // come. Every other started block stays as it is.
            func changesFocusInProgressEnd(_ id: UUID) throws -> Bool {
                guard let old = before[id], let new = after[id], new.changesOnlyEndOfFocus(old) else { return false }
                // An end that is not a time of this date is not this change;
                // plan validation reports it.
                func at(_ minute: Int) -> Date? { try? SelectedDayPlanTime.instant(on: current.date, minute: minute, in: zone) }
                guard let start = at(old.startMinute), let oldEnd = at(old.endMinute), let newEnd = at(new.endMinute) else { return false }
                return start <= instant && oldEnd > instant && newEnd > instant
            }
            // That end changes on its own: later blocks are never moved in the
            // same save to make room for it.
            let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
            if changed.count > 1, try changed.contains(where: changesFocusInProgressEnd) {
                throw PlanCommandServiceError.pastTimeReadOnly
            }
            for block in current.blocks where current.immutableBlockIDs.contains(block.id) {
                guard try proposedBlocks.contains(block) || changesFocusInProgressEnd(block.id) else {
                    throw PlanCommandServiceError.pastTimeReadOnly
                }
            }
            for id in changed {
                if try changesFocusInProgressEnd(id) { continue }
                for block in [before[id], after[id]].compactMap({ $0 }) {
                    guard try SelectedDayPlanTime.instant(on: current.date, minute: block.startMinute, in: zone) > instant else {
                        throw PlanCommandServiceError.pastTimeReadOnly
                    }
                }
            }
            return
        }
        for block in current.blocks where current.immutableBlockIDs.contains(block.id) {
            guard proposedBlocks.contains(block) else { throw PlanCommandServiceError.pastTimeReadOnly }
        }
        let editability = editability(for: current.date)
        switch editability {
        case .editable:
            return
        case .pastDay:
            throw PlanCommandServiceError.pastTimeReadOnly
        case let .elapsedToday(throughMinute):
            let currentByID = Dictionary(
                uniqueKeysWithValues: current.blocks.map { ($0.id, $0) }
            )
            let proposedByID = Dictionary(
                uniqueKeysWithValues: proposedBlocks.map { ($0.id, $0) }
            )
            for identifier in Set(currentByID.keys).union(proposedByID.keys) {
                let before = currentByID[identifier]
                let after = proposedByID[identifier]
                guard before != after else { continue }
                if (before?.startMinute ?? Int.max) < throughMinute
                    || (after?.startMinute ?? Int.max) < throughMinute
                {
                    throw PlanCommandServiceError.pastTimeReadOnly
                }
            }
        }
    }

    /// A staged manual Undo restores an already persisted block that was
    /// explicitly deleted. Its original start remains the authorization
    /// boundary even though the current plan no longer contains that ID.
    /// This runs at the same command-time instant as ordinary mutation
    /// validation, closing a minute-rollover gap between UI presentation and
    /// the store-locked commit.
    public func validateRestoration(
        of original: SelectedDayPlanBlock,
        for date: SelectedDayPlanDate
    ) throws {
        if case .readOnly = self { throw SelectedDayPlanAuthorityError.ambiguousTimeZone }
        guard editability(for: date).permits(startMinute: original.startMinute)
        else {
            throw PlanCommandServiceError.pastTimeReadOnly
        }
    }
}

public enum SelectedDayPlanAuthorityError: Error, Equatable, Sendable {
    /// The plan store cannot name one civil-time anchor for a write. Retrying
    /// cannot succeed until that authority is repaired; reads remain available.
    case ambiguousTimeZone
    /// The writer's zone is not the store's committed anchor, for example a
    /// client opened before another one established the Workday calendar.
    /// Nothing is written; a client opened afterwards resolves the anchor.
    case anchorMismatch
}

public enum SelectedDayPlanEditability: Equatable, Sendable {
    case editable
    case pastDay
    /// Blocks or empty intervals starting before this local minute are
    /// read-only. A block spanning this boundary stays read-only as a whole.
    case elapsedToday(throughMinute: Int)

    public func permits(startMinute: Int) -> Bool {
        switch self {
        case .editable:
            true
        case .pastDay:
            false
        case let .elapsedToday(throughMinute):
            startMinute >= throughMinute
        }
    }
}

private extension SelectedDayPlanDate {
    func precedes(_ other: SelectedDayPlanDate) -> Bool {
        (year, month, day) < (other.year, other.month, other.day)
    }
}
