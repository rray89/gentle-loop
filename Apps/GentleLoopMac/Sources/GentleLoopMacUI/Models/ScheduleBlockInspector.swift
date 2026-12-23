import Foundation
import Observation
import GentleLoopCore

struct ScheduleClockInput: Equatable {
    var text: String
    var isPM: Bool

    init(minute: Int) {
        let value = min(1_439, max(0, minute))
        text = String(format: "%d:%02d", (value / 60 + 11) % 12 + 1, value % 60)
        isPM = value >= 720
    }

    var minute: Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let hour = Int(parts[0]), (1...12).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute) else { return nil }
        return (hour % 12) * 60 + minute + (isPM ? 720 : 0)
    }

    mutating func step(_ delta: Int) {
        guard let minute else { return }
        self = Self(minute: min(1_439, max(0, minute + delta)))
    }
}

struct ScheduleBlockDraft: Equatable {
    let id: UUID
    var title: String
    var kind: SelectedDayPlanBlockKind?
    var start: ScheduleClockInput
    var end: ScheduleClockInput
    var endsAtDayBoundary: Bool

    var endMinute: Int? { endsAtDayBoundary ? 1_440 : end.minute }
    var displayTitle: String { title.isEmpty ? (kind == .focus ? "Focus" : kind == .rest ? "Rest" : "New block") : title }
}

/// One editor owns one revision. Raw invalid input stays visible until corrected;
/// only the existing PlanCommandService crosses the durable write boundary.
@MainActor @Observable
final class ScheduleBlockInspector {
    enum Confirmation { case discard, delete }
    let service: PlanCommandService
    let plan: SelectedDayPlan
    let workday: SelectedDayPlanWorkday
    let timeZone: TimeZone
    let original: SelectedDayPlanBlock?
    let initial: ScheduleBlockDraft
    var draft: ScheduleBlockDraft
    var observedNow: Date
    var confirmation: Confirmation?
    var persistenceError: String?
    private(set) var permanentlyReadOnly = false
    /// The Focus in progress: only its end can change, later up to the next
    /// block or earlier but not before now.
    let endOnly: Bool

    init(service: PlanCommandService, plan: SelectedDayPlan, workday: SelectedDayPlanWorkday,
         timeZone: TimeZone, now: Date, draft: ScheduleBlockDraft, original: SelectedDayPlanBlock? = nil,
         endOnly: Bool = false) {
        self.service = service; self.plan = plan; self.workday = workday; self.timeZone = timeZone
        self.observedNow = now; self.draft = draft; initial = draft; self.original = original
        self.endOnly = endOnly && original != nil
    }

    static func create(service: PlanCommandService, day: CurrentWeekScheduleState.Day,
                       at clickedMinute: Double, timeZone: TimeZone, now: Date) -> ScheduleBlockInspector? {
        guard service.permitsAuthoring, clickedMinute.isFinite, day.workday.isEnabled,
              clickedMinute >= Double(day.workday.startMinute), clickedMinute < Double(day.workday.endMinute),
              !day.plan.blocks.contains(where: { Double($0.startMinute) <= clickedMinute && clickedMinute < Double($0.endMinute) }) else { return nil }
        let previousEnd = day.plan.blocks.filter { Double($0.endMinute) <= clickedMinute }.map(\.endMinute).max()
        let tick = Int(ceil(clickedMinute / 5)) * 5
        let start = previousEnd.flatMap { clickedMinute - Double($0) <= 5 ? $0 : nil } ?? tick
        let next = day.plan.blocks.filter { $0.startMinute >= start }.map(\.startMinute).min() ?? day.workday.endMinute
        let end = min(start + 30, next, day.workday.endMinute)
        guard end > start,
              let instant = try? SelectedDayPlanTime.instant(on: day.id, minute: start, in: timeZone),
              let endInstant = try? SelectedDayPlanTime.instant(on: day.id, minute: end, in: timeZone),
              endInstant.timeIntervalSince(instant) >= 180, instant > now else { return nil }
        let draft = ScheduleBlockDraft(id: UUID(), title: "", kind: nil,
                                       start: .init(minute: start), end: .init(minute: end), endsAtDayBoundary: end == 1_440)
        return Self(service: service, plan: day.plan, workday: day.workday, timeZone: timeZone, now: now, draft: draft)
    }

    static func edit(service: PlanCommandService, day: CurrentWeekScheduleState.Day,
                     block: SelectedDayPlanBlock, timeZone: TimeZone, now: Date) -> ScheduleBlockInspector? {
        guard service.permitsAuthoring else { return nil }
        let endOnly = isEndEditable(block, in: day.plan, timeZone: timeZone, now: now)
        guard endOnly || (isEditable(block, in: day.plan, timeZone: timeZone, now: now)
                && (try? service.validateEditableMutation(blocks: day.plan.blocks.filter { $0.id != block.id }, for: day.id)) != nil)
        else { return nil }
        let draft = ScheduleBlockDraft(id: block.id, title: block.note, kind: block.kind,
                                       start: .init(minute: block.startMinute), end: .init(minute: block.endMinute),
                                       endsAtDayBoundary: block.endMinute == 1_440)
        return Self(service: service, plan: day.plan, workday: day.workday, timeZone: timeZone, now: now, draft: draft,
                    original: block, endOnly: endOnly)
    }

    /// A Focus that has started and not ended: its end alone can be edited.
    nonisolated static func isEndEditable(_ block: SelectedDayPlanBlock, in plan: SelectedDayPlan, timeZone: TimeZone, now: Date) -> Bool {
        guard block.kind == .focus,
              let start = try? SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: timeZone),
              let end = try? SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: timeZone) else { return false }
        return start <= now && now < end
    }

    static func isEditable(_ block: SelectedDayPlanBlock, in plan: SelectedDayPlan, timeZone: TimeZone, now: Date) -> Bool {
        !plan.immutableBlockIDs.contains(block.id)
            && ((try? SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: timeZone)).map { $0 > now } ?? false)
    }

    var isDirty: Bool { draft != initial }
    var isReadOnly: Bool {
        if endOnly, let original { return !Self.isEndEditable(original, in: plan, timeZone: timeZone, now: observedNow) }
        return permanentlyReadOnly || original.map { !Self.isEditable($0, in: plan, timeZone: timeZone, now: observedNow) } == true
    }
    var canDelete: Bool { original != nil && !isReadOnly && !endOnly }
    var canSave: Bool { draft.kind != nil && validationMessage == nil && !isReadOnly }
    var duration: Int? {
        guard let start = startResolution?.instant, let end = endResolution?.instant else { return nil }
        return Int(end.timeIntervalSince(start) / 60)
    }
    var validationMessage: String? {
        if isReadOnly { return endOnly ? "This Focus has ended and can no longer be changed." : "This block has started and can no longer be changed." }
        guard let start = draft.start.minute, let end = draft.endMinute else { return "Enter a valid time for Start and End." }
        if startResolution == .gap { return "DST Gap: Start does not exist on this date in \(timeZone.identifier). Choose another time." }
        if endResolution == .gap { return "DST Gap: End does not exist on this date in \(timeZone.identifier). Choose another time." }
        guard end > start else { return "End must be later than Start." }
        guard workday.contains(startMinute: start, endMinute: end) else { return "Keep this block within this date’s Workday." }
        if let conflict = plan.blocks.first(where: { $0.id != draft.id && start < $0.endMinute && end > $0.startMinute }) {
            return "Overlaps “\(Self.title(conflict))” (\(Self.timeRange(conflict.startMinute, conflict.endMinute)))."
        }
        guard let startsAt = startResolution?.instant, let endsAt = endResolution?.instant else {
            return "Enter a valid time for Start and End."
        }
        // Unchanged saved endpoints retain their existing facts, matching the
        // B01 authoring path. New or retimed blocks use the elapsed minimum.
        let keepsSavedTimes = original?.startMinute == start && original?.endMinute == end
        guard keepsSavedTimes || endsAt.timeIntervalSince(startsAt) >= 180 else {
            return "A block must be at least 3 minutes of elapsed time."
        }
        if endOnly {
            guard endsAt > observedNow else { return "End must be later than now." }
            return nil
        }
        guard startsAt > observedNow else { return "Start must be in the future." }
        return nil
    }

    private var startResolution: SelectedDayPlanTime.Resolution? {
        draft.start.minute.flatMap { try? SelectedDayPlanTime.resolve(on: plan.date, minute: $0, in: timeZone) }
    }
    private var endResolution: SelectedDayPlanTime.Resolution? {
        draft.endMinute.flatMap { try? SelectedDayPlanTime.resolve(on: plan.date, minute: $0, in: timeZone) }
    }

    /// Read-only context for this draft. Persisted records retain their B01
    /// evidence and UTC facts; this does not backfill or adopt a database.
    var timeZoneContext: String {
        func endpoint(_ label: String, _ resolution: SelectedDayPlanTime.Resolution?) -> String? {
            guard let instant = resolution?.instant else { return nil }
            let seconds = timeZone.secondsFromGMT(for: instant)
            let offset = String(format: "UTC%@%02d:%02d", seconds < 0 ? "−" : "+", abs(seconds) / 3_600, abs(seconds) % 3_600 / 60)
            if case .foldFirst = resolution { return "\(label): repeated time · first occurrence (\(offset))" }
            return "\(label): \(offset)"
        }
        return ([timeZone.identifier] + [endpoint("Start", startResolution), endpoint("End", endResolution)].compactMap { $0 })
            .joined(separator: "\n")
    }

    var dateLabel: String {
        guard let date = try? SelectedDayPlanTime.instant(on: plan.date, minute: 720, in: timeZone) else { return plan.date.storageKey }
        let formatter = DateFormatter(); formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEE MMM d")
        return formatter.string(from: date)
    }
    var followingDateLabel: String {
        guard let date = try? SelectedDayPlanTime.instant(on: plan.date, minute: 1_440, in: timeZone) else { return "the next date" }
        let formatter = DateFormatter(); formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEE MMM d")
        return formatter.string(from: date)
    }
    var deleteMessage: String {
        guard let original else { return "" }
        return "“\(Self.title(original))” · \(dateLabel) · \(Self.timeRange(original.startMinute, original.endMinute))"
    }

    /// true means the caller can dismiss. Repeated Esc in a confirmation keeps
    /// editing, as does an outside click handled by the same production bridge.
    func requestClose() -> Bool {
        if confirmation != nil { confirmation = nil; return false }
        if isDirty { confirmation = .discard; return false }
        return true
    }

    func refresh(at now: Date) {
        observedNow = now
        if !endOnly, let current = try? service.load(for: plan.date), current.immutableBlockIDs.contains(draft.id) {
            permanentlyReadOnly = true
        }
        if isReadOnly { confirmation = nil }
    }

    func save() -> Bool {
        guard canSave, var kind = draft.kind, var start = draft.start.minute, let end = draft.endMinute else { return false }
        var note = draft.title
        // The Focus in progress keeps everything but its end.
        if endOnly, let original { kind = original.kind; start = original.startMinute; note = original.note }
        let block = SelectedDayPlanBlock(id: draft.id, kind: kind, startMinute: start, endMinute: end, note: note,
                                         startPolicyOverride: original?.startPolicyOverride, askFirstGraceOverride: original?.askFirstGraceOverride)
        var blocks = plan.blocks.filter { $0.id != block.id }; blocks.append(block)
        blocks.sort { $0.startMinute < $1.startMinute }
        do {
            try service.save(blocks: blocks, for: plan.date, expectedRevision: plan.revision, within: workday)
            return true
        } catch { persistenceError = Self.message(for: error); return false }
    }

    func delete() -> Bool {
        guard confirmation == .delete, canDelete, let original else { return false }
        confirmation = nil
        do {
            _ = try service.delete(original, for: plan.date, expectedRevision: plan.revision, within: workday)
            return true
        } catch { persistenceError = Self.message(for: error); return false }
    }

    static func title(_ block: SelectedDayPlanBlock) -> String { block.note.isEmpty ? (block.kind == .focus ? "Focus" : "Rest") : block.note }
    static func timeRange(_ start: Int, _ end: Int) -> String {
        func label(_ minute: Int) -> String {
            if minute == 1_440 { return "End of day" }
            let input = ScheduleClockInput(minute: minute)
            return "\(input.text) \(input.isPM ? "PM" : "AM")"
        }
        return "\(label(start))–\(label(end))"
    }
    private static func message(for error: Error) -> String {
        switch error {
        case SelectedDayPlanTime.ResolutionError.nonexistentTime: "DST Gap: this local time does not exist. Your changes are still here; choose another time."
        case PlanCommandServiceError.invalidPlan(.durationBelowMinimum): "A block must be at least 3 minutes of elapsed time. Your changes are still here."
        case PlanCommandServiceError.staleRevision: "The schedule changed. Close this edit and reopen the block to review the latest times. Your changes are still here."
        case PlanCommandServiceError.pastTimeReadOnly: "This block has started and can no longer be changed. Your saved plan is unchanged."
        case PlanCommandServiceError.nonCanonicalWorkday: "The Workday changed. Close this edit and reopen it to review the latest times."
        default: "Couldn’t save this block. Your changes are still here. Try Save again."
        }
    }
}
