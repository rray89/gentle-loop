import SwiftUI

/// A workday start or end time as the system time field: type the hour or
/// minute directly, or use its arrows. The value is a minute of the day
/// (0..<1440), shown in the person's 12- or 24-hour format. The system field
/// is light, so it simply redraws with its row and follows locale changes.
struct WorkdayTimeField: View {
    let title: String
    @Binding var minute: Int
    var enabled = true

    var body: some View {
        DatePicker(title, selection: Binding(
            get: { Self.date(for: minute) },
            set: { minute = Self.minute(of: $0) }
        ), displayedComponents: .hourAndMinute)
        .datePickerStyle(.stepperField)
        .labelsHidden()
        .environment(\.calendar, Self.calendar)
        .environment(\.timeZone, Self.calendar.timeZone)
        .disabled(!enabled)
    }

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// 2001-01-15 at `minute`, in UTC: a fixed day, so no time-zone or
    /// daylight-saving change can move the shown time.
    static func date(for minute: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: 14 * 86_400 + TimeInterval(((minute % 1_440) + 1_440) % 1_440) * 60)
    }

    static func minute(of date: Date) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
}
