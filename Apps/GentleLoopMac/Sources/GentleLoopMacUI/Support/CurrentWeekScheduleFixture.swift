#if DEBUG
import Foundation
import GentleLoopCore

/// Deterministic inputs for the production Schedule view and a future Lab
/// adapter. Only a fresh, guarded temporary directory may be seeded.
public enum CurrentWeekScheduleFixture {
    public enum Scenario: Sendable { case todayWithBlocks, todayWithoutBlocks }
    public static let now = Date(timeIntervalSince1970: 1_787_772_120) // 2026-08-26 12:22 Vancouver
    public static let timeZone = TimeZone(identifier: "America/Vancouver")!

    public static func makeService(rootURL: URL, scenario: Scenario) throws -> PlanCommandService {
        let root = try FixtureStoreRoot.prepare(rootURL)
        guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw UITestConfigurationError.unsafeTemporaryStore
        }
        let repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "gentle-loop-v1.sqlite"))
        let rules = Weekday.allCases.map { weekday in
            let value = weekday.rawValue
            let start = value == 3 ? 11 : value == 5 ? 8 : value == 1 ? 10 : 9
            let end = value == 3 ? 19 : value == 5 ? 16 : value == 1 ? 14 : 18
            return WorkdayRule(id: UUID(), revision: 0, weekday: weekday, enabled: value != 7,
                               localStartTime: .init(hour: start, minute: 0),
                               localEndTime: .init(hour: end, minute: 0))
        }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
            scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: timeZone.identifier, baselineRules: rules))
        try repository.install(M3DataSnapshot(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: UUID(), configuration: try JSONEncoder().encode(configuration),
                           session: nil, onboarding: nil, activeExecutionID: nil), quarantine: []))
        let service = PlanCommandService(
            store: M3SelectedDayPlanStore(repository: repository, timeZone: timeZone),
            workdayProvider: FixtureWorkdays()
        )
        let week = try CurrentWeekScheduleState.load(service: service, now: now, timeZone: timeZone)
        for (index, day) in week.days.enumerated() where day.workday.isEnabled {
            if day.isToday && scenario == .todayWithoutBlocks { continue }
            let start = day.isToday ? 12 * 60 + 15 : day.workday.startMinute + 15
            let blocks = [
                SelectedDayPlanBlock(id: id(index * 3 + 1), kind: .focus, startMinute: start, endMinute: start + 45,
                                     note: day.isToday ? "Write M3 PRD" : "Focused work — a long title stays in its date column"),
                SelectedDayPlanBlock(id: id(index * 3 + 2), kind: .rest, startMinute: start + 45, endMinute: start + 60,
                                     note: "Walk outside"),
                SelectedDayPlanBlock(id: id(index * 3 + 3), kind: .focus, startMinute: start + 60, endMinute: start + 135,
                                     note: "Design review")
            ]
            try service.save(blocks: blocks, for: day.id, expectedRevision: 0, within: day.workday)
        }
        return service
    }

    private static func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "a0500000-0000-0000-0000-%012d", value))!
    }

    private struct FixtureWorkdays: SelectedDayPlanWorkdayProviding {
        func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let instant = calendar.date(from: DateComponents(year: date.year, month: date.month, day: date.day))!
            let weekday = calendar.component(.weekday, from: instant)
            // A tracked Sunday and untracked Saturday deliberately avoid an
            // assumption that Not tracked means weekend.
            let start = weekday == 3 ? 11 : weekday == 5 ? 8 : weekday == 1 ? 10 : 9
            let end = weekday == 3 ? 19 : weekday == 5 ? 16 : weekday == 1 ? 14 : 18
            return SelectedDayPlanWorkday(isEnabled: weekday != 7, startMinute: start * 60, endMinute: end * 60)
        }
    }
}
#endif
