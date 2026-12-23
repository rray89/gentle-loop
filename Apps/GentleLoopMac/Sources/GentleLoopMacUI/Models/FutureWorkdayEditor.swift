import Foundation
import Observation
import GentleLoopCore

protocol FutureWorkdayEditing {
    func load(for date: SelectedDayPlanDate) throws -> FutureWorkdayEditSnapshot
    /// Returns the configuration the save committed.
    func save(_ workday: SelectedDayPlanWorkday, replacing snapshot: FutureWorkdayEditSnapshot) throws
        -> GentleLoopConfiguration
}
extension FutureWorkdayService: FutureWorkdayEditing {}

struct FutureWorkdayDraft: Equatable {
    var isEnabled: Bool
    var start: ScheduleClockInput
    var end: ScheduleClockInput
    var endsAtDayBoundary: Bool
    private let savedStart: Int
    private let savedEnd: Int
    init(_ workday: SelectedDayPlanWorkday) {
        isEnabled = workday.isEnabled
        savedStart = workday.startMinute; savedEnd = workday.endMinute
        start = .init(minute: workday.startMinute); end = .init(minute: workday.endMinute)
        endsAtDayBoundary = workday.endMinute == 1_440
    }
    var workday: SelectedDayPlanWorkday? {
        // Turning tracking off retains the saved range for a later enable.
        guard isEnabled else { return .init(isEnabled: false, startMinute: savedStart, endMinute: savedEnd) }
        guard let start = start.minute, let end = endsAtDayBoundary ? 1_440 : end.minute else { return nil }
        return .init(isEnabled: true, startMinute: start, endMinute: end)
    }
}

@MainActor @Observable
final class FutureWorkdayEditor {
    let service: any FutureWorkdayEditing
    private(set) var snapshot: FutureWorkdayEditSnapshot
    var draft: FutureWorkdayDraft
    var observedNow: Date
    var showsDiscard = false
    var persistenceError: String?
    private(set) var requiresReload = false
    /// The configuration the last successful save committed, for handing to
    /// Settings without a separate read-back.
    private(set) var committedConfiguration: GentleLoopConfiguration?

    init(service: any FutureWorkdayEditing, snapshot: FutureWorkdayEditSnapshot, now: Date) {
        self.service = service; self.snapshot = snapshot; draft = .init(snapshot.workday); observedNow = now
    }
    var isDirty: Bool { draft != FutureWorkdayDraft(snapshot.workday) }
    private var todayKey: String { WorkdayCalendar.date(at: observedNow, in: snapshot.timeZone).storageKey }
    /// Past dates are fixed; today stays editable within `startIsFixed`.
    var isReadOnly: Bool { snapshot.date.storageKey < todayKey }
    var isToday: Bool { snapshot.date.storageKey == todayKey }
    /// Today's tracked Workday has begun: its start and tracking stay as they are.
    var startIsFixed: Bool {
        guard isToday, snapshot.workday.isEnabled else { return false }
        guard let start = try? SelectedDayPlanTime.instant(on: snapshot.date, minute: snapshot.workday.startMinute,
                                                           in: snapshot.timeZone) else { return true }
        return observedNow >= start
    }
    var canSave: Bool { isDirty && validationMessage == nil && !requiresReload }
    var conflicts: [SelectedDayPlanBlock] {
        guard let workday = draft.workday, workday.isValid else { return [] }
        return snapshot.plan.blocks.filter { !workday.contains(startMinute: $0.startMinute, endMinute: $0.endMinute) }
    }
    var validationMessage: String? {
        if isReadOnly { return "This date is in the past. Its Workday can no longer be changed." }
        if startIsFixed, draft.isEnabled != snapshot.workday.isEnabled
            || draft.workday.map({ $0.startMinute != snapshot.workday.startMinute }) == true {
            return "Today’s Workday has started. Its start can’t change, but you can move its end."
        }
        guard let workday = draft.workday else { return "Enter a valid time for Start and End." }
        guard workday.endMinute > workday.startMinute else { return "End must be later than Start." }
        guard let start = try? SelectedDayPlanTime.instant(on: snapshot.date, minute: workday.startMinute, in: snapshot.timeZone),
              let end = try? SelectedDayPlanTime.instant(on: snapshot.date, minute: workday.endMinute, in: snapshot.timeZone), end > start else {
            return "This local time does not exist on this date. Choose another time."
        }
        if isToday, workday.isEnabled {
            if (!snapshot.workday.isEnabled || workday.startMinute != snapshot.workday.startMinute), start < observedNow {
                return "Start has already passed. Choose a later time."
            }
            if end <= observedNow { return "End must be later than now." }
        }
        if !conflicts.isEmpty { return "\(workday.isEnabled ? "This Workday would exclude" : "Turning off tracking would exclude") \(conflicts.count) planned \(conflicts.count == 1 ? "block" : "blocks"). Adjust the block or choose a different Workday." }
        return nil
    }
    var dateLabel: String { dateLabel(minute: 720) }
    var followingDateLabel: String { dateLabel(minute: 1_440) }
    var midnight: Date? { try? SelectedDayPlanTime.instant(on: snapshot.date, minute: 0, in: snapshot.timeZone) }
    private func dateLabel(minute: Int) -> String {
        guard let date = try? SelectedDayPlanTime.instant(on: snapshot.date, minute: minute, in: snapshot.timeZone) else { return snapshot.date.storageKey }
        let formatter = DateFormatter(); formatter.timeZone = snapshot.timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEE MMMM d")
        return formatter.string(from: date)
    }
    func refresh(at now: Date) { observedNow = max(observedNow, now) }
    func requestClose() -> Bool {
        if showsDiscard { showsDiscard = false; return false }
        if isDirty { showsDiscard = true; return false }
        return true
    }
    func reload() {
        do {
            snapshot = try service.load(for: snapshot.date)
            requiresReload = false; persistenceError = nil
        } catch { persistenceError = "Couldn’t reload this Workday. Your changes are still here." }
    }
    func save() -> Bool {
        guard canSave, let workday = draft.workday else { return false }
        do { committedConfiguration = try service.save(workday, replacing: snapshot); return true }
        catch FutureWorkdayError.staleSnapshot {
            requiresReload = true
            persistenceError = "The schedule changed. Reload the latest schedule to review it with your entered times before saving."
        } catch FutureWorkdayError.readOnlyDate {
            if let midnight { observedNow = max(observedNow, midnight) }
            persistenceError = nil
        } catch FutureWorkdayError.startFixed {
            persistenceError = "Today’s Workday has started or its new start has passed. Your saved Workday is unchanged."
        } catch FutureWorkdayError.endInPast {
            persistenceError = "Today’s Workday can’t end at or before now. Your saved Workday is unchanged."
        } catch {
            persistenceError = "Couldn’t save this Workday. Your changes are still here. Try Save again."
        }
        return false
    }
}
