import SwiftUI

/// Both editors retain the same ordinary clock input and explicit midnight
/// mode. Toggling the mode never overwrites the previous ordinary End edit.
struct ScheduleTimeField: View {
    @Binding var input: ScheduleClockInput
    let label: String
    let error: String?
    let prefix: String
    var body: some View {
        HStack(spacing: 10) {
            ScheduleClockTextField(input: $input, label: label, error: error, prefix: prefix).frame(height: 32)
            Picker("\(label) AM or PM", selection: $input.isPM) {
                Text("AM").tag(false); Text("PM").tag(true)
            }
            .labelsHidden().frame(width: 82)
            .accessibilityIdentifier("\(prefix).\(label.lowercased()).meridiem")
        }
        .padding(4)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(error == nil ? Color.clear : .red, lineWidth: 1))
    }
}

struct ScheduleEndTimeField: View {
    @Binding var input: ScheduleClockInput
    @Binding var endsAtDayBoundary: Bool
    let dateLabel: String
    let followingDateLabel: String
    let error: String?
    let prefix: String
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("End endpoint", selection: $endsAtDayBoundary) {
                Text("Time").tag(false); Text("End of day").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("\(prefix).end-mode")
            if endsAtDayBoundary {
                VStack(alignment: .leading, spacing: 4) {
                    Text("End of \(dateLabel)")
                    Text("Midnight as \(followingDateLabel) begins").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("End of \(dateLabel). Midnight as \(followingDateLabel) begins.")
            } else {
                ScheduleTimeField(input: $input, label: "End", error: error, prefix: prefix)
            }
        }
    }
}
