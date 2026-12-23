#if DEBUG
import Foundation
import GentleLoopCore

/// Only fixture setup lives here. All visible runtime changes are committed by
/// A08/A11/A16/A17 owners against the private repository afterward.
enum M3TodayCurrentStatusLabScenario {
    static func recoverySeed() throws -> M3DataSnapshot {
        let seed = try A17LifecycleRecoveryLabScenario.makeSeedSnapshot(identity: UUID())
        guard let first = seed.actualIntervals.first, let workday = first.workdaySnapshot else {
            throw M3TodayTimelineError.missingWorkday
        }
        // The existing A17 seed starts at 09:15. This explicitly synthetic
        // baseline fills 09:00–09:15 for T1's full-day evidence validation;
        // it is not a claimed observed Idle period or a recovery result.
        let baseline = M3ActualInterval(executionID: UUID(), kind: .idle,
            startedAt: workday.startsAt, endedAt: first.startedAt,
            plannedOccurrenceID: nil, reasonCode: "a20.lab.synthetic.baseline",
            workdaySnapshot: workday)
        return .init(plannedOccurrences: seed.plannedOccurrences,
            actualIntervals: [baseline] + seed.actualIntervals, runtime: seed.runtime,
            quarantine: seed.quarantine, planDocuments: seed.planDocuments,
            reminderDocuments: seed.reminderDocuments, actionReceipts: seed.actionReceipts,
            lifecycleIntervals: seed.lifecycleIntervals, actionEvents: seed.actionEvents,
            deviceIdentities: seed.deviceIdentities, retentionState: seed.retentionState,
            planProposals: seed.planProposals)
    }

    static func syntheticOpen(_ kind: M3ActualKind) throws -> M3DataSnapshot {
        let seed = try M3AskFirstLabScenario.make(identity: UUID())
        let day = try day(in: seed)
        guard let runtime = seed.runtime, let workday = day.workday,
              [.unknown, .unavailable].contains(kind) else {
            throw M3TodayTimelineError.invalidSnapshot
        }
        let current = M3ActualInterval(executionID: UUID(), kind: kind,
            startedAt: workday.startsAt, endedAt: nil, plannedOccurrenceID: nil,
            reasonCode: "a20.lab.synthetic." + kind.rawValue, workdaySnapshot: workday)
        return .init(plannedOccurrences: seed.plannedOccurrences, actualIntervals: [current],
            runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration,
                session: nil, onboarding: nil, activeExecutionID: current.executionID),
            quarantine: [], planDocuments: seed.planDocuments, deviceIdentities: seed.deviceIdentities)
    }

    static func day(in snapshot: M3DataSnapshot) throws -> M3TodayTimelineDay {
        if let workday = snapshot.actualIntervals.first?.workdaySnapshot {
            return try .init(dateKey: workday.localDayKey,
                timeZoneIdentifier: workday.timeZoneIdentifier, workday: workday)
        }
        guard let runtime = snapshot.runtime,
              let occurrence = snapshot.plannedOccurrences.first,
              let date = SelectedDayPlanDate(iso8601Date: occurrence.dateKey),
              let zone = TimeZone(identifier: occurrence.anchorTimeZoneIdentifier) else {
            throw M3TodayTimelineError.missingWorkday
        }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self,
                                                     from: runtime.configuration)
        guard let window = try configuration.workWindow(on: date, fallbackTimeZone: zone) else {
            throw M3TodayTimelineError.missingWorkday
        }
        let workday = M3WorkdaySnapshot(ruleID: window.ruleID, ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey, startsAt: window.startAt, endsAt: window.endAt,
            timeZoneIdentifier: window.timeZoneIdentifier)
        return try .init(dateKey: workday.localDayKey, timeZoneIdentifier: workday.timeZoneIdentifier,
                         workday: workday)
    }
}
#endif
