import Foundation

/// What the time of a "Pause reminders for today" was, while no run was open
/// to record it: Idle, or Away while the Mac was locked or asleep. When the
/// app was closed during the pause and reopened the same day, still paused,
/// the time between is Unavailable after a normal quit and Unknown otherwise.
public struct RemindersPauseInterval: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Still going when it was last saved: the current one, or the last
        /// one of a process that ended without recording its quit.
        case open
        /// Ended by quitting the app during the pause.
        case quit
        case ended
    }

    public let id: UUID
    /// `SelectedDayPlanDate.storageKey` of the workday paused.
    public let dayKey: String
    public let kind: M3ActualKind
    public let start: Date
    /// For an `open` interval, the last time it was known to go on.
    public internal(set) var end: Date
    public internal(set) var state: State
    /// The workday it belongs to. Time outside it is not shown.
    public internal(set) var workday: DateInterval
}

/// The device-local record of the time reminders were paused, beside the
/// pause itself and for the same reason (see `RemindersPausedTodayStore`).
/// It changes no plan, configuration or run, so an earlier build that does
/// not know it shows this time as it did before. Clear History removes what
/// ended before its cutoff, and Reset Gentle Loop removes all of it.
@MainActor
public final class RemindersPauseLog {
    public static let defaultsKey = "GentleLoopRemindersPauseLog"
    /// How often a continuing interval is saved, so that a crash loses no more.
    static let saveInterval: TimeInterval = 60
    static let retention: TimeInterval = 90 * 86_400

    private(set) var entries: [RemindersPauseInterval]
    /// The interval this process is in now.
    private var currentID: UUID?
    private var savedAt = Date.distantPast
    private let save: (Data) -> Void
    private let remove: () -> Void

    public init(load: () -> Data?, save: @escaping (Data) -> Void, remove: @escaping () -> Void) {
        entries = load().flatMap { try? JSONDecoder().decode([RemindersPauseInterval].self, from: $0) } ?? []
        self.save = save
        self.remove = remove
    }

    static func userDefaults(_ defaults: UserDefaults) -> RemindersPauseLog {
        RemindersPauseLog(load: { defaults.data(forKey: defaultsKey) },
                          save: { defaults.set($0, forKey: defaultsKey) },
                          remove: { defaults.removeObject(forKey: defaultsKey) })
    }

    static func volatile() -> RemindersPauseLog {
        RemindersPauseLog(load: { nil }, save: { _ in }, remove: {})
    }

    /// Reminders are paused at `now` and the time is `kind`: continues the
    /// current interval, or ends it and begins one.
    func hold(_ kind: M3ActualKind, dayKey: String, workday: DateInterval, at now: Date) {
        if let index = currentIndex, entries[index].dayKey == dayKey, entries[index].kind == kind {
            let changed = entries[index].workday != workday
            entries[index].workday = workday
            entries[index].end = max(entries[index].start, now)
            if changed || now.timeIntervalSince(savedAt) >= Self.saveInterval { write(at: now) }
            return
        }
        if currentIndex != nil {
            close(.ended, at: now)
        } else if let index = entries.indices.last, entries[index].state != .ended {
            // The app was closed during a pause and opened again.
            let last = entries[index]
            entries[index].state = .ended
            if last.dayKey == dayKey, last.end < now {
                entries.append(.init(id: UUID(), dayKey: dayKey, kind: last.state == .quit ? .unavailable : .unknown,
                                     start: last.end, end: now, state: .ended, workday: workday))
            }
        }
        // After the clock is set back, the time already recorded is not counted twice.
        let start = max(now, entries.last?.end ?? now)
        let next = RemindersPauseInterval(id: UUID(), dayKey: dayKey, kind: kind, start: start, end: start,
                                          state: .open, workday: workday)
        entries.append(next)
        currentID = next.id
        write(at: now)
    }

    /// Reminders are no longer paused, or the app is quitting. Does nothing
    /// when no interval is current.
    func end(at now: Date, quitting: Bool) {
        guard currentIndex != nil else { return }
        close(quitting ? .quit : .ended, at: now)
        write(at: now)
    }

    /// The intervals as of `now`; the current one reaches it.
    func intervals(observedAt now: Date) -> [RemindersPauseInterval] {
        entries.map { entry in
            guard entry.id == currentID else { return entry }
            var entry = entry
            entry.end = max(entry.start, now)
            return entry
        }
    }

    /// Clear History removed the records that ended at or before `cutoff`.
    func removeEnded(by cutoff: Date) {
        let kept = entries.filter { $0.id == currentID || $0.end > cutoff }
        guard kept.count != entries.count else { return }
        entries = kept
        write(at: savedAt)
    }

    func removeAll() {
        entries = []
        currentID = nil
        remove()
    }

    private var currentIndex: Int? {
        currentID.flatMap { id in entries.lastIndex { $0.id == id } }
    }

    private func close(_ state: RemindersPauseInterval.State, at now: Date) {
        if let index = currentIndex {
            entries[index].end = max(entries[index].start, now)
            entries[index].state = state
        }
        currentID = nil
    }

    private func write(at now: Date) {
        entries.removeAll { $0.id != currentID && $0.end < now.addingTimeInterval(-Self.retention) }
        savedAt = now
        guard let data = try? JSONEncoder().encode(entries) else { return }
        save(data)
    }
}
