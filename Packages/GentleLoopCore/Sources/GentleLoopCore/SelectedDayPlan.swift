import Foundation

/// A floating-local calendar date selected by the user for one M2 plan.
///
/// This identifier deliberately contains no time-zone or recurrence behavior.
/// Overnight, daylight-saving, and travel semantics remain a later M2 slice.
public struct SelectedDayPlanDate: Codable, Equatable, Hashable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Parses the only stable user-facing date spelling accepted by the local
    /// plan CLI. It rejects partial, reordered, and calendar-invalid values.
    public init?(iso8601Date text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2])
        else {
            return nil
        }
        self.init(year: year, month: month, day: day)
        guard isValid, storageKey == text else { return nil }
    }

    public var isValid: Bool {
        guard (1...9_999).contains(year) else {
            return false
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: DateComponents(
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day
        )) else {
            return false
        }
        let components = calendar.dateComponents(
            [.year, .month, .day],
            from: date
        )
        return components.year == year
            && components.month == month
            && components.day == day
    }

    public var storageKey: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }
}

public enum SelectedDayPlanBlockKind:
    String,
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    case focus
    case rest
}

/// Stored policy only. Feature 20.1 never starts a session; M2's later
/// reminder layer determines how a saved policy is presented and acted on.
public enum SelectedDayPlanStartPolicy:
    String,
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    case askFirst
    case automatic
}

/// A complete authored block. M2 Drafts are intentionally absent: an untyped
/// Draft is UI-only and must never cross the persistence seam.
public struct SelectedDayPlanBlock:
    Codable,
    Equatable,
    Identifiable,
    Sendable
{
    public let id: UUID
    public let kind: SelectedDayPlanBlockKind
    public let startMinute: Int
    public let endMinute: Int
    public let note: String
    public let startPolicyOverride: SelectedDayPlanStartPolicy?
    /// This is the existing Ask-first confirmation Grace, not M2-7's separate
    /// adjustable Reminder Grace Period.
    public let askFirstGraceOverride: TimeInterval?

    public init(
        id: UUID,
        kind: SelectedDayPlanBlockKind,
        startMinute: Int,
        endMinute: Int,
        note: String,
        startPolicyOverride: SelectedDayPlanStartPolicy? = nil,
        askFirstGraceOverride: TimeInterval? = nil
    ) {
        self.id = id
        self.kind = kind
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.note = note
        self.startPolicyOverride = startPolicyOverride
        self.askFirstGraceOverride = askFirstGraceOverride
    }

    /// A Focus whose only change from `original` is its end, later or
    /// earlier. This is the one change a block already in progress accepts:
    /// its start, kind, note and start policy stay as
    /// they were. Later blocks are never pushed: plan validation refuses an
    /// overlap with the next block and an end past the workday's end, and the
    /// edit policy requires the new end to be still to come.
    public func changesOnlyEndOfFocus(_ original: SelectedDayPlanBlock) -> Bool {
        id == original.id
            && kind == .focus && original.kind == .focus
            && startMinute == original.startMinute
            && endMinute != original.endMinute
            && note == original.note
            && startPolicyOverride == original.startPolicyOverride
            && askFirstGraceOverride == original.askFirstGraceOverride
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case startMinute
        case endMinute
        case note
        case startPolicyOverride
        case askFirstGraceOverride
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(
            SelectedDayPlanBlockKind.self,
            forKey: .kind
        )
        startMinute = try container.decode(Int.self, forKey: .startMinute)
        endMinute = try container.decode(Int.self, forKey: .endMinute)
        note = try container.decode(String.self, forKey: .note)
        startPolicyOverride = try container.decodeIfPresent(
            SelectedDayPlanStartPolicy.self,
            forKey: .startPolicyOverride
        )
        askFirstGraceOverride = try container.decodeIfPresent(
            TimeInterval.self,
            forKey: .askFirstGraceOverride
        )
    }
}

/// The enabled, same-day planning region projected from the persistent Workday
/// configuration. M2 selected-day editing does not own or duplicate Workdays.
public struct SelectedDayPlanWorkday: Codable, Equatable, Sendable {
    public let isEnabled: Bool
    public let startMinute: Int
    public let endMinute: Int

    public init(isEnabled: Bool, startMinute: Int, endMinute: Int) {
        self.isEnabled = isEnabled
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    /// Existing Workday rules encode their end-at-midnight as local 00:00.
    /// Project that boundary to the exclusive date endpoint. Other earlier End
    /// values remain invalid for same-date planning; editor input is resolved
    /// separately and never infers an overnight interval.
    public init(rule: WorkdayRule) {
        let start = rule.localStartTime.hour * 60 + rule.localStartTime.minute
        let end = rule.localEndTime.hour * 60 + rule.localEndTime.minute
        self.init(isEnabled: rule.enabled, startMinute: start,
                  endMinute: end == 0 && start > 0 ? 1_440 : end)
    }

    public var isValid: Bool {
        (0...1_440).contains(startMinute)
            && (0...1_440).contains(endMinute)
            && startMinute < endMinute
    }

    public func contains(startMinute: Int, endMinute: Int) -> Bool {
        isEnabled
            && self.startMinute <= startMinute
            && endMinute <= self.endMinute
    }
}

/// The read-only Workday authority used when validating a selected-day save.
/// The production provider must resolve this from the persisted configuration;
/// callers never get to substitute their own boundary at commit time.
public protocol SelectedDayPlanWorkdayProviding: Sendable {
    func workday(for date: SelectedDayPlanDate) throws
        -> SelectedDayPlanWorkday
}

/// The only persisted M2 plan shape: one local date, one revision, and its
/// authored Focus/Rest blocks. It never represents a weekly template.
public struct SelectedDayPlan: Codable, Equatable, Sendable {
    public let date: SelectedDayPlanDate
    public let revision: Int
    public let blocks: [SelectedDayPlanBlock]
    /// Local deletion lineage. It prevents generic replacement writes from
    /// silently resurrecting a manually deleted ID; only the command receipt
    /// path may remove an ID from this set.
    public let tombstonedBlockIDs: [UUID]
    /// Monotonic authoring lock, independent of retained Actual/history.
    public let immutableBlockIDs: [UUID]
    /// Optional provenance for this exact date/revision; absent in legacy plans.
    public let resolutionEvidence: SelectedDayPlanResolutionEvidence?

    public init(
        date: SelectedDayPlanDate,
        revision: Int,
        blocks: [SelectedDayPlanBlock],
        resolutionEvidence: SelectedDayPlanResolutionEvidence? = nil
    ) {
        self.init(
            date: date, revision: revision, blocks: blocks,
            tombstonedBlockIDs: [], resolutionEvidence: resolutionEvidence
        )
    }

    public init(
        date: SelectedDayPlanDate,
        revision: Int,
        blocks: [SelectedDayPlanBlock],
        tombstonedBlockIDs: [UUID],
        immutableBlockIDs: [UUID] = [],
        resolutionEvidence: SelectedDayPlanResolutionEvidence? = nil
    ) {
        self.date = date
        self.revision = revision
        self.blocks = blocks
        self.tombstonedBlockIDs = tombstonedBlockIDs
        self.immutableBlockIDs = immutableBlockIDs
        self.resolutionEvidence = resolutionEvidence
    }

    public static func empty(for date: SelectedDayPlanDate) -> Self {
        Self(date: date, revision: 0, blocks: [])
    }

    private enum CodingKeys: String, CodingKey {
        case date, revision, blocks, tombstonedBlockIDs, immutableBlockIDs
        case resolutionEvidence
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Only an absent key means legacy. Keep every present-but-invalid
        // object distinct from ordinary legacy corruption and backup recovery.
        if container.contains(.resolutionEvidence) {
            do {
                resolutionEvidence = try container.decode(
                    SelectedDayPlanResolutionEvidence.self, forKey: .resolutionEvidence
                )
            } catch let error as SelectedDayPlanResolutionError {
                throw error
            } catch {
                throw SelectedDayPlanResolutionError.malformedEvidence
            }
        } else {
            resolutionEvidence = nil
        }
        date = try container.decode(SelectedDayPlanDate.self, forKey: .date)
        revision = try container.decode(Int.self, forKey: .revision)
        blocks = try container.decode([SelectedDayPlanBlock].self, forKey: .blocks)
        tombstonedBlockIDs = try container.decodeIfPresent(
            [UUID].self, forKey: .tombstonedBlockIDs
        ) ?? []
        immutableBlockIDs = try container.decodeIfPresent([UUID].self, forKey: .immutableBlockIDs) ?? []
    }

    /// Conservative validation for context-free legacy plans and proposals.
    /// M3 must certify elapsed duration through its contextual UTC authority.
    public func validate(
        within workday: SelectedDayPlanWorkday? = nil
    ) throws {
        try validateCivilInvariants(within: workday, scope: .legacy)
    }

    /// Validates same-day civil geometry and wire structure only. This does not
    /// certify duration, a timezone database, or any persisted UTC projection.
    public func validateStructure(
        within workday: SelectedDayPlanWorkday? = nil
    ) throws {
        try validateCivilInvariants(within: workday, scope: .structure)
    }

    private enum ValidationScope { case legacy, structure }

    private func validateCivilInvariants(
        within workday: SelectedDayPlanWorkday?, scope: ValidationScope
    ) throws {
        try resolutionEvidence?.validateSupportedWire()
        guard date.isValid else {
            throw SelectedDayPlanValidationError.invalidDate
        }
        guard (0..<Int.max).contains(revision) else {
            throw SelectedDayPlanValidationError.invalidRevision
        }
        if let workday, !workday.isValid {
            throw SelectedDayPlanValidationError.invalidWorkday
        }
        guard Set(blocks.map(\.id)).count == blocks.count else {
            throw SelectedDayPlanValidationError.duplicateBlockID
        }
        guard Set(tombstonedBlockIDs).count == tombstonedBlockIDs.count else {
            throw SelectedDayPlanValidationError.duplicateBlockID
        }

        guard Set(immutableBlockIDs).count == immutableBlockIDs.count,
              Set(immutableBlockIDs).isSubset(of: Set(blocks.map(\.id))) else {
            throw SelectedDayPlanValidationError.duplicateBlockID
        }

        for block in blocks {
            guard
                (0..<1_440).contains(block.startMinute),
                (1...1_440).contains(block.endMinute),
                block.startMinute < block.endMinute
            else {
                throw SelectedDayPlanValidationError.invalidRange(block.id)
            }
            if case .legacy = scope, block.endMinute - block.startMinute < 3 {
                throw SelectedDayPlanValidationError.durationBelowMinimum(
                    block.id
                )
            }
            if let askFirstGraceOverride = block.askFirstGraceOverride {
                guard
                    askFirstGraceOverride.isFinite,
                    (0...30 * 60).contains(askFirstGraceOverride),
                    askFirstGraceOverride
                        .truncatingRemainder(dividingBy: 60) == 0
                else {
                    throw SelectedDayPlanValidationError.invalidGrace(
                        block.id
                    )
                }
            }
            if let workday {
                guard workday.isEnabled else {
                    throw SelectedDayPlanValidationError.workdayDisabled
                }
                guard workday.contains(
                    startMinute: block.startMinute,
                    endMinute: block.endMinute
                ) else {
                    throw SelectedDayPlanValidationError.outsideWorkday(
                        block.id
                    )
                }
            }
        }

        let ordered = blocks.sorted {
            if $0.startMinute != $1.startMinute {
                return $0.startMinute < $1.startMinute
            }
            if $0.endMinute != $1.endMinute {
                return $0.endMinute < $1.endMinute
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        for (first, second) in zip(ordered, ordered.dropFirst()) {
            if second.startMinute < first.endMinute {
                throw SelectedDayPlanValidationError.overlap(
                    first.id,
                    second.id
                )
            }
        }
    }
}

public enum SelectedDayPlanValidationError: Error, Equatable, Sendable {
    case invalidDate
    case invalidRevision
    case invalidWorkday
    case duplicateBlockID
    case invalidRange(UUID)
    case durationBelowMinimum(UUID)
    case invalidGrace(UUID)
    case workdayDisabled
    case outsideWorkday(UUID)
    case overlap(UUID, UUID)
}
