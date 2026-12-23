#if DEBUG
import Foundation

import GentleLoopCore

enum M3ProtectedRestLabOrigin: String, CaseIterable, Sendable {
    case focus
    case idle
}

enum M3ProtectedRestLabResolution: String, CaseIterable, Sendable {
    case nextFocus
    case trackingEnd
}

enum M3ProtectedRestLabScenario {
    static let dateKey = "2026-09-14"
    static let protectedOccurrenceID = UUID(uuidString: "A1500000-0000-0000-0000-000000000001")!
    static let originFocusID = UUID(uuidString: "A1500000-0000-0000-0000-000000000002")!
    static let nextFocusID = UUID(uuidString: "A1500000-0000-0000-0000-000000000003")!
    static let adjacentRestID = UUID(uuidString: "A1500000-0000-0000-0000-000000000004")!
    static let protectedBundleIdentifier = "com.example.protected-app"
    static let gentleLoopBundleIdentifier = "com.example.gentle-loop"
    static let otherBundleIdentifier = "com.example.other-app"
    static let start = TemporalLabFoundationSample.start.addingTimeInterval(60 * 60)

    static let admission: M3RuntimeScenarioAdmissionProvider = { snapshot in
        try admit(snapshot)
    }

    static func makeSnapshot(
        identity: UUID,
        origin: M3ProtectedRestLabOrigin,
        resolution: M3ProtectedRestLabResolution,
        includeAdjacentRest: Bool = false
    ) throws -> M3DataSnapshot {
        let base = try M3RuntimeActionService.makeFreshLabSnapshot(identity: identity)
        guard let baseRuntime = base.runtime else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        var configuration = try JSONDecoder().decode(
            GentleLoopConfiguration.self,
            from: baseRuntime.configuration
        )
        if resolution == .trackingEnd {
            configuration.workdayRules = configuration.workdayRules.map { rule in
                WorkdayRule(
                    id: rule.id,
                    revision: rule.revision,
                    weekday: rule.weekday,
                    enabled: rule.enabled,
                    localStartTime: rule.localStartTime,
                    localEndTime: LocalTime(hour: 10, minute: 30)
                )
            }
            configuration.workdayCalendar = nil
        }
        try configuration.validate()
        guard let day = SelectedDayPlanDate(iso8601Date: dateKey),
              let zone = TimeZone(identifier: "GMT"),
              let window = try configuration.workWindow(on: day, fallbackTimeZone: zone) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let workday = M3WorkdaySnapshot(
            ruleID: window.ruleID,
            ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey,
            startsAt: window.startAt,
            endsAt: window.endAt,
            timeZoneIdentifier: window.timeZoneIdentifier
        )
        let blocks: [SelectedDayPlanBlock] = [
            SelectedDayPlanBlock(
                id: originFocusID, kind: .focus,
                startMinute: 585, endMinute: 600,
                note: "Origin Focus"
            ),
            SelectedDayPlanBlock(
                id: protectedOccurrenceID, kind: .rest,
                startMinute: 600, endMinute: 630,
                note: "Protected Rest"
            ),
        ] + (includeAdjacentRest
            ? [
                SelectedDayPlanBlock(
                    id: adjacentRestID, kind: .rest,
                    startMinute: 630, endMinute: 635,
                    note: "Adjacent Rest · unsupported"
                ),
                SelectedDayPlanBlock(
                    id: nextFocusID, kind: .focus,
                    startMinute: 640, endMinute: 665,
                    note: "Next Focus"
                ),
            ]
            : resolution == .nextFocus
                ? [SelectedDayPlanBlock(
                    id: nextFocusID, kind: .focus,
                    startMinute: 635, endMinute: 665,
                    note: "Next Focus"
                )]
                : [])
        let plan = SelectedDayPlan(date: day, revision: 1, blocks: blocks)
        try plan.validate()
        let occurrences = blocks.map { block in
            M3PlannedOccurrence(
                occurrenceID: block.id,
                dateKey: dateKey,
                planRevision: plan.revision,
                kind: block.kind == .focus ? .focus : .rest,
                startsAt: window.startAt.addingTimeInterval(Double(block.startMinute - 540) * 60),
                endsAt: window.startAt.addingTimeInterval(Double(block.endMinute - 540) * 60),
                anchorTimeZoneIdentifier: window.timeZoneIdentifier
            )
        }
        let originExecutionID = UUID()
        let originStartedAt = origin == .focus ? window.startAt.addingTimeInterval(45 * 60) : window.startAt
        let actual = M3ActualInterval(
            executionID: originExecutionID,
            kind: origin == .focus ? .focus : .idle,
            startedAt: originStartedAt,
            endedAt: nil,
            plannedOccurrenceID: origin == .focus ? originFocusID : nil,
            reasonCode: origin == .focus ? "m3.a15.lab.originFocus" : "m3.a15.lab.originIdle",
            workdaySnapshot: workday
        )
        let snapshot = M3DataSnapshot(
            plannedOccurrences: occurrences,
            actualIntervals: [actual],
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: try encoder.encode(configuration),
                session: nil,
                onboarding: nil,
                activeExecutionID: originExecutionID
            ),
            quarantine: [],
            planDocuments: [M3PlanDocument(dateKey: dateKey, payload: try encoder.encode(plan))],
            deviceIdentities: base.deviceIdentities
        )
        _ = try admit(snapshot)
        return snapshot
    }

    static func admit(_ snapshot: M3DataSnapshot) throws -> M3RuntimeScenarioAdmission {
        guard snapshot.planDocuments.count == 1,
              snapshot.planDocuments.first?.dateKey == dateKey,
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              snapshot.retentionState == nil,
              snapshot.quarantine.isEmpty,
              snapshot.planProposals.isEmpty,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }),
              snapshot.lifecycleIntervals.allSatisfy({ $0.kind == .away }),
              snapshot.actualIntervals.allSatisfy({
                  $0.kind == .focus || $0.kind == .rest || $0.kind == .idle
                      || $0.kind == .away || $0.kind == .unavailable || $0.kind == .unknown
              }),
              Set(snapshot.plannedOccurrences.map(\.occurrenceID)).count == snapshot.plannedOccurrences.count,
              let document = snapshot.planDocuments.first,
              let date = SelectedDayPlanDate(iso8601Date: document.dateKey) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        let configuration: GentleLoopConfiguration
        let plan: SelectedDayPlan
        do {
            configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            try configuration.validate()
            plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            try plan.validate()
        } catch {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        guard plan.date.storageKey == dateKey,
              plan.revision == 1,
              Set(plan.blocks.map(\.id)) == Set(snapshot.plannedOccurrences.map(\.occurrenceID)),
              plan.blocks.count == snapshot.plannedOccurrences.count,
              let zoneID = configuration.workdayCalendar?.anchorTimeZoneIdentifier
                  ?? snapshot.plannedOccurrences.first?.anchorTimeZoneIdentifier,
              let zone = TimeZone(identifier: zoneID),
              let window = try configuration.workWindow(on: date, fallbackTimeZone: zone),
              window.localDayKey == dateKey,
              let rest = snapshot.plannedOccurrences.first(where: {
                  $0.occurrenceID == protectedOccurrenceID
              }),
              rest.kind == .rest,
              !snapshot.plannedOccurrences.contains(where: {
                  $0.kind == .rest && $0.occurrenceID != rest.occurrenceID
                      && $0.startsAt == rest.endsAt
              }) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        for occurrence in snapshot.plannedOccurrences {
            guard occurrence.dateKey == dateKey,
                  occurrence.anchorTimeZoneIdentifier == zoneID,
                  occurrence.planRevision == plan.revision,
                  occurrence.startsAt >= window.startAt,
                  occurrence.endsAt <= window.endAt,
                  plan.blocks.contains(where: {
                      $0.id == occurrence.occurrenceID
                          && $0.kind == (occurrence.kind == .focus ? .focus : .rest)
                  }) else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
        }
        let openActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        guard snapshot.actualIntervals.filter({ $0.endedAt == nil }).count <= 1,
              openActual?.executionID == runtime.activeExecutionID,
              openActual?.kind != .away,
              openActual?.kind != .unavailable,
              openActual?.kind != .unknown else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        return M3RuntimeScenarioAdmission(coverages: [window])
    }

    private static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
}
#endif
