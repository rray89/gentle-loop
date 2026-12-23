import Foundation
#if A22_RECOVERY_READER_PROBE
import GentleLoopMacUI
#else
import Testing
@testable import GentleLoopMacUI
#endif

/// Authored persisted wire bytes, independent of Debug-only A17 fixture types.
/// The same cases also run against the exact reader sources with/without DEBUG.
private struct GoalsRecoveryWireCase {
    let name: String
    let accepts: Bool
    let snapshot: M3DataSnapshot
    let day: M3TodayTimelineDay
    let observedAt: Date

    func verify() throws {
        do {
            let result = try M3TodayGoalsProjector.project(snapshot: snapshot, day: day, observedAt: observedAt)
            guard accepts, result.actualFocusSeconds == 0, result.restCreditSeconds == 0,
                  result.summaryReasons.count == 1,
                  Set(result.summaryReasons[0].evidenceIDs)
                    == Set([snapshot.actionEvents[0].eventID, snapshot.lifecycleIntervals[0].intervalID]) else {
                throw WireFailure.unexpectedResult(name)
            }
        } catch M3TodayGoalsError.invalidEvidence where !accepts {
            return
        }
    }

    static func all() throws -> [Self] {
        let supported = [
            ("unknown", "processReopenedWithoutCleanMarker"), ("unknown", "missingMarker"),
            ("unknown", "malformedMarker"), ("unavailable", "cleanExit"),
            ("unavailable", "logout"), ("unavailable", "knownShutdown")
        ]
        var cases = try supported.map { classification, reason in
            try make("accepted.\(reason)", classification: classification, reason: reason)
        }
        let unsupported = ["incoherentMarker", "missingCheckpoint", "invalidCheckpoint", "checkpointAfterNow",
            "checkpointNotBeforeNow", "checkpointDoesNotBoundCleanBoundary", "invalidCleanBoundary", "invalidCurrentTime"]
        cases += try unsupported.map { try make("rejected.\($0)", reason: $0, accepts: false) }
        cases.append(try make("rejected.classificationMismatch", reason: "cleanExit", accepts: false))
        cases.append(try make("rejected.checkpointVersion", accepts: false) { $0["version"] = 2 })
        cases.append(try make("rejected.checkpointRevision", accepts: false) { $0["storeRevision"] = -1 })
        cases.append(try make("rejected.missingSessionIdentity", accepts: false) { $0.removeValue(forKey: "sessionID") })
        cases.append(try make("rejected.unpairedOpenIdentity", accepts: false) { $0["openExecutionID"] = id(6).uuidString })
        cases.append(try make("rejected.historicalIdentityList", accepts: false) { $0["workdaySnapshotIDs"] = [] })
        cases.append(try make("rejected.missingOwnedWorkday", accepts: false) {
            $0["historicalDays"] = []; $0["workdaySnapshotIDs"] = []
        })
        cases.append(try make("rejected.duplicateHistoricalIdentity", accepts: false) {
            let days = $0["historicalDays"] as! [[String: Any]]
            $0["historicalDays"] = days + days
            $0["workdaySnapshotIDs"] = [id(2).uuidString, id(2).uuidString]
        })
        for (name, field, value) in [
            ("negativeHistoricalPlanRevision", "planRevision", -1 as Any),
            ("historicalPlanZoneMismatch", "anchorTimeZoneIdentifier", "America/Vancouver" as Any),
            ("historicalPlanDateMismatch", "dateKey", "2026-10-03" as Any)
        ] {
            cases.append(try make("rejected.\(name)", accepts: false) { checkpoint in
                var days = checkpoint["historicalDays"] as! [[String: Any]]
                var plans = days[0]["plannedOccurrences"] as! [[String: Any]]
                plans[0][field] = value
                days[0]["plannedOccurrences"] = plans
                checkpoint["historicalDays"] = days
            })
        }
        cases.append(try make("rejected.overlappingHistoricalPlans", accepts: false) {
            var days = $0["historicalDays"] as! [[String: Any]]
            let plans = days[0]["plannedOccurrences"] as! [[String: Any]]
            days[0]["plannedOccurrences"] = plans + plans
            $0["historicalDays"] = days
        })
        cases.append(try make("rejected.overlappingHistoricalWorkdays", accepts: false) {
            let days = $0["historicalDays"] as! [[String: Any]]
            var second = days[0]; second["id"] = id(7).uuidString
            $0["historicalDays"] = days + [second]
            $0["workdaySnapshotIDs"] = [id(2).uuidString, id(7).uuidString]
        })
        cases.append(try make("rejected.duplicateLifecycle", accepts: false, duplicateLifecycle: true))
        return cases
    }

    private static func id(_ suffix: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", suffix))!
    }

    private static func make(_ name: String, classification: String = "unknown", reason: String = "missingMarker",
        accepts: Bool = true, duplicateLifecycle: Bool = false,
        mutateCheckpoint: (inout [String: Any]) -> Void = { _ in }) throws -> Self {
        let civil = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "GMT", workday: nil)
        let start = civil.start.addingTimeInterval(9 * 3600), end = start.addingTimeInterval(10)
        let workday = M3WorkdaySnapshot(ruleID: id(1), ruleRevision: 1, localDayKey: "2026-10-02",
            startsAt: start, endsAt: start.addingTimeInterval(9 * 3600), timeZoneIdentifier: "GMT")
        let plan = M3PlannedOccurrence(occurrenceID: id(8), dateKey: workday.localDayKey, planRevision: 1,
            kind: .rest, startsAt: start, endsAt: end, anchorTimeZoneIdentifier: "GMT")
        let workdayWire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(workday))
        let planWire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan))
        var checkpoint: [String: Any] = [
            "version": 1, "id": id(3).uuidString, "sessionID": id(9).uuidString, "storeRevision": 0,
            "at": start.timeIntervalSinceReferenceDate, "workdaySnapshotIDs": [id(2).uuidString],
            "historicalDays": [["id": id(2).uuidString, "workday": workdayWire, "plannedOccurrences": [planWire]]]
        ]
        mutateCheckpoint(&checkpoint)
        let evidence = try JSONSerialization.data(withJSONObject: [
            "version": 1, "checkpointID": id(3).uuidString,
            "classification": [classification: [:] as [String: Any]], "reason": [reason: [:] as [String: Any]]
        ], options: [.sortedKeys])
        let kind: M3ActualKind = classification == "unknown" ? .unknown : .unavailable
        let reasonCode = "a17.lifecycle.\(classification)"
        let actual = M3ActualInterval(executionID: id(4), kind: kind, startedAt: start, endedAt: end,
            plannedOccurrenceID: nil, reasonCode: reasonCode, evidencePayload: evidence, workdaySnapshot: workday)
        let lifecycle = M3LifecycleInterval(intervalID: id(5), kind: kind == .unknown ? .unknown : .unavailable,
            startedAt: start, endedAt: end, reasonCode: reasonCode, evidencePayload: evidence)
        let event = M3ActionEvent(eventID: id(3), idempotencyKey: id(3), occurredAt: start,
            kind: "a17.lifecycle.checkpoint.v1", payload: try JSONSerialization.data(withJSONObject: checkpoint, options: [.sortedKeys]))
        return .init(name: name, accepts: accepts, snapshot: .init(plannedOccurrences: [], actualIntervals: [actual],
            runtime: nil, quarantine: [], lifecycleIntervals: duplicateLifecycle ? [lifecycle, lifecycle] : [lifecycle],
            actionEvents: [event]), day: try .init(dateKey: workday.localDayKey, timeZoneIdentifier: "GMT", workday: workday),
            observedAt: end)
    }
}

private enum WireFailure: Error { case unexpectedResult(String) }

#if A22_RECOVERY_READER_PROBE
@main private enum GoalsRecoveryReaderProbe {
    static func main() throws {
        for fixture in try GoalsRecoveryWireCase.all() {
            try fixture.verify()
            print("\(fixture.name): \(fixture.accepts ? "ACCEPTED" : "REJECTED")")
        }
    }
}
#else
@Suite("M3-A22 recovery persisted-wire reader")
struct M3TodayGoalsRecoveryWireTests {
    @Test("Supported causes and strict checkpoint/lifecycle constraints use the same persisted wire contract")
    func recoveryWireMatrix() throws {
        for fixture in try GoalsRecoveryWireCase.all() {
            try fixture.verify()
        }
    }
}
#endif
