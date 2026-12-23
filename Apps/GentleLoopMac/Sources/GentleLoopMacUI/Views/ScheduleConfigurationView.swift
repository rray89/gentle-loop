import SwiftUI

import GentleLoopCore

/// The recurring Workday section inside Settings' existing autosaving Form.
/// Single-date overrides remain in the future date's Schedule header.
struct ScheduleConfigurationView: View {
    @Binding var workdays: [WorkdayConfigurationDraft]
    let timeZoneIdentifier: String

    var body: some View {
        Section {
            Text("Choose your recurring days and tracking times. Changes begin tomorrow; today and past Workdays stay fixed.")
                .foregroundStyle(.secondary)
            Text("Single-date changes made in Schedule keep their saved settings.")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Tracking time zone", value: timeZoneIdentifier)
        }
        Section("Weekly Workdays") {
            ForEach($workdays) { $workday in
                WorkdayConfigurationRow(draft: $workday)
            }
        }
        .accessibilityIdentifier("settings.schedule.workdays")
    }
}

private struct WorkdayConfigurationRow: View {
    @Binding var draft: WorkdayConfigurationDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(weekdayName(draft.weekday), isOn: $draft.enabled)
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings.schedule.\(draft.weekday.rawValue).enabled")
            if draft.enabled {
                HStack(spacing: 16) {
                    ScheduleTimePicker(title: "Start", dayName: weekdayName(draft.weekday), weekday: draft.weekday.rawValue,
                                       selection: $draft.startMinute, isEnd: false)
                    ScheduleTimePicker(title: "End", dayName: weekdayName(draft.weekday), weekday: draft.weekday.rawValue,
                                       selection: $draft.endMinute, isEnd: true)
                }
            } else {
                Text("Not tracked").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .accessibilityIdentifier(AccessibilityID.scheduleWorkday(draft.weekday))
    }
}

/// A labelled workday time field. 12:00 AM as an end time is the end of the day.
private struct ScheduleTimePicker: View {
    let title: String
    let dayName: String
    let weekday: Int
    @Binding var selection: Int
    let isEnd: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            WorkdayTimeField(title: title, minute: $selection)
                .accessibilityLabel("\(dayName), \(title)")
                .accessibilityIdentifier("settings.schedule.\(weekday).\(isEnd ? "end" : "start")")
            // The recurring rule stores its exclusive day endpoint as 0.
            if isEnd && selection == 0 {
                Text("End of day").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum ScheduleTimeOption {
    private static let regular = Array(stride(from: 0, to: 24 * 60, by: 15))

    static func options(including minute: Int) -> [Int] {
        guard !regular.contains(minute) else { return regular }
        return (regular + [minute]).sorted()
    }

    static func label(for minute: Int) -> String {
        GentleLoopConfigurationPresentation.timeLabel(for: minute)
    }
}

private func weekdayName(_ weekday: Weekday) -> String {
    Calendar.autoupdatingCurrent.weekdaySymbols[weekday.rawValue - 1]
}
