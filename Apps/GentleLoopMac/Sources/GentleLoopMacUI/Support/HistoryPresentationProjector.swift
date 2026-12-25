import Foundation

import GentleLoopCore

enum HistoryPresentationProjector {
    static func project(
        state: SessionState,
        workdayRules: [WorkdayRule],
        through date: Date,
        timeZone: TimeZone,
        permitsLegacyHistoryManagement: Bool = true,
        scheduledDays: [String: M3ScheduledHistoryDay] = [:]
    ) -> InsightsViewState {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: date)
        let allInsights = HistoryAggregator.summarize(
            state,
            through: date
        )
        let insightsByDay = Dictionary(
            grouping: allInsights,
            by: \.localDayKey
        )
        let rulesByWeekday = Dictionary(
            grouping: workdayRules,
            by: \.weekday
        )

        let days = (-6...0).compactMap { offset
            -> HistoryDayViewState? in
            guard
                let day = calendar.date(
                    byAdding: .day,
                    value: offset,
                    to: today
                ),
                let weekday = Weekday(
                    rawValue: calendar.component(
                        .weekday,
                        from: day
                    )
                )
            else {
                return nil
            }
            let key = localDayKey(day, calendar: calendar)
            // A day scheduled breaks ran is shown from its runs' records
            // only, so the same time is never counted from both stores.
            // That includes a day whose only time has no evidence: it shows
            // as incomplete instead of as no records.
            let scheduled = scheduledDays[key].flatMap {
                $0.isShownInHistory ? scheduledRecord($0) : nil
            }
            let insights = scheduled != nil ? [] : (insightsByDay[key] ?? []).sorted {
                $0.workdayInstance.startAt
                    < $1.workdayInstance.startAt
            }
            let availability: HistoryDayAvailability
            if scheduled != nil || !insights.isEmpty {
                availability = .recorded
            } else if
                rulesByWeekday[weekday, default: []]
                    .contains(where: \.enabled)
            {
                availability = .noRecordedData
            } else {
                availability = .noWorkWindow
            }
            return HistoryDayViewState(
                localDayKey: key,
                localDate: day,
                availability: availability,
                insights: insights,
                scheduledRecord: scheduled
            )
        }
        let currentKey = localDayKey(today, calendar: calendar)
        return InsightsViewState(
            days: days,
            exportedWorkdayCount: allInsights.count,
            suggestedFileName:
                "Gentle-Loop-History-\(currentKey).csv",
            timeZoneIdentifier: timeZone.identifier,
            retentionPolicy: state.historyRetentionPolicy,
            permitsLegacyHistoryManagement: permitsLegacyHistoryManagement
        )
    }

    /// The storage keys of the seven local days History shows through `date`.
    static func dayKeys(through date: Date, timeZone: TimeZone) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: date)
        return (-6...0).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: today)
                .map { localDayKey($0, calendar: calendar) }
        }
    }

    static func scheduledRecord(
        _ day: M3ScheduledHistoryDay
    ) -> ScheduledHistoryDayViewState {
        ScheduledHistoryDayViewState(
            focusDuration: day.duration(of: .focus),
            restDuration: day.duration(of: .rest),
            idleDuration: day.duration(of: .idle) - day.remindersPausedDuration,
            remindersPausedDuration: day.remindersPausedDuration,
            awayDuration: day.duration(of: .away),
            unavailableDuration: day.duration(of: .unavailable),
            unknownDuration: day.duration(of: .unknown),
            isIncomplete: day.isIncomplete
        )
    }

    private static func localDayKey(
        _ date: Date,
        calendar: Calendar
    ) -> String {
        let components = calendar.dateComponents(
            [.year, .month, .day],
            from: date
        )
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }
}
