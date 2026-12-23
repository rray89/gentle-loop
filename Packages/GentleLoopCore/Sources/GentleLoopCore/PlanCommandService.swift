import Foundation

/// The single command module for persisted M2 plans. Its small interface gives
/// later Schedule UI and CLI adapters the same validation and revision rules.
public struct PlanCommandService: Sendable {
    private let store: any SelectedDayPlanStoring
    private let workdayProvider: any SelectedDayPlanWorkdayProviding
    private let editPolicy: SelectedDayPlanEditPolicy

    public init(
        store: any SelectedDayPlanStoring,
        workdayProvider: any SelectedDayPlanWorkdayProviding,
        editPolicy: SelectedDayPlanEditPolicy = .unrestricted
    ) {
        self.store = store
        self.workdayProvider = workdayProvider
        self.editPolicy = editPolicy
    }

    /// Returns the selected date's current persisted plan, or an unsaved empty
    /// plan at revision zero. Reading never creates a file.
    public func load(
        for date: SelectedDayPlanDate
    ) throws -> SelectedDayPlan {
        guard date.isValid else {
            throw PlanCommandServiceError.invalidPlan(.invalidDate)
        }
        return try store.load(for: date) ?? .empty(for: date)
    }

    /// Detect changed dates off the caller's executor. Read their validated
    /// contents on the caller's executor, as with an ordinary selected-day load.
    public nonisolated(nonsending) func loadChanges(comparedTo plans: [SelectedDayPlanDate: SelectedDayPlan]) async throws
        -> [SelectedDayPlanDate: SelectedDayPlan]
    {
        guard plans.allSatisfy({ $0.key.isValid && $0.key == $0.value.date }) else {
            throw PlanCommandServiceError.invalidPlan(.invalidDate)
        }
        let dates = try await changedDates(comparedTo: plans)
        try Task.checkCancellation()
        return try Dictionary(uniqueKeysWithValues: dates.map { date in (date, try load(for: date)) })
    }

    @concurrent
    private func changedDates(comparedTo plans: [SelectedDayPlanDate: SelectedDayPlan]) async throws -> Set<SelectedDayPlanDate> {
        try store.changedDates(comparedTo: plans)
    }

    /// Reads the canonical Workday boundary for a selected date. Read-only
    /// callers may use this to explain proposal validation; `save` still
    /// re-resolves the boundary while holding the plan authority lock.
    public func workday(
        for date: SelectedDayPlanDate
    ) throws -> SelectedDayPlanWorkday {
        guard date.isValid else {
            throw PlanCommandServiceError.invalidPlan(.invalidDate)
        }
        return try workdayProvider.workday(for: date)
    }

    /// Reports whether the local current-time guard permits new work at this
    /// selected day. UI adapters use it for honest read-only presentation;
    /// `save` remains the enforcing write seam.
    public func editability(
        for date: SelectedDayPlanDate
    ) throws -> SelectedDayPlanEditability {
        guard date.isValid else {
            throw PlanCommandServiceError.invalidPlan(.invalidDate)
        }
        return editPolicy.editability(for: date)
    }

    /// Exposes the same injected live local-day authority used to validate a
    /// mutation. `nil` keeps unrestricted/test services presentation-neutral.
    public func currentLocalDate() -> SelectedDayPlanDate? {
        editPolicy.currentLocalDate()
    }

    /// Whether any write can be authorized. UI adapters use it for honest
    /// read-only presentation; the store still enforces at commit.
    public var permitsAuthoring: Bool {
        editPolicy.permitsAuthoring
    }

    /// Validates a proposed replacement without writing. The CLI calls this
    /// while forming its proposal; `save` repeats the same guard at apply.
    public func validateEditableMutation(
        blocks: [SelectedDayPlanBlock],
        for date: SelectedDayPlanDate
    ) throws {
        try editPolicy.validateMutation(
            from: load(for: date), to: blocks
        )
    }

    /// Validates the complete replacement against the persisted Workday then
    /// commits it with the next revision. The authority lookup occurs while
    /// the store's writer lock is held, so a coordinated Workday update cannot
    /// race this validation and commit. A stale or invalid request never
    /// writes any part of the plan.
    @discardableResult
    public func save(
        blocks: [SelectedDayPlanBlock],
        for date: SelectedDayPlanDate,
        expectedRevision: Int,
        within workday: SelectedDayPlanWorkday
    ) throws -> SelectedDayPlan {
        try save(
            blocks: blocks, for: date, expectedRevision: expectedRevision,
            within: workday, restoration: nil
        )
    }

    /// Deletes one exact persisted block and returns an opaque receipt that is
    /// the only authority accepted by `restore`. M2 has no general deletion
    /// command surface; this exists solely for the staged manual Schedule UI.
    public func delete(
        _ block: SelectedDayPlanBlock,
        for date: SelectedDayPlanDate,
        expectedRevision: Int,
        within workday: SelectedDayPlanWorkday
    ) throws -> SelectedDayPlanDeletion {
        let current = try load(for: date)
        guard current.blocks.contains(block) else {
            throw PlanCommandServiceError.staleRevision(
                expected: expectedRevision, actual: current.revision
            )
        }
        let saved = try save(
            blocks: current.blocks.filter { $0.id != block.id }, for: date,
            expectedRevision: expectedRevision, within: workday,
            restoration: .deletion(block)
        )
        return SelectedDayPlanDeletion(
            plan: saved,
            receipt: SelectedDayPlanDeletionReceipt(
                date: date, block: block, deletionRevision: saved.revision
            )
        )
    }

    /// Restores the exact block represented by a receipt from `delete`.
    /// Unlike a new future block, an Undo continues to respect its original
    /// start minute under the store-locked current-time policy.
    public func restore(
        _ receipt: SelectedDayPlanDeletionReceipt,
        expectedRevision: Int,
        within workday: SelectedDayPlanWorkday
    ) throws -> SelectedDayPlan {
        let current = try load(for: receipt.date)
        guard expectedRevision == receipt.deletionRevision,
              current.revision == receipt.deletionRevision,
              !current.blocks.contains(where: { $0.id == receipt.block.id })
        else {
            throw PlanCommandServiceError.staleRevision(
                expected: expectedRevision, actual: current.revision
            )
        }
        return try save(
            blocks: current.blocks + [receipt.block], for: receipt.date,
            expectedRevision: expectedRevision, within: workday,
            restoration: .receipt(receipt)
        )
    }

    private func save(
        blocks: [SelectedDayPlanBlock],
        for date: SelectedDayPlanDate,
        expectedRevision: Int,
        within workday: SelectedDayPlanWorkday,
        restoration: Restoration?
    ) throws -> SelectedDayPlan {
        let current = try load(for: date)
        // Fail with the authoring reason before constructing a replacement that
        // would omit a locked identity. The same check repeats under the lock.
        try editPolicy.validateMutation(from: current, to: blocks)
        // A no-op must not manufacture a revision write. It still passes
        // through `replace` below, so its revision, canonical Workday, and
        // reset-stage checks happen under the one writer lock.
        let tombstones: [UUID]
        switch restoration {
        case let .deletion(block):
            tombstones = current.tombstonedBlockIDs + [block.id]
        case let .receipt(receipt):
            tombstones = current.tombstonedBlockIDs.filter { $0 != receipt.block.id }
        case nil:
            tombstones = current.tombstonedBlockIDs
        }
        let proposed: SelectedDayPlan
        if current.revision == expectedRevision, current.blocks == blocks {
            proposed = current
        } else {
            let (nextRevision, overflow) = expectedRevision
                .addingReportingOverflow(1)
            guard !overflow else {
                throw PlanCommandServiceError.revisionOverflow
            }
            proposed = SelectedDayPlan(
                date: date,
                revision: nextRevision,
                blocks: blocks,
                tombstonedBlockIDs: tombstones,
                immutableBlockIDs: current.immutableBlockIDs,
                resolutionEvidence: current.resolutionEvidence
            )
        }
        do {
            return try store.replace(
                proposed,
                expectedRevision: expectedRevision,
                validatingRestoration: { current in
                    let canonicalWorkday = try workdayProvider.workday(
                        for: date
                    )
                    guard canonicalWorkday == workday else {
                        throw PlanCommandServiceError.nonCanonicalWorkday
                    }
                    do {
                        try proposed.validateStructure(within: canonicalWorkday)
                    } catch let error as SelectedDayPlanValidationError {
                        throw PlanCommandServiceError.invalidPlan(error)
                    }
                    try editPolicy.validateMutation(
                        from: current, to: blocks
                    )
                    let resurrected = Set(blocks.map(\.id))
                        .intersection(current.tombstonedBlockIDs)
                    if !resurrected.isEmpty,
                       !(restoration?.restoresExactly(resurrected) ?? false) {
                        throw PlanCommandServiceError.pastTimeReadOnly
                    }
                    if let restoration {
                        try restoration.validate(current: current, date: date)
                        if case let .receipt(receipt) = restoration {
                            try editPolicy.validateRestoration(
                                of: receipt.block, for: date
                            )
                            return SelectedDayPlanValidatedRestoration(
                                receipt: receipt, currentPlan: current, proposedPlan: proposed
                            )
                        }
                    }
                    return nil
                }
            )
        } catch let error as SelectedDayPlanStoreError {
            switch error {
            case let .staleRevision(expected, actual):
                throw PlanCommandServiceError.staleRevision(
                    expected: expected,
                    actual: actual
                )
            case let .invalidPlan(validationError):
                throw PlanCommandServiceError.invalidPlan(validationError)
            case .unsupportedSchemaVersion, .lockFailure,
                .resetStagingConflict, .authoritySuperseded:
                throw error
            }
        }
    }

    private enum Restoration {
        case deletion(SelectedDayPlanBlock)
        case receipt(SelectedDayPlanDeletionReceipt)

        func validate(current: SelectedDayPlan, date: SelectedDayPlanDate) throws {
            switch self {
            case let .deletion(block):
                guard current.date == date,
                      current.blocks.contains(block)
                else { throw PlanCommandServiceError.staleRevision(expected: current.revision, actual: current.revision) }
            case let .receipt(receipt):
                guard current.date == date,
                      current.revision == receipt.deletionRevision,
                      !current.blocks.contains(where: { $0.id == receipt.block.id })
                else { throw PlanCommandServiceError.staleRevision(expected: receipt.deletionRevision, actual: current.revision) }
            }
        }

        func restoresExactly(_ identifiers: Set<UUID>) -> Bool {
            guard case let .receipt(receipt) = self else { return false }
            return identifiers == Set([receipt.block.id])
        }
    }
}

/// Opaque, in-memory proof of one manual Schedule deletion. It is deliberately
/// non-Codable and has no public initializer: clients can restore only a block
/// that this authority deleted during the current app process.
public struct SelectedDayPlanDeletionReceipt: Sendable {
    public let date: SelectedDayPlanDate
    public let block: SelectedDayPlanBlock
    public let deletionRevision: Int

    init(date: SelectedDayPlanDate, block: SelectedDayPlanBlock, deletionRevision: Int) {
        self.date = date
        self.block = block
        self.deletionRevision = deletionRevision
    }
}

/// Ephemeral proof returned only by the command's successful locked receipt
/// validation. It has no public initializer and is never stored or encoded.
/// A resolved adapter must match both plans before using the exact receipt.
public struct SelectedDayPlanValidatedRestoration: Sendable {
    public let receipt: SelectedDayPlanDeletionReceipt
    public let currentPlan: SelectedDayPlan
    public let proposedPlan: SelectedDayPlan

    fileprivate init(receipt: SelectedDayPlanDeletionReceipt, currentPlan: SelectedDayPlan, proposedPlan: SelectedDayPlan) {
        self.receipt = receipt
        self.currentPlan = currentPlan
        self.proposedPlan = proposedPlan
    }
}

public struct SelectedDayPlanDeletion: Sendable {
    public let plan: SelectedDayPlan
    public let receipt: SelectedDayPlanDeletionReceipt

    init(plan: SelectedDayPlan, receipt: SelectedDayPlanDeletionReceipt) {
        self.plan = plan
        self.receipt = receipt
    }
}

public enum PlanCommandServiceError: Error, Equatable, Sendable {
    case staleRevision(expected: Int, actual: Int)
    case revisionOverflow
    case invalidPlan(SelectedDayPlanValidationError)
    case nonCanonicalWorkday
    case pastTimeReadOnly
}
