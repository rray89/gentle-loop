import Foundation

import GentleLoopCore

public enum GentleLoopConfigurationPresentation {
    public static func messageKey(
        for error: any Error
    ) -> String {
        if let error = error as? GentleLoopConfigurationStoreError {
            switch error {
            case .workdayConflicts, .workdayWouldInvalidatePlan:
                return "settings.error.workday_conflicts"
            default:
                break
            }
        }
        if let error = error as? ScheduleValidationError {
            switch error {
            case .overlappingRules:
                return "settings.error.schedule_overlap"
            case .outsideWorkWindow:
                return "settings.error.outside_work_window"
            case
                .invalidRule,
                .duplicateRuleID:
                return "settings.error.invalid_schedule"
            case .invalidWorkdaySchedule:
                return "settings.error.invalid_workday"
            }
        }
        if
            let error =
                error as? GentleLoopConfigurationValidationError,
            error == .invalidCadence
        {
            return "settings.error.invalid_cadence"
        }
        if
            let error =
                error as? GentleLoopConfigurationValidationError,
            error == .invalidWorkdayShape
        {
            return "settings.error.invalid_workday"
        }
        if
            let error =
                error as? GentleLoopConfigurationValidationError,
            error == .invalidProtectionConfiguration
        {
            return "settings.error.invalid_protection"
        }
        if error is WorkdayScheduleValidationError {
            return "settings.error.invalid_workday"
        }
        if
            let error =
                error as? GentleLoopConfigurationApplicationError,
            error == .conflict
        {
            return "settings.error.conflict"
        }
        return "settings.error.save_failed"
    }

    public static func timeLabel(
        for minute: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        // 2001-01-15 00:00 UTC plus the minute of day. Pickers ask for every
        // half hour on every render, so the formatter is built once per locale.
        let date = Date(timeIntervalSinceReferenceDate: 14 * 86_400 + TimeInterval(minute) * 60)
        return TimeLabelFormatters.shared.formatter(for: locale).string(from: date)
    }
}

/// Short-time formatters by locale. A system locale or 12/24-hour change
/// clears them, so labels always follow the person's current settings.
final class TimeLabelFormatters: @unchecked Sendable {
    static let shared = TimeLabelFormatters()

    private let lock = NSLock()
    private var formatters: [String: DateFormatter] = [:]
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.clear() }
    }

    func clear() {
        lock.withLock { formatters.removeAll() }
    }

    func formatter(for locale: Locale) -> DateFormatter {
        lock.withLock {
            // The current locale's identifier does not carry the system
            // 24-hour setting, so the hour cycle is part of the key.
            let key = "\(locale.identifier)|\(locale.hourCycle)"
            if let cached = formatters[key] { return cached }
            var calendar = Calendar(identifier: .gregorian)
            let timeZone = TimeZone(secondsFromGMT: 0)!
            calendar.timeZone = timeZone
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            formatters[key] = formatter
            return formatter
        }
    }
}
