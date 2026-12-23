#if DEBUG
import Foundation

import GentleLoopCore

enum M3TransitionLabGap: String, CaseIterable, Equatable, Sendable {
    case zero
    case short
    case long

    var minutes: Int {
        switch self {
        case .zero: 0
        case .short: 1
        case .long: 10
        }
    }

    var title: String {
        switch self {
        case .zero: "Back-to-back"
        case .short: "1 minute"
        case .long: "10 minutes"
        }
    }
}

enum M3TransitionLabStrategy: String, CaseIterable, Equatable, Sendable {
    case askFirst
    case autoStart
}

struct M3TransitionLabConfiguration: Equatable, Sendable {
    let firstKind: M3PlanKind
    let secondKind: M3PlanKind
    let gap: M3TransitionLabGap
}

enum M3TransitionLabScenario {
    static let date = SelectedDayPlanDate(year: 2026, month: 9, day: 14)
    static let timeZone = TimeZone(secondsFromGMT: 0)!
    static let start = TemporalLabFoundationSample.start
    static let workdayEnd = start.addingTimeInterval(20 * 60)
    static let initialTime = start.addingTimeInterval(-10 * 60)
    static let firstOccurrenceID = identifier(1)
    static let secondOccurrenceID = identifier(2)

    static func admission(
        for configuration: M3TransitionLabConfiguration
    ) -> M3RuntimeScenarioAdmissionProvider {
        { snapshot in try admit(snapshot, configuration: configuration) }
    }

    static func makeSnapshot(
        identity: UUID,
        configuration: M3TransitionLabConfiguration
    ) throws -> M3DataSnapshot {
        let firstStartMinute = 9 * 60
        let firstEndMinute = firstStartMinute + 3
        let secondStartMinute = firstEndMinute + configuration.gap.minutes
        let secondEndMinute = secondStartMinute + 3
        guard secondEndMinute <= 9 * 60 + 20 else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let blocks = [
            SelectedDayPlanBlock(
                id: firstOccurrenceID,
                kind: blockKind(configuration.firstKind),
                startMinute: firstStartMinute,
                endMinute: firstEndMinute,
                note: "A \(configuration.firstKind.rawValue.capitalized)"
            ),
            SelectedDayPlanBlock(
                id: secondOccurrenceID,
                kind: blockKind(configuration.secondKind),
                startMinute: secondStartMinute,
                endMinute: secondEndMinute,
                note: "B \(configuration.secondKind.rawValue.capitalized)"
            ),
        ]
        let plan = SelectedDayPlan(date: date, revision: 1, blocks: blocks)
        try plan.validate()

        let rules = Weekday.allCases.map { weekday in
            WorkdayRule(
                id: identifier(UInt64(100 + weekday.rawValue)),
                revision: 0,
                weekday: weekday,
                enabled: true,
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 9, minute: 20)
            )
        }
        let configuration = GentleLoopConfiguration(
            workdayRules: rules,
            routineCadence: .recommended,
            scheduleRules: [],
            workdayCalendar: WorkdayCalendar(
                anchorTimeZoneIdentifier: timeZone.identifier,
                baselineRules: rules
            )
        )
        try configuration.validate()

        let occurrences = blocks.map { block in
            M3PlannedOccurrence(
                occurrenceID: block.id,
                dateKey: date.storageKey,
                planRevision: plan.revision,
                kind: block.kind == .focus ? .focus : .rest,
                startsAt: instant(minute: block.startMinute),
                endsAt: instant(minute: block.endMinute),
                anchorTimeZoneIdentifier: timeZone.identifier
            )
        }
        return M3DataSnapshot(
            plannedOccurrences: occurrences,
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: try JSONEncoder().encode(configuration),
                session: nil,
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: [],
            planDocuments: [M3PlanDocument(
                dateKey: date.storageKey,
                payload: try JSONEncoder().encode(plan)
            )],
            deviceIdentities: [M3DeviceIdentity(deviceID: identity, createdAt: start)]
        )
    }

    private static func admit(
        _ snapshot: M3DataSnapshot,
        configuration selected: M3TransitionLabConfiguration
    ) throws -> M3RuntimeScenarioAdmission {
        guard snapshot.planDocuments.count == 1,
              snapshot.planDocuments.first?.dateKey == date.storageKey,
              snapshot.plannedOccurrences.count == 2,
              Set(snapshot.plannedOccurrences.map(\.occurrenceID))
                == [firstOccurrenceID, secondOccurrenceID],
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              snapshot.retentionState == nil,
              snapshot.quarantine.isEmpty,
              snapshot.planProposals.isEmpty,
              snapshot.deviceIdentities == [
                  M3DeviceIdentity(deviceID: runtime.deviceID, createdAt: start),
              ] else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let document = snapshot.planDocuments[0]
        let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
        try plan.validate()
        let expected = expectedBlocks(for: selected)
        guard plan.date == date,
              plan.revision == 1,
              plan.blocks == expected else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let decodedConfiguration = try JSONDecoder().decode(
            GentleLoopConfiguration.self,
            from: runtime.configuration
        )
        try decodedConfiguration.validate()
        guard let coverage = try decodedConfiguration.workWindow(
            on: date,
            fallbackTimeZone: timeZone
        ),
        coverage.localDayKey == date.storageKey,
        coverage.startAt == start,
        coverage.endAt == workdayEnd,
        snapshot.plannedOccurrences.allSatisfy({ occurrence in
            guard let block = expected.first(where: { $0.id == occurrence.occurrenceID }) else {
                return false
            }
            return occurrence.dateKey == date.storageKey
                && occurrence.planRevision == 1
                && occurrence.kind == (block.kind == .focus ? .focus : .rest)
                && occurrence.anchorTimeZoneIdentifier == timeZone.identifier
                && occurrence.startsAt == instant(minute: block.startMinute)
                && occurrence.endsAt == instant(minute: block.endMinute)
        }) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        guard snapshot.actualIntervals.allSatisfy({
                  [.focus, .rest, .idle, .away, .unavailable, .unknown].contains($0.kind)
              }),
              snapshot.actionEvents.allSatisfy({ event in
                  event.kind == M3PendingPayload.eventKind
                      || event.kind == M3AskFirstOutcomeEvent.eventKind
                      || event.kind == M3LifecycleBoundaryCheckpoint.eventKind
              }) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        _ = try M3PendingPayload.current(in: snapshot.actionEvents)
        _ = try M3PendingPayload.all(in: snapshot.actionEvents)
        _ = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
        _ = try M3LifecycleBoundaryCheckpoint.latest(in: snapshot.actionEvents)

        return M3RuntimeScenarioAdmission(coverages: [coverage])
    }

    private static func expectedBlocks(
        for configuration: M3TransitionLabConfiguration
    ) -> [SelectedDayPlanBlock] {
        let firstStartMinute = 9 * 60
        let firstEndMinute = firstStartMinute + 3
        let secondStartMinute = firstEndMinute + configuration.gap.minutes
        return [
            SelectedDayPlanBlock(
                id: firstOccurrenceID,
                kind: blockKind(configuration.firstKind),
                startMinute: firstStartMinute,
                endMinute: firstEndMinute,
                note: "A \(configuration.firstKind.rawValue.capitalized)"
            ),
            SelectedDayPlanBlock(
                id: secondOccurrenceID,
                kind: blockKind(configuration.secondKind),
                startMinute: secondStartMinute,
                endMinute: secondStartMinute + 3,
                note: "B \(configuration.secondKind.rawValue.capitalized)"
            ),
        ]
    }

    private static func blockKind(_ kind: M3PlanKind) -> SelectedDayPlanBlockKind {
        kind == .focus ? .focus : .rest
    }

    private static func instant(minute: Int) -> Date {
        start.addingTimeInterval(Double(minute - 9 * 60) * 60)
    }

    private static func identifier(_ suffix: UInt64) -> UUID {
        UUID(uuidString: String(format: "A1000000-0000-0000-0000-%012llX", suffix))!
    }
}
#endif
