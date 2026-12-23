#if DEBUG
import Foundation
import SQLite3
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B02 canonical durable batch replay") @MainActor
struct M3DayBoundaryReplayTests {
    @Test("replay rejects changed complete command without changing the snapshot", arguments:
        ["subset", "reordered", "revision", "configuration", "predecessor", "pending", "workday",
         "policy", "reading", "continuous", "topology", "retryDelay", "identities"])
    func changedWrapper(variant: String) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .askFirst)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let original = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .askFirst))
        let committed = try service.apply(original)
        let snapshot = try f.repository.loadSnapshot()
        let changed = variantCommand(original, variant: variant)
        #expect(throws: M3DataRepositoryError.self) { try service.apply(changed) }
        #expect(try f.repository.loadSnapshot() == snapshot)
        #expect(try service.apply(original) == committed)
        try f.reopen()
        #expect(try M3DayBoundaryService(repository: f.repository).apply(original) == committed)
        #expect(try f.repository.loadSnapshot() == snapshot)
    }

    @Test("separate complete child commits cannot mint atomic batch provenance", arguments:
        [SelectedDayPlanStartPolicy.askFirst, .automatic])
    func separateChildren(policy: SelectedDayPlanStartPolicy) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: policy)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: policy))
        for step in command.steps {
            switch step {
            case let .actual(child): _ = try f.repository.transitionActual(child)
            case let .ask(child): _ = try f.repository.applyAskFirstTransition(command: child)
            }
        }
        let snapshot = try f.repository.loadSnapshot()
        #expect(snapshot.runtime?.sessionRevision == command.expectedSessionRevision + command.steps.count)
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try service.apply(command) }
        #expect(try f.repository.loadSnapshot() == snapshot)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == snapshot)
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) {
            try M3DayBoundaryService(repository: f.repository).apply(command)
        }
    }

    @Test("lost ACK and later runtime progress preserve the original durable batch result")
    func exactHistoricalReplay() throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .automatic))
        f.repository.failNextDayBoundaryForTesting(afterCommit: true)
        #expect(throws: M3DataRepositoryError.storeUnavailable) { try service.apply(command) }
        let committed = try f.repository.loadSnapshot()
        let durable = try #require(committed.actionReceipts.first { $0.operationID == command.identities.boundary })
        let expected = try JSONDecoder().decode(M3DayBoundaryReceipt.self, from: durable.resultData)
        #expect(expected.sessionRevision == committed.runtime?.sessionRevision)
        try f.reopen()
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == expected)
        #expect(try f.repository.loadSnapshot() == committed)
        // Move beyond the boundary. Its historical result must not be replaced
        // with the current runtime link or revision on the next exact replay.
        let actions = M3RuntimeActionService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
        _ = try actions.apply(actions.prepare(.manualSwitch(target: .rest, plannedOccurrenceID: nil),
            operationID: UUID(), at: f.midnight.addingTimeInterval(1)))
        let progressed = try f.repository.loadSnapshot()
        #expect(progressed.runtime?.sessionRevision == expected.sessionRevision + 1)
        #expect(progressed.runtime?.activeExecutionID != expected.activeExecutionID)
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == expected)
        #expect(try f.repository.loadSnapshot() == progressed)
        try f.reopen()
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == expected)
    }

    @Test("strict readers reject damaged batch authority and backlinks", arguments:
        ["missingAuthority", "unknownAuthority", "unknownVersion", "subsetAuthority", "wrongResult",
         "missingChild", "missingBacklink", "wrongBacklink", "malformedBacklink"])
    func strictAuthority(corruption: String) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        _ = try service.apply(#require(try service.prepare(at: reading(f.start), globalPolicy: .automatic)))
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .automatic))
        let expected = try service.apply(command)
        let valid = try f.repository.loadSnapshot()
        let receipts = try valid.actionReceipts.compactMap { receipt -> M3ActionReceipt? in
            if receipt.operationID == command.identities.boundary {
                if corruption == "missingAuthority" { return nil }
                if corruption == "subsetAuthority" {
                    return .init(operationID: receipt.operationID,
                        requestData: try M3DayBoundaryAuthority(command: variantCommand(command, variant: "subset")).encodedRequest(),
                        resultData: receipt.resultData)
                }
                if corruption == "unknownAuthority" || corruption == "unknownVersion" {
                    var request = try #require(try JSONSerialization.jsonObject(with: receipt.requestData) as? [String: Any])
                    if corruption == "unknownAuthority" { request["format"] = "unknown.dayBoundary" }
                    else { request["version"] = 99 }
                    return .init(operationID: receipt.operationID,
                        requestData: try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]), resultData: receipt.resultData)
                }
                if corruption == "wrongResult" {
                    let wrong = M3DayBoundaryReceipt(childReceipts: expected.childReceipts, activeExecutionID: nil,
                        sessionRevision: expected.sessionRevision + 50)
                    return .init(operationID: receipt.operationID, requestData: receipt.requestData,
                        resultData: try JSONEncoder().encode(wrong))
                }
            }
            if receipt.operationID == command.identities.enter {
                if corruption == "missingChild" { return nil }
                if ["missingBacklink", "wrongBacklink", "malformedBacklink"].contains(corruption) {
                    var result = try #require(try JSONSerialization.jsonObject(with: receipt.resultData) as? [String: Any])
                    switch corruption {
                    case "missingBacklink": result.removeValue(forKey: M3DayBoundaryAuthority.childResultKey)
                    case "wrongBacklink": result[M3DayBoundaryAuthority.childResultKey] = UUID().uuidString
                    default: result[M3DayBoundaryAuthority.childResultKey] = "not-a-uuid"
                    }
                    return .init(operationID: receipt.operationID, requestData: receipt.requestData,
                        resultData: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
                }
            }
            return receipt
        }
        let invalid = M3DataSnapshot(plannedOccurrences: valid.plannedOccurrences, actualIntervals: valid.actualIntervals,
            runtime: valid.runtime, quarantine: valid.quarantine, planDocuments: valid.planDocuments,
            reminderDocuments: valid.reminderDocuments, actionReceipts: receipts, lifecycleIntervals: valid.lifecycleIntervals,
            actionEvents: valid.actionEvents, deviceIdentities: valid.deviceIdentities,
            retentionState: valid.retentionState, planProposals: valid.planProposals)
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try f.repository.install(invalid) }
        #expect(throws: M3RuntimeActionServiceError.malformedReceipt) { try M3RuntimeActionService.inspect(snapshot: invalid) }
        #expect(try f.repository.loadSnapshot() == valid)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == valid)
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == expected)
    }

    @Test("strict install and persisted reopen reject inconsistent Auto authority metadata",
        arguments: ["dropPredecessorWorkday", "shiftRevision", "wrongRule", "wrongCoverage", "impossibleOpening"], ["install", "reopen"])
    func strictMetadata(variant: String, seam: String) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        let initial = try #require(try service.prepare(at: reading(f.start), globalPolicy: .automatic))
        let initialResult = try service.apply(initial)
        var command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .automatic))
        var result = try service.apply(command)
        if variant == "impossibleOpening" {
            let actions = M3RuntimeActionService(repository: f.repository, admission: M3DayBoundaryLabAuthority.admission)
            for (index, kind) in [M3RuntimeManualTarget.rest, .focus].enumerated() {
                _ = try actions.apply(actions.prepare(.manualSwitch(target: kind, plannedOccurrenceID: nil),
                    operationID: UUID(), at: f.midnight.addingTimeInterval(Double(index + 1))))
            }
            command = initial; result = initialResult
        }
        let valid = try f.repository.loadSnapshot()
        let original = try #require(valid.actionReceipts.first { $0.operationID == command.identities.boundary })
        var workday = command.predecessorWorkday
        if variant == "dropPredecessorWorkday" { workday = nil }
        if variant == "wrongRule" || variant == "wrongCoverage" {
            let old = try #require(workday)
            workday = .init(ruleID: variant == "wrongRule" ? UUID() : old.ruleID,
                ruleRevision: old.ruleRevision, localDayKey: old.localDayKey,
                startsAt: variant == "wrongCoverage" ? old.startsAt.addingTimeInterval(1) : old.startsAt,
                endsAt: old.endsAt, timeZoneIdentifier: old.timeZoneIdentifier)
        }
        let shift = variant == "shiftRevision" ? -1 : (variant == "impossibleOpening" ? 3 : 0)
        let alteredCommand = M3DayBoundaryCommand(reading: command.reading, globalPolicy: command.globalPolicy,
            topology: command.topology, retryDelay: command.retryDelay, identities: command.identities,
            expectedSessionRevision: command.expectedSessionRevision + shift,
            configuration: command.configuration, expectedExecutionID: command.expectedExecutionID,
            expectedPending: command.expectedPending,
            predecessorWorkday: workday,
            steps: command.steps)
        let alteredResult = M3DayBoundaryReceipt(childReceipts: result.childReceipts,
            activeExecutionID: result.activeExecutionID,
            sessionRevision: result.sessionRevision + shift)
        let altered = M3ActionReceipt(operationID: original.operationID,
            requestData: try M3DayBoundaryAuthority(command: alteredCommand).encodedRequest(),
            resultData: try JSONEncoder().encode(alteredResult))
        if seam == "install" {
            let receipts = valid.actionReceipts.map { $0.operationID == altered.operationID ? altered : $0 }
            let invalid = replacingReceipts(valid, with: receipts)
            #expect(throws: M3RuntimeActionServiceError.malformedReceipt) { try M3RuntimeActionService.inspect(snapshot: invalid) }
            #expect(throws: M3DataRepositoryError.invalidTypedPayload) {
                try f.repository.install(invalid)
            }
            #expect(try f.repository.loadSnapshot() == valid)
            // Restore only this private test store if the pre-repair reader
            // incorrectly accepted the corruption, so failure evidence is isolated.
            try f.repository.install(valid)
        } else {
            try f.close()
            try rewriteClosedReceipt(at: f.storeURL, with: altered)
            #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try f.reopen() }
            try f.close()
            try rewriteClosedReceipt(at: f.storeURL, with: original)
        }
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == valid)
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == result)
    }

    @Test("ordered boundary receipts replay with retained Actual rows and ordinary unowned start receipts",
        arguments: [false, true])
    func retainedBoundaryHistory(unownedStart: Bool) throws {
        let f = try M3DayBoundaryLabAuthority(kind: .focus, policy: .automatic)
        defer { try? f.close() }
        let service = M3DayBoundaryService(repository: f.repository)
        let initial = try #require(try service.prepare(at: reading(f.start), globalPolicy: .automatic))
        if unownedStart {
            guard case let .actual(child) = initial.steps.first else { Issue.record("Expected native Auto start"); return }
            _ = try f.repository.transitionActual(child)
        } else { _ = try service.apply(initial) }
        let before = try f.repository.loadSnapshot()
        let oldExecution = try #require(before.runtime?.activeExecutionID)
        let originalStart = try #require(before.actionReceipts.first { $0.operationID == initial.identities.enter })
        let command = try #require(try service.prepare(at: reading(f.midnight), globalPolicy: .automatic))
        let result = try service.apply(command)
        let valid = try f.repository.loadSnapshot()
        let retained = M3DataSnapshot(plannedOccurrences: valid.plannedOccurrences,
            actualIntervals: valid.actualIntervals.filter { $0.executionID != oldExecution },
            runtime: valid.runtime, quarantine: valid.quarantine, planDocuments: valid.planDocuments,
            reminderDocuments: valid.reminderDocuments, actionReceipts: valid.actionReceipts,
            lifecycleIntervals: valid.lifecycleIntervals, actionEvents: valid.actionEvents,
            deviceIdentities: valid.deviceIdentities,
            retentionState: .init(historyClearedBefore: f.midnight, sampledTimeZoneIdentifier: f.zone.identifier,
                configurationRevision: 0, resolutionCode: "b02.private-retention-check"), planProposals: valid.planProposals)
        try f.repository.install(retained)
        #expect(try f.repository.loadSnapshot() == retained)
        #expect(try service.apply(command) == result)
        #expect(try M3RuntimeActionService.inspect(snapshot: retained).currentExecutionID == result.activeExecutionID)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == retained)
        #expect(try M3DayBoundaryService(repository: f.repository).apply(command) == result)
        #expect(try f.repository.loadSnapshot().actionReceipts.first { $0.operationID == originalStart.operationID } == originalStart)
    }

    private func replacingReceipts(_ snapshot: M3DataSnapshot, with receipts: [M3ActionReceipt]) -> M3DataSnapshot {
        .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
            runtime: snapshot.runtime, quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments,
            reminderDocuments: snapshot.reminderDocuments, actionReceipts: receipts,
            lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: snapshot.actionEvents,
            deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState,
            planProposals: snapshot.planProposals)
    }

    /// Damage only one receipt in an already closed, UUID private B02 database.
    /// This bypasses install deliberately to exercise the real strict open path.
    private func rewriteClosedReceipt(at url: URL, with receipt: M3ActionReceipt) throws {
        guard url.deletingLastPathComponent().lastPathComponent.hasPrefix("gentle-loop-b02-") else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let database else { throw M3DataRepositoryError.storeUnavailable }
        defer { sqlite3_close(database) }
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT Z_PK, ZREQUESTDATA FROM ZM3ACTIONRECEIPT", -1, &query, nil) == SQLITE_OK,
              let query else { throw M3DataRepositoryError.storeUnavailable }
        defer { sqlite3_finalize(query) }
        var row: Int64?
        while sqlite3_step(query) == SQLITE_ROW {
            let size = sqlite3_column_bytes(query, 1)
            guard size > 0, let bytes = sqlite3_column_blob(query, 1) else { continue }
            if let authority = try? JSONDecoder().decode(M3DayBoundaryAuthority.self, from: Data(bytes: bytes, count: Int(size))),
               authority.command.identities.boundary == receipt.operationID {
                row = sqlite3_column_int64(query, 0); break
            }
        }
        guard let row else { throw M3DataRepositoryError.invalidTypedPayload }
        var update: OpaquePointer?
        guard sqlite3_prepare_v2(database, "UPDATE ZM3ACTIONRECEIPT SET ZREQUESTDATA = ?, ZRESULTDATA = ? WHERE Z_PK = ?",
            -1, &update, nil) == SQLITE_OK, let update else { throw M3DataRepositoryError.storeUnavailable }
        defer { sqlite3_finalize(update) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let requestBound = receipt.requestData.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32($0.count), transient) }
        let resultBound = receipt.resultData.withUnsafeBytes { sqlite3_bind_blob(update, 2, $0.baseAddress, Int32($0.count), transient) }
        guard requestBound == SQLITE_OK, resultBound == SQLITE_OK, sqlite3_bind_int64(update, 3, row) == SQLITE_OK,
              sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(database) == 1 else {
            throw M3DataRepositoryError.storeUnavailable
        }
    }

    private func variantCommand(_ c: M3DayBoundaryCommand, variant: String) -> M3DayBoundaryCommand {
        var steps = c.steps
        var revision = c.expectedSessionRevision
        var configuration = c.configuration
        var predecessor = c.expectedExecutionID
        var pending = c.expectedPending
        var workday = c.predecessorWorkday
        var policy = c.globalPolicy
        var clock = c.reading
        var topology = c.topology
        var retryDelay = c.retryDelay
        var identities = c.identities
        switch variant {
        case "subset": steps = [c.steps[0]]
        case "reordered": steps.reverse()
        case "revision": revision += 50
        case "configuration": configuration.append(0)
        case "predecessor": predecessor = UUID()
        case "pending": pending = .init(generationID: UUID(), occurrenceID: UUID(), status: .closed,
            revision: 0, createdAt: c.reading.wallTime, updatedAt: c.reading.wallTime)
        case "workday": workday = nil
        case "policy": policy = policy == .automatic ? .askFirst : .automatic
        case "reading": clock = .init(wallTime: c.reading.wallTime.addingTimeInterval(1), continuousTime: c.reading.continuousTime)
        case "continuous": clock = .init(wallTime: c.reading.wallTime, continuousTime: .init(scopeID: UUID(), seconds: 2))
        case "topology": topology = topology == .asymmetric ? .symmetric : .asymmetric
        case "retryDelay": retryDelay = .fiveMinutes
        default: identities = .init(boundary: c.identities.boundary, closePending: UUID(), closeActual: c.identities.closeActual,
            enter: c.identities.enter, execution: c.identities.execution, pending: c.identities.pending)
        }
        return .init(reading: clock, globalPolicy: policy, topology: topology, retryDelay: retryDelay, identities: identities,
            expectedSessionRevision: revision, configuration: configuration, expectedExecutionID: predecessor,
            expectedPending: pending, predecessorWorkday: workday, steps: steps)
    }

    private func reading(_ date: Date) -> ClockReading {
        .init(wallTime: date, continuousTime: .init(scopeID: UUID(), seconds: 1))
    }
}
#endif
