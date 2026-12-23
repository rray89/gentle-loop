#if DEBUG
import Foundation
import GentleLoopCore

enum TemporalLabScheduleInspectorSample {
    static let now = ISO8601DateFormatter().date(from: "2026-09-16T10:10:00Z")!
    static let zone = TimeZone(secondsFromGMT: 0)!
    static let date = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
    static let boundID = UUID(uuidString: "A0600000-0000-0000-0000-000000000099")!

    static func make(identity: UUID, persistedCalendar: Bool = false) throws -> M3DataSnapshot {
        var plans: [SelectedDayPlan] = []
        for day in [14, 16, 17, 18] {
            let key = SelectedDayPlanDate(year: 2026, month: 9, day: day)
            let entries: [(Int, Int, SelectedDayPlanBlockKind, String)] = day == 16 ? [
                (540, 570, .focus, "Started · read only"),
                (630, 660, .focus, "Design review"),
                (660, 675, .rest, "Walk outside"),
                (678, 697, .focus, "Three-minute gap before"),
                (699, 720, .rest, "Two-minute gap before"),
            ] : [(570, 600, .focus, "Focused work")]
            var blocks = entries.map { SelectedDayPlanBlock(id: UUID(), kind: $0.2, startMinute: $0.0, endMinute: $0.1, note: $0.3) }
            if day == 16 { blocks.append(SelectedDayPlanBlock(id: boundID, kind: .focus, startMinute: 780, endMinute: 810, note: "Previously bound · read only")) }
            plans.append(SelectedDayPlan(date: key, revision: 1, blocks: blocks))
        }
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: $0 != .saturday,
                        localStartTime: .init(hour: 9, minute: 0),
                        localEndTime: .init(hour: $0 == .friday ? 0 : 18, minute: 0))
        }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
            scheduleRules: [], workdayCalendar: persistedCalendar ? .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules) : nil)
        return M3DataSnapshot(
            plannedOccurrences: try plans.flatMap { plan in
                try plan.blocks.map { block in
                    M3PlannedOccurrence(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: plan.revision,
                                        kind: block.kind == .focus ? .focus : .rest,
                                        startsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: zone),
                                        endsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: zone),
                                        anchorTimeZoneIdentifier: zone.identifier)
                }
            },
            actualIntervals: [M3ActualInterval(executionID: UUID(), kind: .focus,
                                               startedAt: now.addingTimeInterval(-1_500), endedAt: now.addingTimeInterval(-1_200),
                                               plannedOccurrenceID: boundID, reasonCode: "lab.schedule.bound")],
            runtime: M3RuntimeState(deviceID: identity, configuration: try JSONEncoder().encode(configuration), session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: [],
            planDocuments: try plans.map { M3PlanDocument(dateKey: $0.date.storageKey, payload: try JSONEncoder().encode($0)) },
            deviceIdentities: [M3DeviceIdentity(deviceID: identity, createdAt: now)]
        )
    }

    struct Workdays: SelectedDayPlanWorkdayProviding {
        func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
            let instant = try SelectedDayPlanTime.instant(on: date, minute: 720, in: zone)
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            let weekday = calendar.component(.weekday, from: instant)
            return SelectedDayPlanWorkday(isEnabled: weekday != 7, startMinute: 540, endMinute: weekday == 6 ? 1_440 : 1_080)
        }
    }
}
#endif
