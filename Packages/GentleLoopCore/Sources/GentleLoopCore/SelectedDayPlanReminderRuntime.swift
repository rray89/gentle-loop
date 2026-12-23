import Foundation

/// The two deliveries allowed for one eligible same-day Focus↔Rest change.
/// The action prompt at the planned transition updates the heads-up surface;
/// it is deliberately not a third delivery.
public enum SelectedDayPlanReminderDelivery: Equatable, Sendable {
    case headsUp
    case finalReminder
}

public enum SelectedDayPlanReminderPresentation: Equatable, Sendable {
    case none
    case headsUp
    case actionPrompt
    case finalActionPrompt
}

public enum SelectedDayPlanTransitionStatus: String, Codable, Equatable, Sendable {
    case scheduled
    case headsUpDelivered
    case pending
    case pendingAfterFinalReminder
    case startedNext
    case skippedNext
    case continuedByUser
    case ineligible
}

public enum SelectedDayPlanTransitionAction: Equatable, Sendable {
    case startNext
    case skipNext
    case continueCurrent
}

/// A local, temporary interval covered by a continuing current state. It is
/// intentionally separate from the authored plan's blocks.
public struct SelectedDayPlanExecutionInterval: Equatable, Sendable {
    public let startMinute: Int
    public let endMinute: Int

    public init(startMinute: Int, endMinute: Int) {
        self.startMinute = startMinute
        self.endMinute = endMinute
    }
}

public enum SelectedDayPlanRestExecutionAdjustment: Equatable, Sendable {
    case shortened(blockID: UUID, startMinute: Int, endMinute: Int)
    case skippedForDailyExecution(UUID)
}

/// The day's volatile execution projection. It never rewrites `plan` and it
/// never causes a broad shift of later planned anchors.
public struct SelectedDayPlanDailyExecutionSchedule: Equatable, Sendable {
    public let coveredBlank: [SelectedDayPlanExecutionInterval]
    public let restAdjustment: SelectedDayPlanRestExecutionAdjustment?
    public let unabsorbedDelayMinutes: Int

    public init(
        coveredBlank: [SelectedDayPlanExecutionInterval] = [],
        restAdjustment: SelectedDayPlanRestExecutionAdjustment? = nil,
        unabsorbedDelayMinutes: Int = 0
    ) {
        self.coveredBlank = coveredBlank
        self.restAdjustment = restAdjustment
        self.unabsorbedDelayMinutes = unabsorbedDelayMinutes
    }
}

public enum SelectedDayPlanReminderRuntimeError: Error, Equatable, Sendable {
    case currentBlockNotFound
    case invalidGraceMinutes
    case invalidOccurrence
}

/// Durable runtime-only evidence for one selected-day transition. It is
/// deliberately separate from `SelectedDayPlan`: persisting it prevents a
/// relaunch from replaying a delivered reminder without mutating the plan.
public struct SelectedDayPlanReminderOccurrence: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case headsUpDelivered
        case pending
        case finalDelivered
        case resolved
    }

    public let date: SelectedDayPlanDate
    public let planRevision: Int
    public let sourceBlockID: UUID
    public let nextBlockID: UUID
    public let currentBlockID: UUID
    public let phase: Phase
    public let transitionStatus: SelectedDayPlanTransitionStatus
    public let latestMinute: Int?
    public let reminderGraceMinutes: Int

    public init(
        date: SelectedDayPlanDate,
        planRevision: Int,
        sourceBlockID: UUID,
        nextBlockID: UUID,
        currentBlockID: UUID,
        phase: Phase,
        transitionStatus: SelectedDayPlanTransitionStatus,
        latestMinute: Int?,
        reminderGraceMinutes: Int
    ) {
        self.date = date
        self.planRevision = planRevision
        self.sourceBlockID = sourceBlockID
        self.nextBlockID = nextBlockID
        self.currentBlockID = currentBlockID
        self.phase = phase
        self.transitionStatus = transitionStatus
        self.latestMinute = latestMinute
        self.reminderGraceMinutes = reminderGraceMinutes
    }

    /// Carries existing delivery/response evidence across an authoring revision
    /// only when the same transition still exists. IDs alone are insufficient:
    /// both intervals, their kinds/policies and the immediate successor must
    /// match. Display titles and unrelated later blocks do not define a transition.
    public func rebased(
        from previous: SelectedDayPlan,
        to replacement: SelectedDayPlan
    ) -> Self? {
        guard replacement.date == previous.date,
              replacement.revision >= previous.revision,
              let before = try? SelectedDayPlanReminderRuntime(plan: previous, occurrence: self)
        else { return nil }
        let updated = Self(
            date: date, planRevision: replacement.revision,
            sourceBlockID: sourceBlockID, nextBlockID: nextBlockID,
            currentBlockID: currentBlockID, phase: phase,
            transitionStatus: transitionStatus, latestMinute: latestMinute,
            reminderGraceMinutes: reminderGraceMinutes
        )
        guard let after = try? SelectedDayPlanReminderRuntime(plan: replacement, occurrence: updated),
              Self.sameTransitionBlock(before.sourceBlock, after.sourceBlock),
              let oldNext = before.nextBlock, let newNext = after.nextBlock,
              Self.sameTransitionBlock(oldNext, newNext)
        else { return nil }
        return updated
    }

    private static func sameTransitionBlock(_ lhs: SelectedDayPlanBlock, _ rhs: SelectedDayPlanBlock) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind
            && lhs.startMinute == rhs.startMinute && lhs.endMinute == rhs.endMinute
            && lhs.startPolicyOverride == rhs.startPolicyOverride
            && lhs.askFirstGraceOverride == rhs.askFirstGraceOverride
    }
}

/// A volatile, selected-day-only reminder state machine. It deliberately owns
/// no plan persistence: answers and automatic compensation are execution
/// state, never authoring mutations.
public struct SelectedDayPlanReminderRuntime: Sendable {
    public let plan: SelectedDayPlan
    public let sourceBlock: SelectedDayPlanBlock
    public let nextBlock: SelectedDayPlanBlock?
    public let reminderGraceMinutes: Int

    public private(set) var presentation: SelectedDayPlanReminderPresentation
    public private(set) var transitionStatus: SelectedDayPlanTransitionStatus
    public private(set) var currentBlockID: UUID

    private enum Phase: Sendable {
        case scheduled
        case headsUpDelivered
        case pending
        case finalDelivered
        case resolved
        case ineligible
    }

    private var phase: Phase
    private var latestMinute: Int?

    public init(
        plan: SelectedDayPlan,
        currentBlockID: UUID,
        reminderGraceMinutes: Int = 5
    ) throws {
        guard (1...1_439).contains(reminderGraceMinutes) else {
            throw SelectedDayPlanReminderRuntimeError.invalidGraceMinutes
        }
        guard let sourceBlock = plan.blocks.first(where: {
            $0.id == currentBlockID
        }) else {
            throw SelectedDayPlanReminderRuntimeError.currentBlockNotFound
        }
        self.plan = plan
        self.sourceBlock = sourceBlock
        self.currentBlockID = currentBlockID
        self.reminderGraceMinutes = reminderGraceMinutes
        let immediateNextBlock = plan.blocks
            .filter { $0.startMinute >= sourceBlock.endMinute }
            .sorted { $0.startMinute < $1.startMinute }
            .first
        nextBlock = immediateNextBlock?.kind == sourceBlock.kind
            ? nil
            : immediateNextBlock

        if nextBlock == nil {
            phase = .ineligible
            presentation = .none
            transitionStatus = .ineligible
        } else {
            phase = .scheduled
            presentation = .none
            transitionStatus = .scheduled
        }
        latestMinute = nil
    }

    public init(
        plan: SelectedDayPlan,
        occurrence: SelectedDayPlanReminderOccurrence
    ) throws {
        guard plan.date == occurrence.date,
              plan.revision == occurrence.planRevision,
              let source = plan.blocks.first(where: { $0.id == occurrence.sourceBlockID }),
              let next = plan.blocks.first(where: { $0.id == occurrence.nextBlockID }),
              plan.blocks
                .filter({ $0.startMinute >= source.endMinute })
                .sorted(by: { $0.startMinute < $1.startMinute })
                .first?.id == next.id,
              next.kind != source.kind,
              (1...1_439).contains(occurrence.reminderGraceMinutes)
        else {
            throw SelectedDayPlanReminderRuntimeError.invalidOccurrence
        }
        self.plan = plan
        sourceBlock = source
        nextBlock = next
        reminderGraceMinutes = occurrence.reminderGraceMinutes
        currentBlockID = occurrence.currentBlockID
        phase = switch occurrence.phase {
        case .headsUpDelivered: .headsUpDelivered
        case .pending: .pending
        case .finalDelivered: .finalDelivered
        case .resolved: .resolved
        }
        presentation = switch occurrence.phase {
        case .headsUpDelivered: .headsUp
        case .pending: .actionPrompt
        case .finalDelivered: .finalActionPrompt
        case .resolved: .none
        }
        transitionStatus = occurrence.transitionStatus
        latestMinute = occurrence.latestMinute
    }

    public var occurrence: SelectedDayPlanReminderOccurrence? {
        guard let nextBlock, let phase = persistedPhase else { return nil }
        return SelectedDayPlanReminderOccurrence(
            date: plan.date,
            planRevision: plan.revision,
            sourceBlockID: sourceBlock.id,
            nextBlockID: nextBlock.id,
            currentBlockID: currentBlockID,
            phase: phase,
            transitionStatus: transitionStatus,
            latestMinute: latestMinute,
            reminderGraceMinutes: reminderGraceMinutes
        )
    }

    public func rebased(to replacement: SelectedDayPlan) -> Self? {
        guard let occurrence = occurrence?.rebased(from: plan, to: replacement) else { return nil }
        return try? Self(plan: replacement, occurrence: occurrence)
    }

    /// Advances only within this selected calendar day. `minute` outside the
    /// day is intentionally inert: M2 does not define cross-day reminders.
    @discardableResult
    public mutating func advance(to minute: Int) -> [SelectedDayPlanReminderDelivery] {
        guard (0..<1_440).contains(minute), let nextBlock else {
            return []
        }
        latestMinute = minute
        var deliveries: [SelectedDayPlanReminderDelivery] = []
        let transitionMinute = nextBlock.startMinute
        if case .scheduled = phase, minute >= transitionMinute - 5 {
            deliveries.append(.headsUp)
            phase = .headsUpDelivered
            presentation = minute >= transitionMinute ? .actionPrompt : .headsUp
            transitionStatus = minute >= transitionMinute ? .pending : .headsUpDelivered
        }
        if case .headsUpDelivered = phase, minute >= transitionMinute {
            phase = .pending
            presentation = .actionPrompt
            transitionStatus = .pending
        }
        if case .pending = phase,
           minute >= transitionMinute + reminderGraceMinutes
        {
            deliveries.append(.finalReminder)
            phase = .finalDelivered
            presentation = .finalActionPrompt
            transitionStatus = .pendingAfterFinalReminder
        }
        return deliveries
    }

    /// Calculates the only automatic compensation M2 permits: immediately
    /// following blank time, then the immediately following Rest. This is a
    /// presentation/runtime projection and leaves every saved plan block and
    /// later Focus anchor exactly as authored.
    public var dailyExecutionSchedule: SelectedDayPlanDailyExecutionSchedule {
        guard
            let latestMinute,
            shouldRepresentContinuation,
            let nextBlock,
            latestMinute > sourceBlock.endMinute
        else {
            return SelectedDayPlanDailyExecutionSchedule()
        }

        let continuationEnd = latestMinute
        var coveredBlank: [SelectedDayPlanExecutionInterval] = []
        if sourceBlock.endMinute < nextBlock.startMinute {
            let coveredEnd = min(continuationEnd, nextBlock.startMinute)
            if sourceBlock.endMinute < coveredEnd {
                coveredBlank.append(SelectedDayPlanExecutionInterval(
                    startMinute: sourceBlock.endMinute,
                    endMinute: coveredEnd
                ))
            }
        }

        let remainingDelay = max(0, continuationEnd - nextBlock.startMinute)
        guard remainingDelay > 0, nextBlock.kind == .rest else {
            return SelectedDayPlanDailyExecutionSchedule(
                coveredBlank: coveredBlank,
                unabsorbedDelayMinutes: remainingDelay
            )
        }
        let duration = nextBlock.endMinute - nextBlock.startMinute
        if remainingDelay >= duration {
            return SelectedDayPlanDailyExecutionSchedule(
                coveredBlank: coveredBlank,
                restAdjustment: .skippedForDailyExecution(nextBlock.id),
                unabsorbedDelayMinutes: remainingDelay - duration
            )
        }
        return SelectedDayPlanDailyExecutionSchedule(
            coveredBlank: coveredBlank,
            restAdjustment: .shortened(
                blockID: nextBlock.id,
                startMinute: nextBlock.startMinute + remainingDelay,
                endMinute: nextBlock.endMinute
            )
        )
    }

    /// An answer is never inferred. It ends this transition's reminder
    /// sequence while leaving the authored plan untouched.
    public mutating func respond(
        _ action: SelectedDayPlanTransitionAction
    ) {
        guard nextBlock != nil, isActionable else { return }
        switch action {
        case .startNext:
            currentBlockID = nextBlock!.id
            transitionStatus = .startedNext
        case .skipNext:
            transitionStatus = .skippedNext
        case .continueCurrent:
            transitionStatus = .continuedByUser
        }
        phase = .resolved
        presentation = .none
    }

    private var shouldRepresentContinuation: Bool {
        switch transitionStatus {
        case .pending, .pendingAfterFinalReminder, .continuedByUser:
            true
        default:
            false
        }
    }

    private var isActionable: Bool {
        switch phase {
        case .pending, .finalDelivered:
            true
        case .scheduled, .headsUpDelivered, .resolved, .ineligible:
            false
        }
    }

    private var persistedPhase: SelectedDayPlanReminderOccurrence.Phase? {
        switch phase {
        case .scheduled, .ineligible:
            nil
        case .headsUpDelivered:
            .headsUpDelivered
        case .pending:
            .pending
        case .finalDelivered:
            .finalDelivered
        case .resolved:
            .resolved
        }
    }
}
