#if DEBUG
import Foundation

import GentleLoopCore

enum M3AutoStartLabScenario {
    static let dateKey = "2026-09-14"
    static let firstOccurrenceID = UUID(uuidString: "A0900000-0000-0000-0000-000000000001")!
    static let secondOccurrenceID = UUID(uuidString: "A0900000-0000-0000-0000-000000000002")!
    static let initialTime = TemporalLabFoundationSample.start.addingTimeInterval(-5)

    static func makeSnapshot(identity: UUID, gapMinutes: Int = 1) throws -> M3DataSnapshot {
        guard (0...60).contains(gapMinutes) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let base = try M3RuntimeActionService.makeFreshLabSnapshot(identity: identity)
        let day = SelectedDayPlanDate(year: 2026, month: 9, day: 14)
        let firstBlock = SelectedDayPlanBlock(
            id: firstOccurrenceID, kind: .focus,
            startMinute: 540, endMinute: 543, note: "First Focus"
        )
        let secondStartMinute = 543 + gapMinutes
        let secondBlock = SelectedDayPlanBlock(
            id: secondOccurrenceID, kind: .focus,
            startMinute: secondStartMinute, endMinute: secondStartMinute + 3,
            note: "Next Focus"
        )
        let plan = SelectedDayPlan(date: day, revision: 1, blocks: [firstBlock, secondBlock])
        let occurrences = [firstBlock, secondBlock].map { block in
            M3PlannedOccurrence(
                occurrenceID: block.id, dateKey: dateKey, planRevision: plan.revision,
                kind: .focus,
                startsAt: TemporalLabFoundationSample.start.addingTimeInterval(
                    Double(block.startMinute - 540) * 60
                ),
                endsAt: TemporalLabFoundationSample.start.addingTimeInterval(
                    Double(block.endMinute - 540) * 60
                ),
                anchorTimeZoneIdentifier: "GMT"
            )
        }

        return M3DataSnapshot(
            plannedOccurrences: occurrences,
            actualIntervals: [],
            runtime: base.runtime,
            quarantine: [],
            planDocuments: [M3PlanDocument(
                dateKey: dateKey,
                payload: try JSONEncoder().encode(plan)
            )],
            deviceIdentities: base.deviceIdentities
        )
    }

    static let admission: M3RuntimeScenarioAdmissionProvider = { snapshot in
        try admit(snapshot)
    }

    private static func admit(_ snapshot: M3DataSnapshot) throws -> M3RuntimeScenarioAdmission {
        guard snapshot.planDocuments.count == 1,
              snapshot.planDocuments.first?.dateKey == dateKey,
              Set(snapshot.plannedOccurrences.map(\.occurrenceID))
                == [firstOccurrenceID, secondOccurrenceID],
              snapshot.plannedOccurrences.count == 2,
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              snapshot.retentionState == nil,
              snapshot.quarantine.isEmpty,
              snapshot.planProposals.isEmpty,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID })
        else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let document = snapshot.planDocuments[0]
        let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
        try plan.validate()
        guard plan.date.storageKey == dateKey,
              plan.revision == 1,
              plan.blocks.count == 2,
              Set(plan.blocks.map(\.id)) == [firstOccurrenceID, secondOccurrenceID]
        else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let configuration = try JSONDecoder().decode(
            GentleLoopConfiguration.self,
            from: runtime.configuration
        )
        try configuration.validate()
        guard let zone = TimeZone(identifier: "GMT"),
              let workday = try configuration.workWindow(on: plan.date, fallbackTimeZone: zone),
              workday.localDayKey == dateKey,
              snapshot.plannedOccurrences.allSatisfy({ occurrence in
                  guard let block = plan.blocks.first(where: { $0.id == occurrence.occurrenceID }) else {
                      return false
                  }
                  return occurrence.dateKey == dateKey
                      && occurrence.planRevision == plan.revision
                      && occurrence.kind == .focus
                      && occurrence.anchorTimeZoneIdentifier == "GMT"
                      && occurrence.startsAt == TemporalLabFoundationSample.start.addingTimeInterval(
                          Double(block.startMinute - 540) * 60
                      )
                      && occurrence.endsAt == TemporalLabFoundationSample.start.addingTimeInterval(
                          Double(block.endMinute - 540) * 60
                      )
              })
        else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        return M3RuntimeScenarioAdmission(coverages: [workday])
    }
}
#endif
