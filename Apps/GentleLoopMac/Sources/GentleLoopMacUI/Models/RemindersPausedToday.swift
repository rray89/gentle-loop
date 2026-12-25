import Foundation
import Observation

import GentleLoopCore

/// "Pause reminders for today": a date-scoped choice, keyed by the local day
/// it was made on. It is active only while that same local day is current, so
/// the next day reminders resume without any write.
///
/// It is deliberately not part of `GentleLoopConfiguration`, the selected-day
/// plans or the M3 runtime/session data, so pausing never changes the plan or
/// configuration digests the execution layer checks.
public struct RemindersPausedForDay: Codable, Equatable, Hashable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    /// `SelectedDayPlanDate.storageKey` of the paused local day.
    public let dayKey: String

    public init(dayKey: String) {
        version = Self.currentVersion
        self.dayKey = dayKey
    }

    public func isActive(onDayKey key: String) -> Bool {
        dayKey == key
    }

    private enum CodingKeys: String, CodingKey { case version, dayKey }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        dayKey = try values.decode(String.self, forKey: .dayKey)
        guard version == Self.currentVersion, SelectedDayPlanDate(iso8601Date: dayKey) != nil else {
            throw DecodingError.dataCorruptedError(
                forKey: .dayKey, in: values,
                debugDescription: "Unsupported reminders pause"
            )
        }
    }
}

/// Owns the durable "Pause reminders for today" value and announces changes.
///
/// Storage choice: the app's own defaults domain, like the device-local icon
/// preference. The live data root keeps a closed file inventory (retention,
/// reset and admission refuse unknown files), and the runtime/session records
/// feed the execution layer's digests, so neither is a safe home for this
/// small device-local value. A committed Reset Gentle Loop removes it.
@MainActor
@Observable
public final class RemindersPausedTodayStore {
    public static let defaultsKey = "GentleLoopRemindersPausedForDay"

    /// The most recent saved pause, which may belong to an earlier day.
    public private(set) var pause: RemindersPausedForDay?
    /// What the paused time was, for Today and History.
    @ObservationIgnored
    let log: RemindersPauseLog

    @ObservationIgnored
    private let save: (Data) -> Void
    @ObservationIgnored
    private let remove: () -> Void
    @ObservationIgnored
    private let now: () -> Date
    /// The zone that defines "today". The app store binds this to the
    /// selected plan zone so the pause, Schedule and the executor agree.
    @ObservationIgnored
    public var dayTimeZone: () -> TimeZone
    @ObservationIgnored
    private var changeHandlers: [UUID: @MainActor (RemindersPausedForDay?) -> Void] = [:]

    public init(
        load: () -> Data?,
        save: @escaping (Data) -> Void,
        remove: @escaping () -> Void,
        now: @escaping () -> Date = Date.init,
        dayTimeZone: @escaping () -> TimeZone = { .autoupdatingCurrent },
        log: RemindersPauseLog? = nil
    ) {
        self.log = log ?? .volatile()
        pause = load().flatMap { try? JSONDecoder().decode(RemindersPausedForDay.self, from: $0) }
        self.save = save
        self.remove = remove
        self.now = now
        self.dayTimeZone = dayTimeZone
    }

    /// The installed app's own defaults domain.
    public static func userDefaults(
        _ defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) -> RemindersPausedTodayStore {
        RemindersPausedTodayStore(
            load: { defaults.data(forKey: defaultsKey) },
            save: { defaults.set($0, forKey: defaultsKey) },
            remove: { defaults.removeObject(forKey: defaultsKey) },
            now: now,
            log: .userDefaults(defaults)
        )
    }

    /// Process-lifetime storage for previews, fixtures and tests, so they
    /// never read or write a person's real choice.
    public static func volatile(
        _ initial: RemindersPausedForDay? = nil,
        now: @escaping () -> Date = Date.init,
        dayTimeZone: @escaping () -> TimeZone = { .autoupdatingCurrent }
    ) -> RemindersPausedTodayStore {
        let data = initial.flatMap { try? JSONEncoder().encode($0) }
        return RemindersPausedTodayStore(
            load: { data }, save: { _ in }, remove: {},
            now: now, dayTimeZone: dayTimeZone
        )
    }

    /// The store for an ordinary live launch. A Debug acceptance launch
    /// against an isolated data root gets a volatile store.
    public static func live(
        arguments: [String] = CommandLine.arguments,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) -> RemindersPausedTodayStore {
        LiveDataStoreRoot.isProductionHistoryCheck(arguments: arguments)
            ? .volatile(now: now)
            : .userDefaults(defaults, now: now)
    }

    /// The local day key for `date` in the bound day zone.
    public func dayKey(for date: Date) -> String {
        WorkdayCalendar.date(at: date, in: dayTimeZone()).storageKey
    }

    public func isPaused(onDayKey key: String) -> Bool {
        pause?.isActive(onDayKey: key) == true
    }

    /// Whether reminders are paused on the local day containing `date`.
    public func isPaused(on date: Date) -> Bool {
        isPaused(onDayKey: dayKey(for: date))
    }

    /// Whether reminders are paused for the current local day. Reading it
    /// tracks `pause`, so SwiftUI views refresh when it is toggled.
    public var isPausedToday: Bool {
        isPaused(on: now())
    }

    /// Pause the rest of today's reminders. Idempotent.
    public func pauseToday() {
        let next = RemindersPausedForDay(dayKey: dayKey(for: now()))
        guard pause != next else { return }
        guard let data = try? JSONEncoder().encode(next) else { return }
        save(data)
        pause = next
        notify()
    }

    /// Resume today's reminders. Idempotent; a stale earlier-day value is
    /// also cleared.
    public func resumeToday() {
        guard pause != nil else { return }
        remove()
        pause = nil
        notify()
    }

    public func setPausedToday(_ paused: Bool) {
        paused ? pauseToday() : resumeToday()
    }

    /// Registers a change callback (pause or resume). Keep the returned
    /// token to remove it; the executor uses this to re-evaluate reminders.
    @discardableResult
    public func addChangeHandler(
        _ handler: @escaping @MainActor (RemindersPausedForDay?) -> Void
    ) -> UUID {
        let token = UUID()
        changeHandlers[token] = handler
        return token
    }

    public func removeChangeHandler(_ token: UUID) {
        changeHandlers[token] = nil
    }

    /// Removes the saved value. Idempotent, so an interrupted reset can
    /// repeat it when its completion resumes.
    func resetToDefault() {
        remove()
        log.removeAll()
        guard pause != nil else { return }
        pause = nil
        notify()
    }

    private func notify() {
        for handler in changeHandlers.values { handler(pause) }
    }
}
