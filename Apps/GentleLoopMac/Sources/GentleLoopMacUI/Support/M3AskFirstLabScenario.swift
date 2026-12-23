#if DEBUG
import Foundation

import GentleLoopCore

enum M3AskFirstLabScenario {
    static let date = SelectedDayPlanDate(year: 2026, month: 9, day: 14)
    static let timeZone = TimeZone(secondsFromGMT: 0)!
    static let start = instant(hour: 9, minute: 0)
    static let workdayEnd = instant(hour: 12, minute: 30)

    static let focusA = id(1)
    static let restB = id(2)
    static let restC = id(3)
    static let focusD = id(4)
    static let focusE = id(5)
    static let restF = id(6)
    static let focusG = id(7)
    static let restH = id(8)
    static let focusI = id(9)
    static let restJ = id(10)
    static let focusK = id(11)
    static let restL = id(12)

    private static let occurrenceIDs: Set<UUID> = [
        focusA, restB, restC, focusD, focusE, restF,
        focusG, restH, focusI, restJ, focusK, restL
    ]

    static func owns(_ snapshot: M3DataSnapshot) -> Bool {
        snapshot.plannedOccurrences.count == occurrenceIDs.count
            && Set(snapshot.plannedOccurrences.map(\.occurrenceID)) == occurrenceIDs
    }

    static func admit(snapshot: M3DataSnapshot) throws -> M3RuntimeScenarioAdmission {
        guard owns(snapshot), snapshot.plannedOccurrences.count == 12,
              snapshot.planDocuments.count == 1,
              snapshot.planDocuments.first?.dateKey == date.storageKey,
              let runtime = snapshot.runtime,
              runtime.session == nil, runtime.onboarding == nil,
              snapshot.retentionState == nil, snapshot.quarantine.isEmpty,
              snapshot.planProposals.isEmpty,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let configuration: GentleLoopConfiguration
        let plan: SelectedDayPlan
        do {
            configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            try configuration.validate()
            guard let document = snapshot.planDocuments.first else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            try plan.validate()
        } catch {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        guard plan.date.storageKey == date.storageKey,
              Set(plan.blocks.map(\.id)) == occurrenceIDs,
              Set(snapshot.plannedOccurrences.map(\.occurrenceID)) == occurrenceIDs,
              Set(snapshot.plannedOccurrences.map(\.dateKey)) == [date.storageKey],
              snapshot.plannedOccurrences.allSatisfy({
                  $0.anchorTimeZoneIdentifier == timeZone.identifier
                      && $0.startsAt >= start && $0.endsAt <= workdayEnd
              }),
              let coverage = try configuration.workWindow(on: date, fallbackTimeZone: timeZone),
              coverage.localDayKey == date.storageKey else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let pending = try M3PendingPayload.current(in: snapshot.actionEvents)
        _ = try M3PendingPayload.all(in: snapshot.actionEvents)
        _ = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)
        let checkpoint = try M3LifecycleBoundaryCheckpoint.latest(in: snapshot.actionEvents)?.1
        let openLifecycle = snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil })
        guard snapshot.actionEvents.allSatisfy({
                  $0.kind == M3PendingPayload.eventKind
                      || $0.kind == M3AskFirstOutcomeEvent.eventKind
                      || $0.kind == M3LifecycleBoundaryCheckpoint.eventKind
              }),
              pending == nil || pending?.status == .awaitingDecision
                  || pending?.status == .interruptedByAway || pending?.status == .closed,
              snapshot.lifecycleIntervals.allSatisfy({ $0.kind == .away }),
              snapshot.actualIntervals.allSatisfy({
                  $0.kind == .focus || $0.kind == .rest || $0.kind == .idle
                      || $0.kind == .away || $0.kind == .unavailable || $0.kind == .unknown
              }),
              openLifecycle == nil,
              (checkpoint == nil && snapshot.lifecycleIntervals.isEmpty)
                  || (checkpoint?.lifecycleIntervalID == nil && checkpoint?.activeReasons.isEmpty == true) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        for interval in snapshot.lifecycleIntervals {
            guard let payload = interval.evidencePayload,
                  let evidence = try? JSONDecoder().decode(M3AwayLifecycleEvidence.self, from: payload),
                  evidence.version == M3AwayLifecycleEvidence.currentVersion,
                  evidence.lastEvent == evidence.history.last,
                  evidence.activeReasons.isEmpty == (interval.endedAt != nil) else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
        }
        return M3RuntimeScenarioAdmission(coverages: [coverage])
    }

    static func make(identity: UUID) throws -> M3DataSnapshot {
        let blocks = [
            block(focusA, .focus, 540, 560, "Focus A"),
            block(restB, .rest, 560, 570, "Rest B"),
            block(restC, .rest, 570, 580, "Rest C"),
            block(focusD, .focus, 590, 600, "Focus D"),
            block(focusE, .focus, 600, 615, "Focus E"),
            block(restF, .rest, 615, 630, "Rest F"),
            block(focusG, .focus, 640, 655, "Focus G"),
            block(restH, .rest, 655, 670, "Rest H"),
            block(focusI, .focus, 685, 700, "Focus I"),
            block(restJ, .rest, 700, 710, "Rest J"),
            block(focusK, .focus, 710, 725, "Focus K"),
            block(restL, .rest, 725, 750, "Rest L"),
        ]
        let plan = SelectedDayPlan(date: date, revision: 1, blocks: blocks)
        let workdayRules = Weekday.allCases.map {
            WorkdayRule(
                id: id(UInt64($0.rawValue + 20)), revision: 0, weekday: $0,
                enabled: true, localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 12, minute: 30)
            )
        }
        let configuration = GentleLoopConfiguration(
            workdayRules: workdayRules,
            routineCadence: .recommended,
            scheduleRules: [],
            workdayCalendar: WorkdayCalendar(
                anchorTimeZoneIdentifier: timeZone.identifier,
                baselineRules: workdayRules
            )
        )
        let occurrences = blocks.map { item in
            M3PlannedOccurrence(
                occurrenceID: item.id,
                dateKey: date.storageKey,
                planRevision: plan.revision,
                kind: item.kind == .focus ? .focus : .rest,
                startsAt: start.addingTimeInterval(Double(item.startMinute - 540) * 60),
                endsAt: start.addingTimeInterval(Double(item.endMinute - 540) * 60),
                anchorTimeZoneIdentifier: timeZone.identifier
            )
        }
        return M3DataSnapshot(
            plannedOccurrences: occurrences,
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: try JSONEncoder().encode(configuration),
                session: nil, onboarding: nil, activeExecutionID: nil
            ),
            quarantine: [],
            planDocuments: [M3PlanDocument(
                dateKey: date.storageKey,
                payload: try JSONEncoder().encode(plan)
            )],
            deviceIdentities: [M3DeviceIdentity(deviceID: identity, createdAt: start)]
        )
    }

    private static func block(
        _ id: UUID, _ kind: SelectedDayPlanBlockKind,
        _ startMinute: Int, _ endMinute: Int, _ note: String
    ) -> SelectedDayPlanBlock {
        SelectedDayPlanBlock(id: id, kind: kind, startMinute: startMinute,
                             endMinute: endMinute, note: note)
    }

    private static func id(_ value: UInt64) -> UUID {
        let raw = String(format: "A0800000-0000-0000-0000-%012llX", value)
        return UUID(uuidString: raw)!
    }

    private static func instant(hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(
            year: date.year, month: date.month, day: date.day,
            hour: hour, minute: minute
        ))!
    }
}
#endif
