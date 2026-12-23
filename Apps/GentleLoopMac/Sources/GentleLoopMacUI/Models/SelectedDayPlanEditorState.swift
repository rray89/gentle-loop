import Foundation

import GentleLoopCore

/// UI-only editing state for one selected-day plan. Untyped drafts deliberately
/// do not cross the persisted plan boundary.
public struct SelectedDayPlanEditorState: Equatable, Sendable {
    public enum DraftTimeValidationError: Equatable, Sendable {
        case noDraft
        case invalidRange
        case durationBelowMinimum
        case outsideWorkday
        case overlap
    }

    public struct Draft: Equatable, Identifiable, Sendable {
        public let id: UUID
        public var kind: SelectedDayPlanBlockKind?
        public var startMinute: Int
        public var endMinute: Int
        public var note: String
        public var startPolicyOverride: SelectedDayPlanStartPolicy?
        public var askFirstGraceOverride: TimeInterval?

        public init(
            id: UUID,
            kind: SelectedDayPlanBlockKind? = nil,
            startMinute: Int,
            endMinute: Int,
            note: String = "",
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
    }

    public let plan: SelectedDayPlan
    public let workday: SelectedDayPlanWorkday
    public private(set) var draft: Draft?

    public init(
        plan: SelectedDayPlan,
        workday: SelectedDayPlanWorkday,
        draft: Draft? = nil
    ) {
        self.plan = plan
        self.workday = workday
        self.draft = draft
    }

    public var canSave: Bool {
        draft?.kind != nil
    }

    public mutating func setDraftKind(_ kind: SelectedDayPlanBlockKind) {
        draft?.kind = kind
    }

    /// Produces the exact persisted representation for a typed editor Draft.
    /// Deferred reminder values remain part of the model even when this slice
    /// intentionally does not expose controls for editing them.
    public func blockForSave() -> SelectedDayPlanBlock? {
        guard let draft, let kind = draft.kind else {
            return nil
        }
        return SelectedDayPlanBlock(
            id: draft.id,
            kind: kind,
            startMinute: draft.startMinute,
            endMinute: draft.endMinute,
            note: draft.note,
            startPolicyOverride: draft.startPolicyOverride,
            askFirstGraceOverride: draft.askFirstGraceOverride
        )
    }

    /// Updates a draft from the inspector. This preserves the currently shown
    /// values when the requested minute-precise range cannot become a valid
    /// selected-day block.
    @discardableResult
    public mutating func setDraftTimes(
        startMinute: Int,
        endMinute: Int
    ) -> Bool {
        guard validateDraftTimes(
            startMinute: startMinute,
            endMinute: endMinute
        ) == nil else {
            return false
        }
        self.draft?.startMinute = startMinute
        self.draft?.endMinute = endMinute
        return true
    }

    /// The inspector uses this distinction to keep the actionable reason next
    /// to its typed Start/End values. The persistence authority validates the
    /// same invariants again at the Save boundary.
    public func validateDraftTimes(
        startMinute: Int,
        endMinute: Int
    ) -> DraftTimeValidationError? {
        guard let draft else { return .noDraft }
        guard startMinute < endMinute else { return .invalidRange }
        guard endMinute - startMinute >= 3 else {
            return .durationBelowMinimum
        }
        guard workday.contains(startMinute: startMinute, endMinute: endMinute)
        else {
            return .outsideWorkday
        }
        guard !plan.blocks.contains(where: { block in
            block.id != draft.id
                && startMinute < block.endMinute
                && endMinute > block.startMinute
        }) else {
            return .overlap
        }
        return nil
    }

    /// Closes the inspector's transient state. The plan is immutable here, so
    /// cancel can never be a persistence path.
    public mutating func discardDraft() {
        draft = nil
    }

    @discardableResult
    public mutating func createDraft(
        at startMinute: Int,
        endingAt explicitEndMinute: Int? = nil,
        id: UUID = UUID()
    ) -> Bool {
        guard draft == nil, startMinute >= workday.startMinute else {
            return false
        }
        let followingBlockStart = plan.blocks
            .filter { $0.startMinute > startMinute }
            .map(\.startMinute)
            .min() ?? workday.endMinute
        let gapEnd = min(followingBlockStart, workday.endMinute)
        let endMinute = explicitEndMinute
            ?? min(startMinute + 15, gapEnd)
        guard isAvailable(
            startMinute: startMinute,
            endMinute: endMinute,
            excluding: nil
        ) else {
            return false
        }
        draft = Draft(
            id: id,
            startMinute: startMinute,
            endMinute: endMinute
        )
        return true
    }

    private func isAvailable(
        startMinute: Int,
        endMinute: Int,
        excluding excludedID: UUID?
    ) -> Bool {
        guard startMinute < endMinute,
              endMinute - startMinute >= 3,
              workday.contains(startMinute: startMinute, endMinute: endMinute)
        else {
            return false
        }
        return !plan.blocks.contains { block in
            block.id != excludedID
                && startMinute < block.endMinute
                && endMinute > block.startMinute
        }
    }
}
