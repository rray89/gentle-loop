#if DEBUG
import Foundation
import GentleLoopCore

enum TemporalLabFoundationSample {
    // Monday, 14 September 2026, 09:00 UTC. Fixed independently of the Mac zone.
    static let start = Date(timeIntervalSince1970: 1_789_376_400)

    static func make(identity: UUID) throws -> M3DataSnapshot {
        let configuration = GentleLoopConfiguration(
            workdayRules: Weekday.allCases.map {
                WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                            localStartTime: LocalTime(hour: 9, minute: 0),
                            localEndTime: LocalTime(hour: 17, minute: 0))
            },
            routineCadence: .recommended, scheduleRules: []
        )
        let blocks = [
            SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 540,
                                 endMinute: 570, note: "Foundation Focus"),
            SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 570,
                                 endMinute: 575, note: "Foundation Rest"),
        ]
        let plan = SelectedDayPlan(date: .init(year: 2026, month: 9, day: 14),
                                   revision: 1, blocks: blocks)
        let actualID = UUID()
        return M3DataSnapshot(
            plannedOccurrences: blocks.map {
                M3PlannedOccurrence(
                    occurrenceID: $0.id, dateKey: "2026-09-14", planRevision: 1,
                    kind: $0.kind == .focus ? .focus : .rest,
                    startsAt: start.addingTimeInterval(Double($0.startMinute - 540) * 60),
                    endsAt: start.addingTimeInterval(Double($0.endMinute - 540) * 60),
                    anchorTimeZoneIdentifier: "GMT"
                )
            },
            actualIntervals: [M3ActualInterval(
                executionID: actualID, kind: .focus, startedAt: start, endedAt: nil,
                plannedOccurrenceID: blocks[0].id, reasonCode: "lab.foundation.sample"
            )],
            runtime: M3RuntimeState(
                deviceID: identity, configuration: try JSONEncoder().encode(configuration),
                session: nil, onboarding: nil, activeExecutionID: actualID
            ),
            quarantine: [],
            planDocuments: [M3PlanDocument(dateKey: "2026-09-14", payload: try JSONEncoder().encode(plan))],
            deviceIdentities: [M3DeviceIdentity(deviceID: identity, createdAt: start)]
        )
    }
}
#endif
